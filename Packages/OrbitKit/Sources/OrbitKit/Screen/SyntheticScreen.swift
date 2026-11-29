import CoreVideo
import Foundation

/// Generates test frames for `orbit-sim screen` and the tests: a horizontally scrolling gradient, a bouncing box and a `FrameStamp`.
/// (No real screen is captured, so no private content and no permission prompt.)
public final class SyntheticScreen {
    public let width: Int, height: Int
    private let strip: [UInt32] // 2 x width pixels of gradient, so any scroll offset is one contiguous copy

    public init(width: Int, height: Int) {
        self.width = width; self.height = height
        strip = (0..<(2 * width)).map { x in
            let t = Double(x % width) / Double(width)
            let r = UInt32(40 + 120 * t), g = UInt32(60 + 80 * (1 - t)), b = UInt32(200 - 100 * t)
            return 0xFF00_0000 | r << 16 | g << 8 | b // BGRA little-endian
        }
    }

    public func makeFrame(number: UInt32, sendMs: UInt32) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs, &pb) == kCVReturnSuccess, let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        if let base = CVPixelBufferGetBaseAddress(pb) {
            let bpr = CVPixelBufferGetBytesPerRow(pb), offset = Int(number) * 8 % width
            strip.withUnsafeBytes { s in
                for y in 0..<height { memcpy(base + y * bpr, s.baseAddress! + offset * 4, width * 4) }
            }
            let side = min(120, height / 4), period = max(1, 2 * (width - side))
            let p = Int(number) * 7 % period, x0 = p < width - side ? p : period - p
            let q = Int(number) * 5 % max(1, 2 * (height - side)), y0 = q < height - side ? q : 2 * (height - side) - q
            for y in y0..<min(height, y0 + side) {
                let row = (base + y * bpr + x0 * 4).assumingMemoryBound(to: UInt32.self)
                for x in 0..<side { row[x] = 0xFFFF_5030 }
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        FrameStamp.draw(frame: number, sendMs: sendMs, in: pb)
        return pb
    }
}
