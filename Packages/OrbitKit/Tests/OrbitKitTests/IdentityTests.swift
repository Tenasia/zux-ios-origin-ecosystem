import Testing
import Foundation
@testable import OrbitKit

@Suite struct IdentityTests {
    func tempDir() -> URL { FileManager.default.temporaryDirectory.appending(path: "orbit-test-\(UUID().uuidString)") }

    @Test func fingerprintStableAcrossReloads() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try FileIdentityStore(directory: dir).loadOrCreate()
        let second = try FileIdentityStore(directory: dir).loadOrCreate() // fresh store object = fresh launch
        #expect(first.fingerprint.count == 32)
        #expect(first.fingerprint == second.fingerprint)
    }

    @Test func differentDirectoriesGetDifferentIdentities() throws {
        let a = tempDir(), b = tempDir()
        defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
        #expect(try FileIdentityStore(directory: a).loadOrCreate().fingerprint != FileIdentityStore(directory: b).loadOrCreate().fingerprint)
    }

    @Test func filesArePrivate() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try FileIdentityStore(directory: dir).loadOrCreate()
        func mode(_ u: URL) throws -> Int { (try FileManager.default.attributesOfItem(atPath: u.path)[.posixPermissions] as! NSNumber).intValue }
        #expect(try mode(dir) == 0o700)
        #expect(try mode(dir.appending(path: "identity.p12")) == 0o600)
        #expect(try mode(dir.appending(path: "identity.p12.pw")) == 0o600)
    }

    @Test func deviceIDPersists() throws {
        let defaults = UserDefaults(suiteName: "orbit.test.\(UUID().uuidString)")!
        #expect(loadOrCreateDeviceID(defaults: defaults) == loadOrCreateDeviceID(defaults: defaults))
    }
}
