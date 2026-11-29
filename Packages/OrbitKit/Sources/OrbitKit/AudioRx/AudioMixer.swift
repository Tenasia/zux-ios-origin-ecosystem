import AVFoundation
import CoreAudio
import Foundation
import Synchronization
import os

public struct AudioOutputDevice: Identifiable, Hashable, Sendable {
    public let id: AudioDeviceID
    public let uid: String, name: String
}

public enum AudioDevices {
    /// Output-capable CoreAudio devices.
    public static func outputs() -> [AudioOutputDevice] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard outputChannels(id) > 0, let uid = string(id, kAudioDevicePropertyDeviceUID), let name = string(id, kAudioObjectPropertyName) else { return nil }
            return AudioOutputDevice(id: id, uid: uid, name: name)
        }
    }

    public static func defaultOutput() -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return id
    }

    private static func outputChannels(_ id: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var cf: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &cf) == noErr else { return nil }
        return cf?.takeRetainedValue() as String?
    }
}

/// Pulls one stream out of its jitter buffer on the render thread: s16 to Float32, gain ramp, RMS. No locks, allocation or
/// Objective-C on that path; the scratch frame and the play log are allocated up front.
final class StreamPlayer: @unchecked Sendable { // render-thread state is only touched by `render`; everything shared is atomic
    static let logCapacity = 8192
    let buffer: JitterBuffer
    private let gainTarget = Atomic<UInt32>(Float(1).bitPattern)
    private let rmsBits = Atomic<UInt32>(0)
    private let scratch: UnsafeMutablePointer<Int16>
    private var offset = JitterBuffer.samplesPerFrame // start exhausted
    private var gain: Float = 1
    private var sumSquares: Float = 0
    private var measured = 0
    private let logFrames: UnsafeMutablePointer<Int64>, logNanos: UnsafeMutablePointer<Int64>
    private let logWrites = Atomic<Int>(0)
    private var logRead = 0 // main-thread only

    init(buffer: JitterBuffer) {
        self.buffer = buffer
        scratch = .allocate(capacity: JitterBuffer.samplesPerFrame)
        scratch.initialize(repeating: 0, count: JitterBuffer.samplesPerFrame)
        logFrames = .allocate(capacity: Self.logCapacity); logFrames.initialize(repeating: 0, count: Self.logCapacity)
        logNanos = .allocate(capacity: Self.logCapacity); logNanos.initialize(repeating: 0, count: Self.logCapacity)
    }

    deinit { scratch.deallocate(); logFrames.deallocate(); logNanos.deallocate() }

    func setGain(_ g: Float) { gainTarget.store(g.bitPattern, ordering: .relaxed) }
    var level: Float { Float(bitPattern: rmsBits.load(ordering: .relaxed)) }

    func render(frames n: Int, _ list: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let bufs = UnsafeMutableAudioBufferListPointer(list)
        guard bufs.count >= 2, let l = bufs[0].mData?.assumingMemoryBound(to: Float.self),
              let r = bufs[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
        let target = Float(bitPattern: gainTarget.load(ordering: .relaxed)), step = (target - gain) / Float(max(n, 1))
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        for i in 0..<n {
            if offset >= JitterBuffer.samplesPerFrame {
                offset = 0
                if buffer.popFrame(into: scratch) { logPlayout(start &+ UInt64(i) &* 20_833) } // 1e9 / 48000 ns per sample
            }
            gain += step
            let a = Float(scratch[offset]) * (1 / 32768) * gain, b = Float(scratch[offset + 1]) * (1 / 32768) * gain
            l[i] = a; r[i] = b
            sumSquares += a * a + b * b
            offset += 2
        }
        gain = target
        measured += n
        if measured >= 2400 { // publish about every 50 ms of audio
            rmsBits.store((sumSquares / Float(2 * measured)).squareRoot().bitPattern, ordering: .relaxed)
            sumSquares = 0; measured = 0
        }
        return noErr
    }

    private func logPlayout(_ ns: UInt64) {
        let w = logWrites.load(ordering: .relaxed), slot = w % Self.logCapacity
        logFrames[slot] = buffer.lastPlayedFrame; logNanos[slot] = Int64(truncatingIfNeeded: ns)
        logWrites.store(w + 1, ordering: .releasing)
    }

    /// (frame index, uptime ns at which it is handed to the output) for frames played since the last call. Main thread.
    func drainPlayLog() -> [(frame: Int64, ns: Int64)] {
        let w = logWrites.load(ordering: .acquiring)
        var out: [(Int64, Int64)] = []
        for i in max(logRead, w - Self.logCapacity)..<w { out.append((logFrames[i % Self.logCapacity], logNanos[i % Self.logCapacity])) }
        logRead = w
        return out
    }
}

/// One `AVAudioEngine`; one `AVAudioSourceNode` per stream, each feeding `mainMixerNode`, then a master mixer, then the output.
/// The master mixer sits after the main mixer so a debug recording tap on the main mixer still sees audio when the master
/// volume is 0 (silent verification runs).
@MainActor public final class AudioMixer {
    public static let latencyKey = "orbit.audio.latencyMs", deviceKey = "orbit.audio.outputUID"
    public static let latencyPresets: [(name: String, ms: Int)] = [("Low", 30), ("Normal", 60), ("Safe", 120)]

    private let engine = AVAudioEngine()
    private let master = AVAudioMixerNode()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false)!
    private struct Stream { let node: AVAudioSourceNode, player: StreamPlayer, jitter: JitterBuffer }
    private var streams: [String: Stream] = [:]
    private var volumes: [String: Float] = [:], muted: Set<String> = []
    private var recording: AVAudioFile?
    private var configObserver: NSObjectProtocol?
    private let defaults: UserDefaults
    private let log = Logger(subsystem: "com.tenasia.orbit", category: "audio")

    public private(set) var latencyMs: Int
    /// Nil follows the system default output.
    public private(set) var outputUID: String?

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        latencyMs = defaults.object(forKey: Self.latencyKey) as? Int ?? 60
        outputUID = defaults.string(forKey: Self.deviceKey)
        engine.attach(master)
        engine.connect(engine.mainMixerNode, to: master, format: format)
        engine.connect(master, to: engine.outputNode, format: nil)
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.configurationChanged() }
        }
    }

    // MARK: Streams

    /// Starts playing `jitter`'s output as stream `id`. Replaces a stream with the same id.
    public func addStream(id: String, jitter: JitterBuffer, volume: Float, muted isMuted: Bool = false) {
        removeStream(id: id)
        jitter.setPreset(ms: latencyMs)
        let player = StreamPlayer(buffer: jitter)
        let node = AVAudioSourceNode(format: format) { @Sendable [player] _, _, frames, list in // @Sendable: must not inherit the main actor
            player.render(frames: Int(frames), list)
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        streams[id] = Stream(node: node, player: player, jitter: jitter)
        volumes[id] = volume
        if isMuted { muted.insert(id) } else { muted.remove(id) }
        applyGain(id)
        startEngine()
    }

    public func removeStream(id: String) {
        guard let s = streams.removeValue(forKey: id) else { return }
        engine.disconnectNodeOutput(s.node)
        engine.detach(s.node)
        if streams.isEmpty && recording == nil { engine.stop() }
    }

    public func setVolume(id: String, _ v: Float) { volumes[id] = max(0, min(1, v)); applyGain(id) }
    public func setMuted(id: String, _ m: Bool) { if m { muted.insert(id) } else { muted.remove(id) }; applyGain(id) }
    private func applyGain(_ id: String) { streams[id]?.player.setGain(muted.contains(id) ? 0 : volumes[id] ?? 1) }

    /// RMS of what the stream is currently contributing (after volume), 0...1. Cheap; poll at about 15 Hz.
    public func level(id: String) -> Float { streams[id]?.player.level ?? 0 }

    public func counters(id: String) -> JitterBuffer.Counters? { streams[id]?.jitter.counters }

    /// (stream id, frame `ts`, uptime ns) of frames played since the last call, for latency measurements.
    public func drainPlayLog() -> [(stream: String, ts: Int64, ns: Int64)] {
        streams.flatMap { id, s in s.player.drainPlayLog().map { (id, $0.frame * Int64(AudioPacket.framesPerPacket), $0.ns) } }
    }

    // MARK: Settings

    /// Takes effect on running streams too.
    public func setLatency(ms: Int) {
        latencyMs = ms
        defaults.set(ms, forKey: Self.latencyKey)
        for s in streams.values { s.jitter.setPreset(ms: ms) }
    }

    /// Output device by CoreAudio UID (nil = system default).
    public func setOutput(uid: String?) {
        outputUID = uid
        defaults.set(uid, forKey: Self.deviceKey)
        let wasRunning = engine.isRunning
        engine.stop()
        if wasRunning || !streams.isEmpty { startEngine() }
    }

    public var masterVolume: Float {
        get { master.outputVolume }
        set { master.outputVolume = newValue }
    }

    // MARK: Engine

    private func applyOutputDevice() {
        // shortcut: with no saved device the engine's own default is used and follows system changes; once a device was chosen
        // and then reset to "system default" it is pinned to whatever the default was at that moment until the next start.
        guard let au = engine.outputNode.audioUnit else { return }
        let device = outputUID.flatMap { uid in AudioDevices.outputs().first { $0.uid == uid }?.id } ?? AudioDevices.defaultOutput()
        guard device != 0 else { return }
        var id = device
        let status = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, UInt32(MemoryLayout<AudioDeviceID>.size))
        if status != noErr { log.error("could not select output device \(self.outputUID ?? "default", privacy: .public): \(status)") }
    }

    private func startEngine() {
        guard !engine.isRunning else { return }
        applyOutputDevice()
        do { try engine.start() } catch { log.error("engine start failed: \(error.localizedDescription, privacy: .public)") }
    }

    /// Headphones plugged in, device removed, sample rate changed: the engine has stopped itself. Rebuild the output link and go on.
    private func configurationChanged() {
        log.notice("audio configuration changed; restarting engine")
        engine.connect(master, to: engine.outputNode, format: nil)
        if !streams.isEmpty || recording != nil { engine.stop(); startEngine() }
    }

    // MARK: Debug recording

    /// Writes what the main mixer outputs (before the master volume) to a CAF file. For verification only.
    public func startRecording(to url: URL) throws {
        nonisolated(unsafe) let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        recording = file
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 4096, format: format) { @Sendable buffer, _ in try? file.write(from: buffer) }
        startEngine()
    }

    public func stopRecording() {
        engine.mainMixerNode.removeTap(onBus: 0)
        recording = nil
        if streams.isEmpty { engine.stop() }
    }
}
