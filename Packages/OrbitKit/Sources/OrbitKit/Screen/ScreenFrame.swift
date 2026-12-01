import Foundation

public enum ScreenCodec: String, CaseIterable, Sendable { case h264, hevc }

public enum ScreenFrameType: UInt8, Sendable { case config = 0, keyframe = 1, frame = 2 }

/// One unit of the screen stream (PROTOCOL.md §6). `payload` is Annex-B.
public struct ScreenFrame: Sendable, Equatable {
    public var type: ScreenFrameType, ptsUs: UInt64, payload: Data
    public init(type: ScreenFrameType, ptsUs: UInt64, payload: Data) { self.type = type; self.ptsUs = ptsUs; self.payload = payload }
}

public enum ScreenFrameError: Error, Equatable {
    case oversize(Int), tooShort(Int), badType(UInt8)
}

/// `[u32 BE len][u8 type][u64 BE pts_us][payload]`, where `len` counts everything after itself (9 + payload), at most 8 MiB.
public enum ScreenFraming {
    public static let maxLength = 8 << 20
    static let headerLength = 9

    public static func encode(_ f: ScreenFrame) -> Data {
        var out = Data(capacity: 13 + f.payload.count)
        withUnsafeBytes(of: UInt32(headerLength + f.payload.count).bigEndian) { out.append(contentsOf: $0) }
        out.append(f.type.rawValue)
        withUnsafeBytes(of: f.ptsUs.bigEndian) { out.append(contentsOf: $0) }
        out.append(f.payload)
        return out
    }

    /// Checks a screen offer: at most 4096 x 4096 and 120 fps.
    public static func validate(codec: String, w: Int, h: Int, fps: Int) -> String? {
        guard ScreenCodec(rawValue: codec) != nil else { return "unsupported codec \(codec)" }
        guard (16...4096).contains(w), (16...4096).contains(h) else { return "bad size \(w)x\(h)" }
        guard (1...120).contains(fps) else { return "bad fps \(fps)" }
        return nil
    }
}

/// Accumulates bytes from arbitrary read boundaries and yields complete frames.
public struct ScreenFrameParser: Sendable {
    private var buffer = Data()
    public init() {}

    /// Throws as soon as a header is invalid (oversize, shorter than the 9 header bytes, unknown type); the caller must then close.
    public mutating func append(_ data: Data) throws -> [ScreenFrame] {
        buffer.append(data)
        var frames: [ScreenFrame] = [], at = buffer.startIndex
        while buffer.endIndex - at >= 4 {
            let length = (0..<4).reduce(0) { $0 << 8 | Int(buffer[at + $1]) }
            guard length <= ScreenFraming.maxLength else { throw ScreenFrameError.oversize(length) }
            guard length >= ScreenFraming.headerLength else { throw ScreenFrameError.tooShort(length) }
            guard buffer.endIndex - at >= 5 else { break }
            guard let type = ScreenFrameType(rawValue: buffer[at + 4]) else { throw ScreenFrameError.badType(buffer[at + 4]) }
            guard buffer.endIndex - at >= 4 + length else { break }
            let pts = (5..<13).reduce(UInt64(0)) { $0 << 8 | UInt64(buffer[at + $1]) }
            frames.append(ScreenFrame(type: type, ptsUs: pts, payload: Data(buffer[(at + 13)..<(at + 4 + length)])))
            at += 4 + length
        }
        buffer = Data(buffer[at...])
        return frames
    }
}

/// Annex-B (start-code) and AVCC (length-prefixed) conversions for H.264.
enum AnnexB {
    /// NAL units without their start codes.
    static func nalUnits(_ data: Data) -> [Data] {
        let b = [UInt8](data)
        var starts: [(sc: Int, nal: Int)] = []
        var i = 0
        while i + 3 <= b.count {
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 { starts.append((i, i + 3)); i += 3 } else { i += 1 }
        }
        return starts.enumerated().compactMap { k, s in
            var end = k + 1 < starts.count ? starts[k + 1].sc : b.count
            while end > s.nal, b[end - 1] == 0 { end -= 1 } // the zero of a 4-byte start code
            return end > s.nal ? Data(b[s.nal..<end]) : nil
        }
    }

    static func avcc(_ nals: [Data]) -> Data {
        var out = Data()
        for n in nals {
            withUnsafeBytes(of: UInt32(n.count).bigEndian) { out.append(contentsOf: $0) }
            out.append(n)
        }
        return out
    }

    static func annexB(fromAVCC data: Data) -> Data {
        var out = Data(), at = data.startIndex
        while data.endIndex - at >= 4 {
            let n = (0..<4).reduce(0) { $0 << 8 | Int(data[at + $1]) }
            guard at + 4 + n <= data.endIndex else { break }
            out.append(contentsOf: [0, 0, 0, 1])
            out.append(data[(at + 4)..<(at + 4 + n)])
            at += 4 + n
        }
        return out
    }

    static func annexB(_ nals: [Data]) -> Data {
        nals.reduce(into: Data()) { $0.append(contentsOf: [0, 0, 0, 1]); $0.append($1) }
    }
}
