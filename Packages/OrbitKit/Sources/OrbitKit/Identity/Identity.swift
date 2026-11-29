import Foundation
import CryptoKit
import Security
import X509
import SwiftASN1

public extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

/// A device's long-term TLS identity: P-256 key + self-signed certificate.
public struct Identity: @unchecked Sendable { // SecIdentity is an immutable, thread-safe CF object
    public let secIdentity: SecIdentity
    /// SHA-256 of the DER certificate (32 bytes).
    public let fingerprint: Data
    public var fingerprintHex: String { fingerprint.hex }

    public init(secIdentity: SecIdentity) throws {
        var cert: SecCertificate?
        guard SecIdentityCopyCertificate(secIdentity, &cert) == errSecSuccess, let cert else { throw IdentityError.keychain(errSecInternalError) }
        self.secIdentity = secIdentity
        self.fingerprint = Data(SHA256.hash(data: SecCertificateCopyData(cert) as Data))
    }
}

public enum IdentityError: Error { case keychain(OSStatus), certificate(String) }

public protocol IdentityStore: Sendable {
    func loadOrCreate() throws -> Identity
}

/// Stores the key and certificate in the file-based (login) keychain under `label`.
/// The data-protection keychain would need a keychain-access-groups entitlement, which needs a Team ID.
public struct KeychainIdentityStore: IdentityStore {
    public let label: String
    public init(label: String) { self.label = label }

    public func loadOrCreate() throws -> Identity {
        if let found = try find() { return try Identity(secIdentity: found) }
        try create()
        guard let found = try find() else { throw IdentityError.keychain(errSecItemNotFound) }
        return try Identity(secIdentity: found)
    }

    /// Removes the key and certificate (used by tests and by anything that needs to reset the identity).
    public func delete() {
        for cls in [kSecClassKey, kSecClassCertificate] {
            SecItemDelete([kSecClass: cls, kSecAttrLabel: label, kSecMatchLimit: kSecMatchLimitAll] as CFDictionary)
        }
    }

    // Query the certificate by label and derive the identity: kSecAttrLabel is not honoured for kSecClassIdentity queries.
    private func find() throws -> SecIdentity? {
        var out: CFTypeRef?
        let status = SecItemCopyMatching([kSecClass: kSecClassCertificate, kSecAttrLabel: label,
                                          kSecReturnRef: true, kSecMatchLimit: kSecMatchLimitOne] as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let out else { throw IdentityError.keychain(status) }
        var identity: SecIdentity?
        let s = SecIdentityCreateWithCertificate(nil, out as! SecCertificate, &identity) // out is a SecCertificate for this class
        if s == errSecItemNotFound { return nil }
        guard s == errSecSuccess, let identity else { throw IdentityError.keychain(s) }
        return identity
    }

    private func create() throws {
        // File-based keychain items need an explicit keychain; the default target for SecItemAdd/SecKeyCreateRandomKey without
        // entitlements is the data-protection keychain, which fails with errSecMissingEntitlement (-34018).
        var keychain: SecKeychain?
        guard SecKeychainCopyDefault(&keychain) == errSecSuccess, let keychain else { throw IdentityError.keychain(errSecNoDefaultKeychain) }

        var error: Unmanaged<CFError>?
        guard let secKey = SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256,
                                                  kSecAttrIsPermanent: true, kSecAttrLabel: label, kSecUseKeychain: keychain] as CFDictionary,
                                                 &error) else { throw IdentityError.certificate("SecKeyCreateRandomKey: \(error!.takeRetainedValue())") }
        let der = try Self.selfSignedCertificateDER(key: Certificate.PrivateKey(secKey), commonName: label)
        guard let cert = SecCertificateCreateWithData(nil, der as CFData) else { delete(); throw IdentityError.certificate("SecCertificateCreateWithData") }
        let status = SecItemAdd([kSecClass: kSecClassCertificate, kSecValueRef: cert, kSecAttrLabel: label, kSecUseKeychain: keychain] as CFDictionary, nil)
        guard status == errSecSuccess else { delete(); throw IdentityError.keychain(status) }
    }

    static func selfSignedCertificateDER(key privateKey: Certificate.PrivateKey, commonName: String) throws -> Data {
        let name = try DistinguishedName { CommonName(commonName) }
        let now = Date()
        let cert = try Certificate(
            version: .v3, serialNumber: Certificate.SerialNumber(), publicKey: privateKey.publicKey,
            notValidBefore: now.addingTimeInterval(-3600), notValidAfter: now.addingTimeInterval(10 * 365 * 86400),
            issuer: name, subject: name, signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try Certificate.Extensions {
                Critical(BasicConstraints.notCertificateAuthority)
                Critical(KeyUsage(digitalSignature: true))
                try ExtendedKeyUsage([.serverAuth, .clientAuth])
            },
            issuerPrivateKey: privateKey)
        var serializer = DER.Serializer()
        try cert.serialize(into: &serializer)
        return Data(serializer.serializedBytes)
    }
}

/// Stable per-install device ID (UUID string kept in UserDefaults).
public func loadOrCreateDeviceID(defaults: UserDefaults = .standard, key: String = "orbit.deviceId") -> String {
    if let id = defaults.string(forKey: key) { return id }
    let id = UUID().uuidString.lowercased()
    defaults.set(id, forKey: key)
    return id
}
