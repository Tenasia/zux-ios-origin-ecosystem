import Foundation

public enum FrameError: Error, Equatable {
    case oversize(Int)
}

/// Control-channel framing: `[u32 big-endian length][payload]`, payload at most 1 MiB.
public enum Frame {
    public static let maxLength = 1 << 20

    public static func encode(_ payload: Data) throws -> Data {
        guard payload.count <= maxLength else { throw FrameError.oversize(payload.count) }
        var out = Data(capacity: 4 + payload.count)
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }
}

/// Accumulates bytes from arbitrary read boundaries and yields complete payloads.
public struct FrameDecoder: Sendable {
    private var buffer = Data()
    public init() {}

    /// Throws `FrameError.oversize` as soon as a header announces more than `Frame.maxLength`; the caller must then close.
    public mutating func append(_ data: Data) throws -> [Data] {
        buffer.append(data)
        var frames: [Data] = []
        while buffer.count >= 4 {
            let b = buffer.startIndex
            let length = Int(buffer[b]) << 24 | Int(buffer[b + 1]) << 16 | Int(buffer[b + 2]) << 8 | Int(buffer[b + 3])
            guard length <= Frame.maxLength else { throw FrameError.oversize(length) }
            guard buffer.count >= 4 + length else { break }
            frames.append(Data(buffer[(b + 4)..<(b + 4 + length)]))
            buffer = Data(buffer.dropFirst(4 + length))
        }
        return frames
    }
}
