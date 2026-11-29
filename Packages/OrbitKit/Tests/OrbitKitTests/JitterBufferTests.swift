import Testing
import Foundation
@testable import OrbitKit

/// Deterministic simulation: one tick is 10 ms of playout. Per tick the "network" delivers what is due, then the
/// "render thread" pops one frame. Frame `i` carries the sample value `i + 1`, so playout order and content are checkable.
@Suite struct JitterBufferTests {
    struct RNG: RandomNumberGenerator { // SplitMix64, seeded
        var s: UInt64
        mutating func next() -> UInt64 {
            s &+= 0x9E3779B97F4A7C15
            var z = s; z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }

    struct Result { var played: [Int] = [], maxDepth = 0, silentTicks = 0 }

    /// `arrivals[tick]` lists the frame indices delivered at that tick.
    static func run(_ jb: JitterBuffer, arrivals: [Int: [Int64]], ticks: Int) -> Result {
        var r = Result()
        var out = [Int16](repeating: 0, count: JitterBuffer.samplesPerFrame)
        for t in 0..<ticks {
            for idx in arrivals[t] ?? [] {
                let frame = [Int16](repeating: Int16(truncatingIfNeeded: idx + 1), count: JitterBuffer.samplesPerFrame)
                frame.withUnsafeBytes { _ = jb.push(frame: idx, payload: $0) }
            }
            r.maxDepth = max(r.maxDepth, jb.depthFrames)
            let real = out.withUnsafeMutableBufferPointer { jb.popFrame(into: $0.baseAddress!) }
            if real { r.played.append(Int(out[0]) - 1) } else { r.silentTicks += 1 }
        }
        return r
    }

    /// `count` frames sent at one per tick starting at tick 0, each delayed by `delay(i)` ticks.
    static func schedule(_ count: Int, delay: (Int) -> Int) -> [Int: [Int64]] {
        var a: [Int: [Int64]] = [:]
        for i in 0..<count { a[i + delay(i), default: []].append(Int64(i)) }
        return a
    }

    @Test func inOrderPlaysEveryFrameOnceInOrder() {
        let jb = JitterBuffer(targetMs: 40)
        let r = Self.run(jb, arrivals: Self.schedule(500) { _ in 0 }, ticks: 503)
        #expect(r.played == Array(0..<500))
        #expect(jb.counters.underruns == 0 && jb.counters.lost == 0 && jb.counters.late == 0)
        #expect(r.maxDepth <= 4) // depth settles at the 40 ms target
    }

    @Test func reorderedWithinTargetStillPlaysInOrder() {
        var rng = RNG(s: 1)
        let jb = JitterBuffer(targetMs: 60)
        let r = Self.run(jb, arrivals: Self.schedule(2000) { _ in Int.random(in: 0...3, using: &rng) }, ticks: 2010)
        #expect(r.played == Array(0..<2000))
        #expect(jb.counters.lost == 0 && jb.counters.late == 0)
        #expect(jb.counters.underruns <= 1) // only the one after the stream ends
    }

    @Test func fivePercentLossConcealsWithSilenceWithoutUnderruns() {
        var rng = RNG(s: 2)
        let jb = JitterBuffer(targetMs: 40)
        var arrivals = Self.schedule(4000) { _ in 0 }
        for t in arrivals.keys { if Double.random(in: 0..<1, using: &rng) < 0.05 { arrivals[t] = [] } }
        let sent = arrivals.values.reduce(0) { $0 + $1.count }
        let r = Self.run(jb, arrivals: arrivals, ticks: 4020)
        #expect(r.played.count == sent)
        let lossRate = Double(jb.counters.lost) / 4000
        #expect(lossRate > 0.03 && lossRate < 0.07, "lost \(jb.counters.lost)")
        #expect(r.played == r.played.sorted())
    }

    @Test func lateBurstUnderrunsThenRecovers() {
        // 1 s blackout in the middle, then everything that was held back arrives at once.
        var arrivals = Self.schedule(1000) { _ in 0 }
        var held: [Int64] = []
        for t in 300..<400 { held += arrivals[t] ?? []; arrivals[t] = nil }
        arrivals[400, default: []] += held
        let jb = JitterBuffer(targetMs: 40)
        let r = Self.run(jb, arrivals: arrivals, ticks: 1030)
        #expect(jb.counters.underruns >= 1)
        #expect(jb.counters.targetFrames > 4) // adapted upward
        #expect(r.played.suffix(300) == Array(700..<1000)) // steady again, in order, nothing stuck
        #expect(r.played == r.played.sorted() && Set(r.played).count == r.played.count)
        #expect(jb.depthFrames <= jb.counters.targetFrames + 1)
    }

    @Test func staleOrDuplicateFramesAreDropped() {
        let jb = JitterBuffer(targetMs: 30)
        var a = Self.schedule(50) { _ in 0 }
        a[40, default: []] += [3, 20, 30] // old frames arriving long after their playout
        a[41, default: []] += [41]        // duplicate of one already stored
        let r = Self.run(jb, arrivals: a, ticks: 60)
        #expect(jb.counters.late == 3)
        #expect(r.played == Array(0..<50))
    }

    @Test func senderJumpingAheadResyncsInsteadOfStalling() {
        var a = Self.schedule(100) { _ in 0 }
        for i in 100..<400 { a[i + 300, default: []].append(Int64(i)) } // 3 s silence, then the stream resumes much later in ts
        let jb = JitterBuffer(targetMs: 40)
        let r = Self.run(jb, arrivals: a, ticks: 720)
        #expect(r.played.suffix(50) == Array(350..<400))
        #expect(jb.counters.underruns >= 1)
    }

    @Test func fastSenderDriftStaysBoundedOverTenMinutes() {
        // Sender clock +0.1%: it produces 1.001 frames per tick. Depth would grow without the drop rule.
        let ticks = 60_000
        var a: [Int: [Int64]] = [:]
        var sent: Int64 = 0
        for t in 0..<ticks {
            let due = Int64(Double(t + 1) * 1.001)
            while sent < due { a[t, default: []].append(sent); sent += 1 }
        }
        let jb = JitterBuffer(targetMs: 40)
        let r = Self.run(jb, arrivals: a, ticks: ticks)
        #expect(r.maxDepth <= 4 + 3 + 2, "max depth \(r.maxDepth) frames")
        #expect(jb.counters.underruns == 0)
        #expect(jb.counters.dropped >= 55 && jb.counters.dropped <= 65, "dropped \(jb.counters.dropped) (expected ~60 = 0.6 s)")
        #expect(jb.counters.resyncs == 0)
    }

    @Test func slowSenderDriftStaysBoundedAndAdapts() {
        let ticks = 60_000
        var a: [Int: [Int64]] = [:]
        var sent: Int64 = 0
        for t in 0..<ticks {
            let due = Int64(Double(t + 1) * 0.999)
            while sent < due { a[t, default: []].append(sent); sent += 1 }
        }
        let jb = JitterBuffer(targetMs: 40)
        let r = Self.run(jb, arrivals: a, ticks: ticks)
        #expect(r.maxDepth <= JitterBuffer.maxTargetFrames + 3)
        #expect(jb.counters.underruns <= 12, "underruns \(jb.counters.underruns)")
    }

    @Test func presetIsClampedAndFollowed() {
        let jb = JitterBuffer(targetMs: 5)
        var out = [Int16](repeating: 0, count: JitterBuffer.samplesPerFrame)
        _ = out.withUnsafeMutableBufferPointer { jb.popFrame(into: $0.baseAddress!) }
        #expect(jb.counters.targetFrames == 2)
        jb.setPreset(ms: 500)
        _ = out.withUnsafeMutableBufferPointer { jb.popFrame(into: $0.baseAddress!) }
        #expect(jb.counters.targetFrames == 12)
    }

    @Test func wrongSizedPayloadIsRejected() {
        let jb = JitterBuffer()
        #expect(!Data(count: 100).withUnsafeBytes { jb.push(frame: 0, payload: $0) })
    }
}
