import Foundation
import CryptoKit

/// One 10 ms audio datagram (PROTOCOL.md §4): `"OA" | ver | flags | seq u32 BE | ts u32 BE` (12 B, authenticated as AAD),
/// AES-256-GCM ciphertext of 1920 B of s16le stereo, 16 B tag. Nonce = salt(4) ‖ 0x00000000 ‖ seq(4).
public struct AudioPacket: Equatable, Sendable {
    public static let headerLength = 12, tagLength = 16, payloadLength = 1920
    public static let datagramLength = headerLength + payloadLength + tagLength
    /// Samples per 10 ms frame at 48 kHz, which is also the `ts` step between packets.
    public static let framesPerPacket = 480

    public enum Failure: Error, Equatable { case badLength, badMagic, badVersion, badKeyOrSalt, authentication }

    public var flags: UInt8 = 0
    public var seq: UInt32
    public var ts: UInt32
    public var payload: Data

    public init(flags: UInt8 = 0, seq: UInt32, ts: UInt32, payload: Data) {
        self.flags = flags; self.seq = seq; self.ts = ts; self.payload = payload
    }

    private static func nonce(salt: Data, seq: UInt32) throws -> AES.GCM.Nonce {
        guard salt.count == 4 else { throw Failure.badKeyOrSalt }
        var n = Data(salt) + Data(count: 4)
        withUnsafeBytes(of: seq.bigEndian) { n.append(contentsOf: $0) }
        return try AES.GCM.Nonce(data: n)
    }

    private var header: Data {
        var h = Data([0x4F, 0x41, 1, flags])
        withUnsafeBytes(of: seq.bigEndian) { h.append(contentsOf: $0) }
        withUnsafeBytes(of: ts.bigEndian) { h.append(contentsOf: $0) }
        return h
    }

    public func seal(key: SymmetricKey, salt: Data) throws -> Data {
        guard payload.count == Self.payloadLength else { throw Failure.badLength }
        guard key.bitCount == 256 else { throw Failure.badKeyOrSalt }
        let h = header
        let box = try AES.GCM.seal(payload, using: key, nonce: Self.nonce(salt: salt, seq: seq), authenticating: h)
        return h + box.ciphertext + box.tag
    }

    public static func open(_ datagram: Data, key: SymmetricKey, salt: Data) throws -> AudioPacket {
        let d = Data(datagram) // normalize indices
        guard d.count == datagramLength else { throw Failure.badLength }
        guard d[0] == 0x4F, d[1] == 0x41 else { throw Failure.badMagic }
        guard d[2] == 1 else { throw Failure.badVersion }
        func u32(_ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 << 8 | UInt32(d[at + $1]) } }
        let seq = u32(4), ts = u32(8)
        do {
            let box = try AES.GCM.SealedBox(nonce: nonce(salt: salt, seq: seq), ciphertext: d[headerLength..<(datagramLength - tagLength)],
                                            tag: d[(datagramLength - tagLength)...])
            let plain = try AES.GCM.open(box, using: key, authenticating: d[0..<headerLength])
            return AudioPacket(flags: d[3], seq: seq, ts: ts, payload: plain)
        } catch let e as Failure { throw e } catch { throw Failure.authentication }
    }
}
