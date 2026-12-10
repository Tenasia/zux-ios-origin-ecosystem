import Testing
import Foundation
import Network
import CryptoKit
import Synchronization
@testable import OrbitKit

@MainActor @Suite struct AudioReceiverTests {
    final class Outbox: @unchecked Sendable {
        private let lock = NSLock(); private var items: [Message] = []
        func add(_ m: Message) { lock.lock(); items.append(m); lock.unlock() }
        var all: [Message] { lock.lock(); defer { lock.unlock() }; return items }
        var accept: (sid: String, port: Int, key: Data, salt: Data)? {
            for case .audioAccept(let sid, let port, let key, let salt) in all { return (sid, port, Data(base64Encoded: key)!, Data(base64Encoded: salt)!) }
            return nil
        }
        var stops: Int { all.filter { if case .audioStop = $0 { true } else { false } }.count }
    }

    struct Rig {
        let receiver: AudioReceiver, store: PairedStore, outbox = Outbox(), owner = NSObject()
        @MainActor func offer(host: String = "127.0.0.1", rate: Int = 48000) {
            receiver.handle(.audioOffer(sid: "s1", rate: rate, ch: 2, fmt: "s16le", frameMs: 10), peerID: "dev",
                            peerHost: .ipv4(IPv4Address(host)!), owner: owner) { [outbox] in outbox.add($0) }
        }
    }

    static func rig(idle: TimeInterval = 5, receive: Bool = true) throws -> Rig {
        let store = PairedStore(url: FileManager.default.temporaryDirectory.appending(path: "orbit-audio-\(UUID().uuidString).json"))
        try store.upsert(PairedDevice(id: "dev", name: "Dev", kind: .phone, fingerprint: "00", receiveAudio: receive))
        let mixer = AudioMixer(defaults: UserDefaults(suiteName: "orbit.test.\(UUID().uuidString)")!)
        mixer.masterVolume = 0 // never audible in tests
        return Rig(receiver: AudioReceiver(mixer: mixer, store: store, idleTimeout: idle), store: store)
    }

    static func waitUntil(_ seconds: Double = 5, _ cond: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if cond() { return true }; try? await Task.sleep(for: .milliseconds(20)) }
        return cond()
    }

    /// Sends `count` packets, 10 ms apart, to the accepted port.
    static func sendPackets(_ a: (sid: String, port: Int, key: Data, salt: Data), count: Int, from start: Int = 0) async throws {
        let udp = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(a.port))!, using: .udp)
        udp.start(queue: .global())
        defer { udp.cancel() }
        let payload = Data((0..<1920).map { UInt8(truncatingIfNeeded: $0) })
        for n in start..<(start + count) {
            let d = try AudioPacket(seq: UInt32(n), ts: UInt32(n * 480), payload: payload).seal(key: SymmetricKey(data: a.key), salt: a.salt)
            udp.send(content: d, completion: .idempotent)
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func offerGetsAcceptAndPacketsReachTheBuffer() async throws {
        let r = try Self.rig()
        r.offer()
        #expect(await Self.waitUntil { r.outbox.accept != nil })
        let a = try #require(r.outbox.accept)
        #expect(a.sid == "s1" && a.port > 0 && a.key.count == 32 && a.salt.count == 4)
        #expect(r.receiver.active == ["dev"])
        try await Self.sendPackets(a, count: 60)
        #expect(await Self.waitUntil { (r.receiver.counters(id: "dev")?.played ?? 0) > 10 })
        r.receiver.handle(.audioStop(sid: "s1"), peerID: "dev", peerHost: nil, owner: r.owner) { _ in }
        #expect(r.receiver.active.isEmpty)
    }

    @Test func datagramsFromAnotherHostAreIgnored() async throws {
        // This test inspects live counters. Allow headroom for scheduling on a busy runner.
        let r = try Self.rig(idle: 30)
        r.offer(host: "10.255.255.1") // the control connection says the device is elsewhere; the test sends from 127.0.0.1
        #expect(await Self.waitUntil { r.outbox.accept != nil })
        try await Self.sendPackets(try #require(r.outbox.accept), count: 30)
        #expect(r.receiver.counters(id: "dev")?.played == 0)
    }

    @Test func silenceTearsTheStreamDownAndTellsTheDevice() async throws {
        let r = try Self.rig(idle: 0.5)
        r.offer()
        #expect(await Self.waitUntil { r.outbox.accept != nil })
        #expect(await Self.waitUntil { r.receiver.active.isEmpty })
        #expect(r.outbox.stops == 1)
    }

    @Test func controlDisconnectTearsDown() async throws {
        let r = try Self.rig()
        r.offer()
        #expect(await Self.waitUntil { r.receiver.active == ["dev"] })
        r.receiver.connectionClosed(peerID: "dev", owner: r.owner)
        #expect(r.receiver.active.isEmpty)
    }

    @Test func toggleOffRefusesAndStopsRunningStreams() async throws {
        let off = try Self.rig(receive: false)
        off.offer()
        #expect(await Self.waitUntil { off.outbox.stops == 1 })
        #expect(off.outbox.accept == nil && off.receiver.active.isEmpty)

        let r = try Self.rig()
        r.offer()
        #expect(await Self.waitUntil { r.receiver.active == ["dev"] })
        r.receiver.setReceiveAudio(id: "dev", false)
        #expect(r.receiver.active.isEmpty && r.outbox.stops == 1)
        #expect(r.store.device(id: "dev")?.receiveAudio == false)
    }

    @Test func unsupportedFormatIsRefused() async throws {
        let r = try Self.rig()
        r.offer(rate: 44100)
        #expect(await Self.waitUntil { r.outbox.stops == 1 })
        #expect(r.outbox.all.contains { if case .error(let code, _) = $0 { code == "bad_audio_offer" } else { false } })
    }

    @Test func receiveAudioDefaultsOnForOldRecords() throws {
        let old = Data(#"[{"id":"a","name":"n","kind":"phone","fingerprint":"00"}]"#.utf8)
        let d = try JSONDecoder().decode([PairedDevice].self, from: old)
        #expect(d[0].receiveAudio && d[0].volume == 1)
    }

    @Test func hostKeyIgnoresZoneAndMappedPrefix() {
        #expect(AudioReceiver.hostKey(.ipv6(IPv6Address("fe80::1%en0")!)) == AudioReceiver.hostKey(.ipv6(IPv6Address("fe80::1")!)))
        #expect(AudioReceiver.hostKey(.ipv4(IPv4Address("10.0.0.2")!)) == "10.0.0.2")
    }
}
