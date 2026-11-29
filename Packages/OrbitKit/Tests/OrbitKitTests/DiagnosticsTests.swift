import Foundation
import Testing
@testable import OrbitKit

struct DiagnosticsTests {
    @Test func neverContainsFingerprintsOrIdentityPassword() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "orbit-diag-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let identity = try FileIdentityStore(directory: dir).loadOrCreate()
        let password = try String(contentsOf: dir.appending(path: "identity.p12.pw"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!password.isEmpty)
        let fp = String(repeating: "ab12", count: 16)
        let paired = [PairedDevice(id: "p1", name: "Pixel", kind: .phone, fingerprint: fp), PairedDevice(id: "t1", name: "Tab", kind: .tablet, fingerprint: identity.fingerprintHex)]
        let text = Diagnostics.text(appVersion: "1.2.3", build: "7", os: "15.0", deviceID: "mac-id", paired: paired, online: ["p1"], port: 5000,
                                    listenerState: "ready", path: "satisfied [en0]",
                                    logs: ["pinned \(fp) and \(identity.fingerprintHex)", "ok"], now: Date(timeIntervalSince1970: 0))
        for secret in [fp, identity.fingerprintHex, password] { #expect(!text.contains(secret)) }
        #expect(text.contains("Pixel [phone], Tab [tablet]"))
        #expect(text.contains("Online (1): Pixel"))
        #expect(text.contains("port 5000, state ready"))
        #expect(text.contains("<redacted>"))
    }
}
