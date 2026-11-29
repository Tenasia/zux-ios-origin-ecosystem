import Testing
import Foundation
@testable import OrbitKit

@Suite struct PairingTests {
    let fpMac = Data(repeating: 0xAA, count: 32), fpPeer = Data(repeating: 0xBB, count: 32)
    var proof: (String) -> String { { PairingProof.mac(code: $0, fpMac: fpMac, fpPeer: fpPeer).hex } }

    @Test func correctCodePairs() {
        var s = PairingSession()
        let code = s.start()!
        #expect(code.count == 6 && code.allSatisfy(\.isNumber))
        #expect(s.verify(peerProofHex: proof(code), fpMac: fpMac, fpPeer: fpPeer) == .ok)
        #expect(s.verify(peerProofHex: proof(code), fpMac: fpMac, fpPeer: fpPeer) == .noActiveCode) // single use
    }

    @Test func wrongCodeFailsAndBurnsTheCode() {
        var s = PairingSession()
        let code = s.start(code: "123456")!
        #expect(s.verify(peerProofHex: proof("000000"), fpMac: fpMac, fpPeer: fpPeer) == .wrongCode)
        #expect(s.verify(peerProofHex: proof(code), fpMac: fpMac, fpPeer: fpPeer) == .noActiveCode) // right code now useless
    }

    @Test func mitmFingerprintMismatchFails() {
        var s = PairingSession()
        let code = s.start()!
        // The peer computed its proof against a different Mac fingerprint (an attacker's certificate).
        let attacker = PairingProof.mac(code: code, fpMac: Data(repeating: 0xCC, count: 32), fpPeer: fpPeer).hex
        #expect(s.verify(peerProofHex: attacker, fpMac: fpMac, fpPeer: fpPeer) == .wrongCode)
        #expect(!PairingProof.isValid(hex: proof(code), code: code, fpMac: Data(repeating: 0xCC, count: 32), fpPeer: fpPeer))
    }

    @Test func expiresAfterTwoMinutes() {
        var s = PairingSession()
        let t0 = Date()
        let code = s.start(now: t0)!
        #expect(s.isActive(now: t0.addingTimeInterval(119)))
        #expect(s.verify(peerProofHex: proof(code), fpMac: fpMac, fpPeer: fpPeer, now: t0.addingTimeInterval(121)) == .expired)
    }

    @Test func locksOutAfterFiveFailuresPerMinute() {
        var s = PairingSession()
        let t0 = Date()
        for i in 0..<5 {
            _ = s.start(now: t0.addingTimeInterval(Double(i)), code: "111111")
            #expect(s.verify(peerProofHex: "00", fpMac: fpMac, fpPeer: fpPeer, now: t0.addingTimeInterval(Double(i))) == .wrongCode)
        }
        #expect(s.start(now: t0.addingTimeInterval(10)) == nil)
        #expect(s.start(now: t0.addingTimeInterval(65)) != nil) // window passed
    }

    @Test func pairedStoreRoundTripsAndReloadsFromDisk() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "orbit-\(UUID().uuidString)/paired.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = PairedStore(url: url)
        #expect(store.devices.isEmpty)
        try store.upsert(PairedDevice(id: "a", name: "A", kind: .phone, fingerprint: "ff"))
        try store.upsert(PairedDevice(id: "a", name: "A2", kind: .phone, fingerprint: "ee")) // replaces
        try store.upsert(PairedDevice(id: "b", name: "B", kind: .tablet, fingerprint: "dd"))
        #expect(PairedStore(url: url).devices.map(\.name) == ["A2", "B"])
        try store.remove(id: "a")
        #expect(store.devices.map(\.id) == ["b"])
    }
}
