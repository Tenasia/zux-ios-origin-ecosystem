import Testing
import AVFoundation
@testable import OrbitKit

@Suite struct StreamPlayerTests {
    /// Calls the render path directly (no audio hardware): 480 frames of a constant s16 value come out as Float32 scaled by gain.
    @Test func convertsScalesAndMeasures() throws {
        let jb = JitterBuffer(targetMs: 20)
        for i in 0..<16 {
            let frame = [Int16](repeating: 16384, count: JitterBuffer.samplesPerFrame)
            frame.withUnsafeBytes { _ = jb.push(frame: Int64(i), payload: $0) }
        }
        let player = StreamPlayer(buffer: jb)
        player.setGain(0.5)
        let n = 480
        let l = UnsafeMutablePointer<Float>.allocate(capacity: n), r = UnsafeMutablePointer<Float>.allocate(capacity: n)
        defer { l.deallocate(); r.deallocate() }
        let list = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(list.unsafeMutablePointer) }
        list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(n * 4), mData: l)
        list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(n * 4), mData: r)
        for _ in 0..<11 { #expect(player.render(frames: n, list.unsafeMutablePointer) == noErr) } // first block ramps the gain, later ones are steady
        #expect(abs(l[n - 1] - 0.25) < 1e-6 && abs(r[n - 1] - 0.25) < 1e-6) // 0.5 * 0.5 (16384/32768) at gain 0.5
        #expect(abs(player.level - 0.25) < 0.02) // published about every 50 ms of audio
        #expect(jb.counters.played >= 10)
    }
}
