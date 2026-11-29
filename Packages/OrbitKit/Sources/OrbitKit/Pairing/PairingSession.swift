import Foundation
import CryptoKit

public enum PairingProof {
    private static func message(_ fpMac: Data, _ fpPeer: Data) -> Data { Data("orbit-pair-v1".utf8) + fpMac + fpPeer }

    /// HMAC-SHA256(key = UTF-8 code, msg = "orbit-pair-v1" ‖ fpMac ‖ fpPeer), raw 32-byte fingerprints (PROTOCOL.md §3.2).
    public static func mac(code: String, fpMac: Data, fpPeer: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message(fpMac, fpPeer), using: SymmetricKey(data: Data(code.utf8))))
    }

    /// Constant-time check of a received hex proof.
    public static func isValid(hex received: String, code: String, fpMac: Data, fpPeer: Data) -> Bool {
        guard let bytes = Data(hex: received) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(bytes, authenticating: message(fpMac, fpPeer), using: SymmetricKey(data: Data(code.utf8)))
    }
}

extension Data {
    init?(hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var out = Data(capacity: hex.count / 2)
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
            out.append(b); i = j
        }
        self = out
    }
}

/// Host side of pairing: owns the one-time code, its expiry and the failure lockout.
public struct PairingSession: Sendable {
    public enum Outcome: Equatable, Sendable { case ok, wrongCode, expired, noActiveCode, lockedOut }

    public let ttl: TimeInterval, maxFailures: Int, lockoutWindow: TimeInterval
    public private(set) var code: String?
    private var startedAt = Date.distantPast
    private var failures: [Date] = []

    public init(ttl: TimeInterval = 120, maxFailures: Int = 5, lockoutWindow: TimeInterval = 60) {
        self.ttl = ttl; self.maxFailures = maxFailures; self.lockoutWindow = lockoutWindow
    }

    public func isLockedOut(now: Date = Date()) -> Bool {
        failures.filter { now.timeIntervalSince($0) < lockoutWindow }.count >= maxFailures
    }

    public func isActive(now: Date = Date()) -> Bool { code != nil && now.timeIntervalSince(startedAt) < ttl }

    /// Starts a new 6-digit code, or returns nil while locked out.
    public mutating func start(now: Date = Date(), code: String? = nil) -> String? {
        guard !isLockedOut(now: now) else { return nil }
        let c = code ?? String(format: "%06d", Int.random(in: 0...999_999))
        self.code = c; startedAt = now
        return c
    }

    public mutating func cancel() { code = nil }

    /// Checks the peer's proof. The code is single-use: any attempt (right or wrong) consumes it.
    public mutating func verify(peerProofHex: String, fpMac: Data, fpPeer: Data, now: Date = Date()) -> Outcome {
        if isLockedOut(now: now) { return .lockedOut }
        guard let code else { return .noActiveCode }
        self.code = nil
        guard now.timeIntervalSince(startedAt) < ttl else { return .expired }
        if PairingProof.isValid(hex: peerProofHex, code: code, fpMac: fpMac, fpPeer: fpPeer) { return .ok }
        failures.append(now)
        return .wrongCode
    }
}
