import AVFoundation
import CoreAudio
import Foundation
import Synchronization
import os

/// Lock-free single-producer single-consumer ring of interleaved stereo Float32. The IOProc writes (no allocation, no locks),
/// the converter thread reads. A full ring drops the newest audio and counts it.
final class SampleRing: @unchecked Sendable {
    private let capacity = 1 << 18 // floats, about 2.7 s of stereo at 48 kHz; a power of two
    private let storage: UnsafeMutablePointer<Float>
    private let written = Atomic<Int>(0), consumed = Atomic<Int>(0), droppedFrames = Atomic<Int>(0)

    init() { storage = .allocate(capacity: capacity); storage.initialize(repeating: 0, count: capacity) }
    deinit { storage.deallocate() }

    var dropped: Int { droppedFrames.load(ordering: .relaxed) }

    /// Producer: copies `frames` frames from a tap buffer list (interleaved or planar, any channel count) as stereo.
    func write(_ list: UnsafePointer<AudioBufferList>) {
        let bufs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        guard bufs.count > 0, let first = bufs[0].mData?.assumingMemoryBound(to: Float.self) else { return }
        let planar = bufs.count > 1
        let channels = planar ? 1 : max(1, Int(bufs[0].mNumberChannels))
        let frames = Int(bufs[0].mDataByteSize) / (MemoryLayout<Float>.size * channels)
        let w = written.load(ordering: .relaxed)
        guard capacity - (w - consumed.load(ordering: .acquiring)) >= frames * 2 else { droppedFrames.wrappingAdd(frames, ordering: .relaxed); return }
        let right = planar ? bufs[1].mData?.assumingMemoryBound(to: Float.self) : nil
        for i in 0..<frames {
            let l = planar ? first[i] : first[i * channels]
            let r = planar ? right?[i] ?? l : (channels > 1 ? first[i * channels + 1] : l)
            storage[(w + 2 * i) & (capacity - 1)] = l
            storage[(w + 2 * i + 1) & (capacity - 1)] = r
        }
        written.store(w + frames * 2, ordering: .releasing)
    }

    /// Consumer: reads up to `maxFrames` whole frames into `out` (interleaved). Returns the frame count.
    func read(into out: UnsafeMutablePointer<Float>, maxFrames: Int) -> Int {
        let c = consumed.load(ordering: .relaxed)
        let frames = min(maxFrames, (written.load(ordering: .acquiring) - c) / 2)
        for i in 0..<(frames * 2) { out[i] = storage[(c + i) & (capacity - 1)] }
        consumed.store(c + frames * 2, ordering: .releasing)
        return frames
    }
}

/// Core Audio process tap (macOS 14.2+) behind a private aggregate device. Product mode taps everything except Orbit itself;
/// `.process(pid)` (debug only) taps one process. Teardown destroys the IOProc, the aggregate and the tap, and is idempotent.
public final class SystemAudioTap: CaptureSource, @unchecked Sendable { // `state` is guarded by `lock`; the ring is SPSC
    public enum Target: Sendable, Equatable { case allExceptSelf, process(pid_t) }

    private struct State: @unchecked Sendable {
        var tap = AudioObjectID(kAudioObjectUnknown), aggregate = AudioObjectID(kAudioObjectUnknown)
        var proc: AudioDeviceIOProcID?
        var running = false
        var aliveListener: AudioObjectPropertyListenerBlock?
    }

    private let target: Target
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let ring = SampleRing()
    private let log = Logger(subsystem: "com.tenasia.orbit", category: "audio-tx")
    private let generation = Atomic<Int>(0)

    public init(target: Target = .allExceptSelf) { self.target = target }

    private static func fourCC(_ s: OSStatus) -> String {
        let b = [UInt8((UInt32(bitPattern: s) >> 24) & 255), UInt8((UInt32(bitPattern: s) >> 16) & 255), UInt8((UInt32(bitPattern: s) >> 8) & 255), UInt8(UInt32(bitPattern: s) & 255)]
        return b.allSatisfy { $0 >= 32 && $0 < 127 } ? "'\(String(decoding: b, as: UTF8.self))' (\(s))" : "\(s)"
    }

    private static func processObject(pid: pid_t) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = AudioObjectID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioObjectID>.size), p = pid
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &p, &size, &id)
        return status == noErr && id != kAudioObjectUnknown ? id : nil
    }

    public func start(mode: TapMode, deliver: @escaping @Sendable (Data) -> Void, onEvent: @escaping @Sendable (CaptureEvent) -> Void) throws {
        stop()
        let description: CATapDescription
        switch target {
        case .allExceptSelf:
            let own = Self.processObject(pid: getpid())
            description = Self.productDescription(ownObject: own, bundleID: Bundle.main.bundleIdentifier)
            if own == nil {
                if #available(macOS 26, *) { log.notice("own process object not available yet; excluding Orbit by bundle ID") }
                else { log.notice("own process object not available yet; will restart the tap when it appears"); watchForOwnObject(mode: mode, deliver: deliver, onEvent: onEvent) }
            }
        case .process(let pid):
            guard let object = Self.processObject(pid: pid) else { throw TapFailure.unavailable("process \(pid) has no audio object (is it playing?)") }
            description = CATapDescription(stereoMixdownOfProcesses: [object])
        }
        description.uuid = UUID()
        description.name = "Orbit"
        description.isPrivate = true
        description.muteBehavior = mode == .move ? .muted : .unmuted

        var tap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &tap)
        guard status == noErr else {
            log.error("create process tap failed: \(Self.fourCC(status), privacy: .public)")
            throw TapFailure.unavailable("could not create the audio tap: \(Self.fourCC(status))")
        }
        do { try finishStart(tap: tap, description: description, deliver: deliver, onEvent: onEvent) } catch { teardown(tap: tap); throw error }
        log.notice("tap started (\(mode.rawValue, privacy: .public), \(String(describing: self.target), privacy: .public))")
    }

    /// Product-mode description: everything except Orbit, so device audio played by the Mac never loops back to the device.
    /// On macOS 26+ Orbit is also excluded by bundle ID, which works before its process object exists.
    static func productDescription(ownObject: AudioObjectID?, bundleID: String?) -> CATapDescription {
        let d = CATapDescription(stereoGlobalTapButExcludeProcesses: ownObject.map { [$0] } ?? [])
        if #available(macOS 26, *), let bundleID { d.bundleIDs = [bundleID] }
        return d
    }

    /// macOS 15 to 25: Orbit's own process object appears once it plays audio. Restart the tap then, so the exclusion applies.
    private func watchForOwnObject(mode: TapMode, deliver: @escaping @Sendable (Data) -> Void, onEvent: @escaping @Sendable (CaptureEvent) -> Void) {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let queue = DispatchQueue(label: "orbit.audio.tap.own")
        nonisolated(unsafe) var listener: AudioObjectPropertyListenerBlock?
        listener = { [weak self] _, _ in
            guard let self, Self.processObject(pid: getpid()) != nil, let l = listener else { return }
            var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, queue, l)
            listener = nil
            guard self.lock.withLock({ $0.running }) else { return }
            self.log.notice("own process object appeared; restarting the tap to exclude Orbit")
            do { try self.start(mode: mode, deliver: deliver, onEvent: onEvent) } catch { onEvent(.failure(error as? TapFailure ?? .unavailable("\(error)"))) }
        }
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener!)
    }

    private func finishStart(tap: AudioObjectID, description: CATapDescription, deliver: @escaping @Sendable (Data) -> Void,
                             onEvent: @escaping @Sendable (CaptureEvent) -> Void) throws {
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var status = AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &asbd)
        guard status == noErr, asbd.mFormatID == kAudioFormatLinearPCM, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, asbd.mBitsPerChannel == 32, asbd.mSampleRate > 0 else {
            throw TapFailure.unavailable("unsupported tap format (\(Self.fourCC(status)))")
        }
        let rate = asbd.mSampleRate

        // The default output device is the aggregate's clock (a tap alone has no device to run on).
        let outputUID = AudioDevices.outputs().first { $0.id == AudioDevices.defaultOutput() }?.uid
        var aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Orbit audio tap",
            kAudioAggregateDeviceUIDKey: "com.tenasia.orbit.tap.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]],
        ]
        if let outputUID {
            aggregate[kAudioAggregateDeviceMainSubDeviceKey] = outputUID
            aggregate[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: outputUID]]
        }
        var created = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &created)
        let device = created
        guard status == noErr else { throw TapFailure.unavailable("could not create the aggregate device: \(Self.fourCC(status))") }
        lock.withLock { $0.tap = tap; $0.aggregate = device }

        let ring = ring
        var proc: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { _, input, _, _, _ in ring.write(input) } // real-time: no allocation, no locks
        guard status == noErr, let proc else { throw TapFailure.unavailable("could not create the IO proc: \(Self.fourCC(status))") }
        lock.withLock { $0.proc = proc }

        let gen = generation.add(1, ordering: .relaxed).newValue
        lock.withLock { $0.running = true }
        let thread = Thread { [self] in convertLoop(rate: rate, generation: gen, deliver: deliver, onEvent: onEvent) }
        thread.name = "orbit.audio.tap.convert"
        thread.qualityOfService = .userInteractive
        thread.start()

        status = AudioDeviceStart(device, proc)
        guard status == noErr else { throw TapFailure.unavailable("could not start the tap: \(Self.fourCC(status))") }

        var alive = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        nonisolated(unsafe) let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.lock.withLock({ $0.running }) else { return }
            onEvent(.failure(.unavailable("the capture device went away")))
        }
        AudioObjectAddPropertyListenerBlock(device, &alive, DispatchQueue.global(), listener)
        lock.withLock { $0.aliveListener = listener }
    }

    /// Off the real-time thread: ring -> 48 kHz s16 stereo -> whole 10 ms blocks.
    private func convertLoop(rate: Double, generation gen: Int, deliver: @escaping @Sendable (Data) -> Void, onEvent: @escaping @Sendable (CaptureEvent) -> Void) {
        let inFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: true)!
        let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 2, interleaved: true)!
        guard let converter = AVAudioConverter(from: inFormat, to: outFormat) else { return onEvent(.failure(.unavailable("no sample-rate converter"))) }
        let chunk = 4800
        let input = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(chunk))!
        let output = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: AVAudioFrameCount(Double(chunk) * 48000 / rate) + 256)!
        var pending = Data(), signalled = false
        while generation.load(ordering: .relaxed) == gen {
            let frames = ring.read(into: input.floatChannelData![0], maxFrames: chunk)
            if frames > 0 {
                input.frameLength = AVAudioFrameCount(frames)
                if !signalled, (0..<(frames * 2)).contains(where: { input.floatChannelData![0][$0] != 0 }) { signalled = true; onEvent(.signal) }
                nonisolated(unsafe) var supplied = false
                var error: NSError?
                converter.convert(to: output, error: &error) { _, status in
                    if supplied { status.pointee = .noDataNow; return nil }
                    supplied = true; status.pointee = .haveData; return input
                }
                if error == nil, let bytes = output.int16ChannelData?[0] {
                    pending.append(UnsafeBufferPointer(start: bytes, count: Int(output.frameLength) * 2))
                    while pending.count >= AudioPacket.payloadLength {
                        deliver(pending.prefix(AudioPacket.payloadLength).withUnsafeBytes { Data($0) })
                        pending.removeFirst(AudioPacket.payloadLength)
                    }
                }
            } else { usleep(2000) }
        }
    }

    public func stop() {
        generation.add(1, ordering: .relaxed)
        let s = lock.withLock { state -> State in defer { state = State() }; return state }
        guard s.running || s.tap != kAudioObjectUnknown || s.aggregate != kAudioObjectUnknown else { return }
        if let l = s.aliveListener {
            var alive = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(s.aggregate, &alive, DispatchQueue.global(), l)
        }
        if let p = s.proc, s.aggregate != kAudioObjectUnknown { AudioDeviceStop(s.aggregate, p); AudioDeviceDestroyIOProcID(s.aggregate, p) }
        if s.aggregate != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(s.aggregate) }
        if s.tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(s.tap) }
        log.notice("tap stopped (dropped \(self.ring.dropped) frames while the ring was full)")
    }

    /// Failed start: the tap exists, the rest is whatever `finishStart` recorded.
    private func teardown(tap: AudioObjectID) {
        lock.withLock { if $0.tap == kAudioObjectUnknown { $0.tap = tap } }
        stop()
    }
}
