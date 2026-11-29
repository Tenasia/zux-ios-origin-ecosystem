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
        guard SecIdentityCopyCertificate(secIdentity, &cert) == errSecSuccess, let cert else { throw IdentityError.pkcs12(errSecInternalError) }
        self.secIdentity = secIdentity
        self.fingerprint = Data(SHA256.hash(data: SecCertificateCopyData(cert) as Data))
    }
}

public enum IdentityError: Error { case pkcs12(OSStatus), certificate(String), openssl(String) }

public protocol IdentityStore: Sendable {
    func loadOrCreate() throws -> Identity
}

/// Keeps the identity as a PKCS#12 file (`identity.p12` + `identity.p12.pw`) in `directory` and imports it in memory only.
/// Nothing touches the keychain, so there are no keychain-ACL prompts across rebuilds, sim runs or Sparkle updates.
// shortcut: key protection is file permissions only (same as ~/.ssh); move into the keychain if Orbit ever gets a Team ID
public struct FileIdentityStore: IdentityStore {
    public let directory: URL
    public init(directory: URL) { self.directory = directory }

    public static var appDirectory: URL { URL.applicationSupportDirectory.appending(path: "Orbit") }

    private var p12URL: URL { directory.appending(path: "identity.p12") }
    private var passwordURL: URL { directory.appending(path: "identity.p12.pw") }

    public func loadOrCreate() throws -> Identity {
        let fm = FileManager.default
        if fm.fileExists(atPath: p12URL.path), fm.fileExists(atPath: passwordURL.path) { return try load() }
        // About 1 in 130 freshly generated keys yields a PKCS#12 that SecPKCS12Import reads without an identity (data-dependent,
        // not a race), so check a new identity by loading it and generate another key if needed.
        var failure: Error = IdentityError.certificate("cannot create identity")
        for _ in 0..<5 {
            try create()
            do { return try load() } catch { failure = error }
        }
        throw failure
    }

    private func load() throws -> Identity {
        let password = String(decoding: try Data(contentsOf: passwordURL), as: UTF8.self)
        var items: CFArray?
        let status = SecPKCS12Import(try Data(contentsOf: p12URL) as CFData,
                                     [kSecImportExportPassphrase: password, kSecImportToMemoryOnly: true] as CFDictionary, &items)
        guard status == errSecSuccess else { throw IdentityError.pkcs12(status) }
        guard let first = (items as? [[String: Any]])?.first, let identity = first[kSecImportItemIdentity as String] else {
            throw IdentityError.certificate("p12 contains no identity")
        }
        return try Identity(secIdentity: identity as! SecIdentity) // the import item is a SecIdentity by contract
    }

    private func create() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let key = P256.Signing.PrivateKey()
        let der = try Self.selfSignedCertificateDER(key: Certificate.PrivateKey(key), commonName: "Orbit \(UUID().uuidString)")

        let tmp = fm.temporaryDirectory.appending(path: "orbit-id-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: tmp) }
        let keyPEM = tmp.appending(path: "key.pem"), certPEM = tmp.appending(path: "cert.pem")
        try Self.write(Data(key.pemRepresentation.utf8), to: keyPEM)
        let b64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        try Self.write(Data("-----BEGIN CERTIFICATE-----\n\(b64)\n-----END CERTIFICATE-----\n".utf8), to: certPEM)

        let password = Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        let out = tmp.appending(path: "identity.p12")
        let openssl = Process()
        openssl.executableURL = URL(filePath: "/usr/bin/openssl")
        openssl.arguments = ["pkcs12", "-export", "-inkey", keyPEM.path, "-in", certPEM.path, "-name", "Orbit",
                             "-passout", "pass:\(password)", "-out", out.path]
        let stderr = Pipe()
        openssl.standardError = stderr
        try openssl.run()
        openssl.waitUntilExit()
        guard openssl.terminationStatus == 0 else {
            throw IdentityError.openssl(String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }
        try Self.write(Data(contentsOf: out), to: p12URL)
        try Self.write(Data(password.utf8), to: passwordURL)
    }

    /// Writes with mode 0600 from the start (no window where the file is world-readable).
    private static func write(_ data: Data, to url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        guard FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw IdentityError.certificate("cannot write \(url.path)")
        }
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
