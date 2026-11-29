import Testing
import Foundation
@testable import OrbitKit

@Suite struct IdentityTests {
    @Test func fingerprintStableAcrossReloads() throws {
        let store = KeychainIdentityStore(label: "com.tenasia.orbit.test.\(UUID().uuidString)")
        defer { store.delete() }
        let first = try store.loadOrCreate()
        let second = try store.loadOrCreate()
        #expect(first.fingerprint.count == 32)
        #expect(first.fingerprint == second.fingerprint)
    }

    @Test func differentLabelsGetDifferentIdentities() throws {
        let a = KeychainIdentityStore(label: "com.tenasia.orbit.test.\(UUID().uuidString)")
        let b = KeychainIdentityStore(label: "com.tenasia.orbit.test.\(UUID().uuidString)")
        defer { a.delete(); b.delete() }
        let fa = try a.loadOrCreate().fingerprint
        let fb = try b.loadOrCreate().fingerprint
        #expect(fa != fb)
    }

    @Test func deviceIDPersists() throws {
        let defaults = UserDefaults(suiteName: "orbit.test.\(UUID().uuidString)")!
        #expect(loadOrCreateDeviceID(defaults: defaults) == loadOrCreateDeviceID(defaults: defaults))
    }
}
