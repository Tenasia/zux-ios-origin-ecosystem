import Foundation
import Synchronization

/// Single-producer single-consumer jitter buffer for one audio stream (PROTOCOL.md §4).
///
/// Producer (the network queue) calls `push`; consumer (the audio render thread) calls `popFrame` once per 10 ms of playout.
/// Storage is preallocated and every shared value is a `Synchronization.Atomic`, so the consumer takes no locks and does no
/// allocation. Packets are slotted by `ts / 480` (their frame index), never by arrival order.
///
/// The playout clock is the consumer's own call rate, so "time" needs no clock: 1 s is 100 pops, which makes the rules
/// deterministic to test. Rules: target depth is adaptive (20 to 120 ms, +10 ms after an underrun, -10 ms after 60 s without
/// one, never below the preset); an underrun plays silence and re-buffers; a missing frame inside the buffered range plays
/// silence; a late frame is dropped; depth above target + 30 ms for 1 s drops one frame.
// shortcut: drift is fixed by dropping a frame (a rare click) and by the underrun re-buffer when the sender is slower, not by
// resampling or repeating a frame. Upgrade to a tiny resampler if either is audible. The 32-bit `ts` wraps after 24.8 h, which
// ends the stream (5 s idle teardown), so wrap-around is not handled.
public final class JitterBuffer: @unchecked Sendable { // SPSC: see the access rules above
    public static let samplesPerFrame = AudioPacket.framesPerPacket * 2 // interleaved stereo
    static let slotCount = 64
    static let maxTargetFrames = 12, minTargetFrames = 2
    /// Playout this far ahead of the target (20 frames) means the sender jumped ahead; skip to the target.
    static let resyncFrames = 20

    private let samples: UnsafeMutablePointer<Int16>
    private let stamps: UnsafeMutablePointer<Atomic<Int64>> // frame index + 1 once the slot holds that frame, else stale
    // producer -> consumer
    private let first = Atomic<Int64>(-1)
    private let highest = Atomic<Int64>(-1)
    // consumer -> producer
    private let playIndex = Atomic<Int64>(-1)
    private let presetFrames = Atomic<Int>(4)
    // counters (read by UI and tests)
    public let counters = Counters()

    public final class Counters: @unchecked Sendable {
        fileprivate let _late = Atomic<Int>(0), _overflow = Atomic<Int>(0), _played = Atomic<Int>(0), _lost = Atomic<Int>(0)
        fileprivate let _underruns = Atomic<Int>(0), _dropped = Atomic<Int>(0), _resyncs = Atomic<Int>(0), _target = Atomic<Int>(4)
        public var late: Int { _late.load(ordering: .relaxed) }
        public var overflow: Int { _overflow.load(ordering: .relaxed) }
        public var played: Int { _played.load(ordering: .relaxed) }
        public var lost: Int { _lost.load(ordering: .relaxed) }
        public var underruns: Int { _underruns.load(ordering: .relaxed) }
        public var dropped: Int { _dropped.load(ordering: .relaxed) }
        public var resyncs: Int { _resyncs.load(ordering: .relaxed) }
        public var targetFrames: Int { _target.load(ordering: .relaxed) }
    }

    // consumer-confined
    private var playing = false
    private var p: Int64 = -1
    private var target = 4
    private var overFrames = 0
    private var cleanPops = 0

    /// `targetMs` is the preset (default 40 ms per the spec; the app uses 30/60/120).
    public init(targetMs: Int = 40) {
        samples = .allocate(capacity: Self.slotCount * Self.samplesPerFrame)
        samples.initialize(repeating: 0, count: Self.slotCount * Self.samplesPerFrame)
        stamps = .allocate(capacity: Self.slotCount)
        for i in 0..<Self.slotCount { (stamps + i).initialize(to: Atomic<Int64>(0)) }
        setPreset(ms: targetMs)
        target = presetFrames.load(ordering: .relaxed)
        counters._target.store(target, ordering: .relaxed)
    }

    deinit {
        stamps.deinitialize(count: Self.slotCount); stamps.deallocate()
        samples.deallocate()
    }

    /// Changes the preset (clamped to 20...120 ms). The consumer picks it up at its next underrun-free pop.
    public func setPreset(ms: Int) {
        presetFrames.store(min(Self.maxTargetFrames, max(Self.minTargetFrames, ms / 10)), ordering: .relaxed)
    }

    /// Frames (10 ms each) between the playout point and the newest packet, 0 when empty or not started.
    public var depthFrames: Int {
        let h = highest.load(ordering: .acquiring), p = playIndex.load(ordering: .acquiring)
        return h < 0 || p < 0 ? 0 : max(0, Int(h + 1 - p))
    }

    /// Index of the frame most recently consumed (valid right after `popFrame` returned true).
    public var lastPlayedFrame: Int64 { playIndex.load(ordering: .relaxed) - 1 }

    // MARK: Producer

    /// `payload` is one 1920 B frame of s16le stereo for frame index `frame`. Returns false when it was not stored.
    @discardableResult
    public func push(frame idx: Int64, payload: UnsafeRawBufferPointer) -> Bool {
        guard payload.count == AudioPacket.payloadLength, idx >= 0 else { return false }
        let play = playIndex.load(ordering: .acquiring)
        if play >= 0 && idx < play { counters._late.wrappingAdd(1, ordering: .relaxed); return false }
        if highest.load(ordering: .relaxed) < 0 { first.store(idx, ordering: .relaxed) }
        if idx > highest.load(ordering: .relaxed) { highest.store(idx, ordering: .releasing) }
        // Too far ahead to store without overwriting a slot the consumer may be reading: only note that it exists (resync follows).
        if play >= 0 && idx >= play + Int64(Self.slotCount) { counters._overflow.wrappingAdd(1, ordering: .relaxed); return false }
        let slot = Int(idx % Int64(Self.slotCount))
        if stamps[slot].load(ordering: .acquiring) == idx + 1 { return false } // duplicate
        UnsafeMutableRawPointer(samples + slot * Self.samplesPerFrame).copyMemory(from: payload.baseAddress!, byteCount: payload.count)
        stamps[slot].store(idx + 1, ordering: .releasing)
        return true
    }

    // MARK: Consumer (render thread)

    /// Writes 480 stereo frames to `out`. Returns true if it is real audio, false if it is silence.
    public func popFrame(into out: UnsafeMutablePointer<Int16>) -> Bool {
        let h = highest.load(ordering: .acquiring)
        let preset = presetFrames.load(ordering: .relaxed)
        if target < preset { target = preset; counters._target.store(target, ordering: .relaxed) }

        if !playing {
            guard h >= 0 else { return silence(out) }
            if p < 0 { p = first.load(ordering: .relaxed) }
            if h + 1 - p > Int64(Self.resyncFrames) { p = h + 1 - Int64(target); counters._resyncs.wrappingAdd(1, ordering: .relaxed) }
            guard h + 1 - p >= Int64(target) else { return silence(out) }
            playing = true; overFrames = 0; cleanPops = 0
        } else {
            if h + 1 - p > Int64(Self.resyncFrames) {
                p = h + 1 - Int64(target); counters._resyncs.wrappingAdd(1, ordering: .relaxed)
            } else if h + 1 - p > Int64(target + 3) { // more than 30 ms over target
                overFrames += 1
                if overFrames >= 100 { p += 1; overFrames = 0; counters._dropped.wrappingAdd(1, ordering: .relaxed) }
            } else { overFrames = 0 }
        }

        playIndex.store(p, ordering: .releasing)
        let slot = Int(p % Int64(Self.slotCount))
        if stamps[slot].load(ordering: .acquiring) == p + 1 {
            out.update(from: samples + slot * Self.samplesPerFrame, count: Self.samplesPerFrame)
            advance()
            counters._played.wrappingAdd(1, ordering: .relaxed)
            return true
        }
        if h >= p { // the frame never came (or is late) but newer ones did: conceal with silence and keep the timeline
            counters._lost.wrappingAdd(1, ordering: .relaxed)
            advance()
            return silence(out)
        }
        // Nothing buffered at all: underrun. Re-buffer up to the (raised) target before playing again.
        counters._underruns.wrappingAdd(1, ordering: .relaxed)
        target = min(Self.maxTargetFrames, target + 1)
        counters._target.store(target, ordering: .relaxed)
        playing = false; cleanPops = 0
        return silence(out)
    }

    private func advance() {
        p += 1
        playIndex.store(p, ordering: .releasing)
        cleanPops += 1
        if cleanPops >= 6000 { // 60 s without an underrun: relax toward the preset
            cleanPops = 0
            let preset = presetFrames.load(ordering: .relaxed)
            if target > preset { target -= 1; counters._target.store(target, ordering: .relaxed) }
        }
    }

    private func silence(_ out: UnsafeMutablePointer<Int16>) -> Bool {
        out.update(repeating: 0, count: Self.samplesPerFrame)
        return false
    }
}
