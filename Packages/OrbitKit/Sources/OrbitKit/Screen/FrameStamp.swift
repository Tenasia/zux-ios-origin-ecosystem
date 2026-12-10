import CoreVideo
import Foundation

/// A machine-readable stamp in the top-left of a BGRA frame: two rows of 32 black/white blocks (most significant bit first),
/// the frame number on top and the low 32 bits of a monotonic send time in ms below. Lets a test or the Debug log tell which
/// frame it is looking at, and how long it took to get there, without trusting the video path.
public enum FrameStamp {
    public static func block(width: Int) -> Int { max(1, min(24, width / 32)) }

    /// Milliseconds on a clock shared by every process on this Mac (low 32 bits).
    public static func nowMs() -> UInt32 { UInt32(truncatingIfNeeded: clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1_000_000) }

    public static func draw(frame: UInt32, sendMs: UInt32, in pb: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return }
        let bpr = CVPixelBufferGetBytesPerRow(pb), blk = block(width: CVPixelBufferGetWidth(pb))
        for (row, value) in [frame, sendMs].enumerated() {
            for bit in 0..<32 {
                let v: UInt8 = value >> UInt32(31 - bit) & 1 == 1 ? 255 : 0
                for y in 0..<blk {
                    memset(base + (row * blk + y) * bpr + bit * blk * 4, Int32(v), blk * 4)
                }
            }
        }
    }

    /// Reads the stamp back by sampling the block centres of a BGRA or bi-planar video buffer (luma above 127 is a one).
    public static func read(_ pb: CVPixelBuffer) -> (frame: UInt32, sendMs: UInt32)? {
        let format = CVPixelBufferGetPixelFormatType(pb)
        let planar = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        guard planar || format == kCVPixelFormatType_32BGRA else { return nil }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let address = planar ? CVPixelBufferGetBaseAddressOfPlane(pb, 0) : CVPixelBufferGetBaseAddress(pb)
        guard let base = address else { return nil }
        let bpr = planar ? CVPixelBufferGetBytesPerRowOfPlane(pb, 0) : CVPixelBufferGetBytesPerRow(pb)
        let blk = block(width: CVPixelBufferGetWidth(pb)), stride = planar ? 1 : 4
        guard CVPixelBufferGetHeight(pb) >= 2 * blk, CVPixelBufferGetWidth(pb) >= 32 * blk else { return nil }
        var out: [UInt32] = []
        for row in 0..<2 {
            var v: UInt32 = 0
            for bit in 0..<32 {
                let p = (base + (row * blk + blk / 2) * bpr + (bit * blk + blk / 2) * stride).assumingMemoryBound(to: UInt8.self)
                let luma = planar ? Int(p[0]) : (Int(p[0]) + Int(p[1]) + Int(p[2])) / 3
                v = v << 1 | (luma > 127 ? 1 : 0)
            }
            out.append(v)
        }
        return (out[0], out[1])
    }
}
