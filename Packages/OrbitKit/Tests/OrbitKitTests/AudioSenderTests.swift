import Testing
import Foundation
import Network
import CryptoKit
import CoreAudio
import Synchronization
@testable import OrbitKit

/// A capture the test drives by hand: `emit` plays the part of the converter thread, `fail` of a tap failure.
final class FakeCapture: CaptureSource, @unchecked Sendable {
    private let lock = NSLock()
    private var deliver: (@Sendable (Data) -> Void)?, onEvent: (@Sendable (CaptureEvent) -> Void)?
    private(set) var modes: [TapMode] = [], stops = 0
    var running: Bool { lock.withLock { deliver != nil } }
    func start(mode: TapMode, deliver: @escaping @Sendable (Data) -> Void, onEvent: @escaping @Sendable (CaptureEvent) -> Void) throws {
        lock.withLock { modes.append(mode); self.deliver = deliver; self.onEvent = onEvent }
    }
    func stop() { lock.withLock { stops += 1; deliver = nil } }
    /// Block `n` carries `n` in every byte, so a receiver can tell which block it got.
    func emit(_ n: Int) { lock.withLock { deliver }?(Data(repeating: UInt8(truncatingIfNeeded: n), count: AudioPacket.payloadLength)) }
    func fail(_ f: TapFailure) { lock.withLock { onEvent }?(.failure(f)) }
}

/// A fake device: a UDP listener on a free port with its own key and salt, decrypting whatever arrives.
final class DeviceSink: @unchecked Sendable {
    let key = SymmetricKey(size: .bits256), salt = Data([1, 2, 3, 4])
    private let lock = NSLock()
    private var packets: [AudioPacket] = [], bad = 0
    private var listener: NWListener?
    var received: [AudioPacket] { lock.withLock { packets } }
    var rejected: Int { lock.withLock { bad } }
    var port = 0

    init() async throws {
        let l = try NWListener(using: .udp)
        l.newConnectionHandler = { [self] c in c.start(queue: .global()); loop(c) }
        listener = l
        port = Int(try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
            let once = OnceBox(cont)
            l.stateUpdateHandler = { s in
                if case .ready = s { once.resume(.success(l.port?.rawValue ?? 0)) }
                if case .failed(let e) = s { once.resume(.failure(e)) }
            }
            l.start(queue: .global())
        })
    }
    private func loop(_ c: NWConnection) {
        c.receiveMessage { [self] data, _, _, error in
            if let data {
                if let p = try? AudioPacket.open(data, key: key, salt: salt) { lock.withLock { packets.append(p) } } else { lock.withLock { bad += 1 } }
            }
            if error == nil { loop(c) }
        }
    }
    func close() { listener?.cancel() }
    var accept: Message { .audioAccept(sid: "", udpPort: port, key: Data(key.withUnsafeBytes { Array($0) }).base64EncodedString(), salt: salt.base64EncodedString()) }
}

final class Wire: @unchecked Sendable {
    private let lock = NSLock(); private var items: [Message] = []
    func add(_ m: Message) { lock.withLock { items.append(m) } }
    var all: [Message] { lock.withLock { items } }
    var offer: String? { for case .audioOffer(let sid, _, _, _, _) in all { return sid }; return nil }
    var stops: Int { all.filter { if case .audioStop = $0 { true } else { false } }.count }
}

@MainActor @Suite struct AudioSenderTests {
    let owner = NSObject()

    func make(mode: TapMode = .mirror, timeout: TimeInterval = 10) -> (AudioSender, FakeCapture) {
        let fake = FakeCapture()
        return (AudioSender(mode: mode, offerTimeout: timeout) { fake }, fake)
    }

    /// Offers to `id` and answers as the device would. Returns the wire carrying the Mac's messages to that device.
    func connect(_ tx: AudioSender, id: String, sink: DeviceSink) async throws -> Wire {
        let wire = Wire()
        tx.start(peerID: id, peerName: id, peerHost: .ipv4(.loopback), owner: owner) { wire.add($0) }
        let sid = try #require(wire.offer)
        guard case let .audioAccept(_, port, key, salt) = sink.accept else { fatalError() }
        tx.handle(.audioAccept(sid: sid, udpPort: port, key: key, salt: salt), peerID: id)
        return wire
    }

    func wait(_ seconds: Double = 5, _ cond: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if cond() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
        return cond()
    }

    @Test func messagesRouteToTheRightRoleInBothDirections() {
        #expect(Message.audioOffer(sid: "s", rate: 48000, ch: 2, fmt: "s16le", frameMs: 10).audioRoute == (true, false)) // someone sends to us
        #expect(Message.audioAccept(sid: "s", udpPort: 1, key: "", salt: "").audioRoute == (false, true)) // the answer to our offer
        #expect(Message.audioStop(sid: "s").audioRoute == (true, true)) // either, told apart by sid
        #expect(Message.ping(ts: 1).audioRoute == (false, false))
    }

    @Test func offerCarriesTheFormatAndAcceptStartsPacketsPacedByTheCapture() async throws {
        let (tx, fake) = make(mode: .move)
        let device = try await DeviceSink(); defer { device.close() }
        let wire = try await connect(tx, id: "a", sink: device)
        #expect(wire.all.first == .audioOffer(sid: try #require(wire.offer), rate: 48000, ch: 2, fmt: "s16le", frameMs: 10))
        #expect(fake.modes == [.move] && tx.sending == ["a"])
        let start = Date()
        for n in 0..<50 { fake.emit(n); try await Task.sleep(for: .milliseconds(10)) } // 0.5 s of audio at the capture's pace
        #expect(await wait { device.received.count == 50 })
        let packets = device.received.sorted { $0.seq < $1.seq }
        for (n, p) in packets.enumerated() {
            #expect(p.seq == UInt32(n))
            #expect(p.ts == UInt32(n * 480)) // ts steps by 480 samples = 10 ms
            #expect(p.payload == Data(repeating: UInt8(n), count: 1920))
        }
        #expect(Date().timeIntervalSince(start) >= 0.45 && device.rejected == 0)
    }

    @Test func oneCaptureFansOutToTwoReceiversOverLoopback() async throws {
        let (tx, fake) = make()
        let a = try await DeviceSink(), b = try await DeviceSink(); defer { a.close(); b.close() }
        _ = try await connect(tx, id: "a", sink: a)
        _ = try await connect(tx, id: "b", sink: b)
        #expect(fake.modes.count == 1) // one tap for both
        for n in 0..<30 { fake.emit(n); try await Task.sleep(for: .milliseconds(10)) }
        #expect(await wait { a.received.count >= 30 && b.received.count >= 30 })
        let pa = a.received.sorted { $0.seq < $1.seq }.prefix(30), pb = b.received.sorted { $0.seq < $1.seq }.prefix(30)
        for (x, y) in zip(pa, pb) { #expect(x.payload == y.payload && x.ts == y.ts) } // same audio, each under its own key
        #expect(a.key != b.key)
        // Stopping one keeps the capture for the other; stopping the last ends it.
        tx.stop(peerID: "a", reason: "test", notify: true)
        #expect(fake.running && tx.sending == ["b"])
        tx.stop(peerID: "b", reason: "test", notify: true)
        #expect(!fake.running && tx.sending.isEmpty)
    }

    @Test func deviceStopDisconnectAndNoAnswerAllTearDown() async throws {
        let (tx, fake) = make(timeout: 0.3)
        let d = try await DeviceSink(); defer { d.close() }
        let w = try await connect(tx, id: "a", sink: d)
        tx.handle(.audioStop(sid: "other"), peerID: "a")
        #expect(tx.sending == ["a"]) // a stop for another sid is ignored
        tx.handle(.audioStop(sid: try #require(w.offer)), peerID: "a")
        #expect(tx.sending.isEmpty && !fake.running && w.stops == 0)

        _ = try await connect(tx, id: "a", sink: d)
        tx.connectionClosed(peerID: "a", owner: NSObject()) // some older connection: ignored
        #expect(tx.sending == ["a"])
        tx.connectionClosed(peerID: "a", owner: owner)
        #expect(tx.sending.isEmpty && !fake.running)

        let silent = Wire()
        tx.start(peerID: "z", peerName: "z", peerHost: .ipv4(.loopback), owner: owner) { silent.add($0) }
        #expect(await wait { tx.sending.isEmpty })
        #expect(silent.stops == 1) // refused after the timeout, and the device is told
    }

    @Test func modeChangeWhileSendingRestartsTheTap() async throws {
        let (tx, fake) = make(mode: .mirror)
        let d = try await DeviceSink(); defer { d.close() }
        _ = try await connect(tx, id: "a", sink: d)
        tx.setMode(.move)
        #expect(fake.modes == [.mirror, .move] && fake.stops == 1 && fake.running)
        tx.setMode(.move)
        #expect(fake.modes.count == 2)
    }

    @Test func tapFailureEndsEveryStreamAndTellsTheDevices() async throws {
        let (tx, fake) = make()
        let a = try await DeviceSink(), b = try await DeviceSink(); defer { a.close(); b.close() }
        let wa = try await connect(tx, id: "a", sink: a), wb = try await connect(tx, id: "b", sink: b)
        fake.fail(.permissionDenied)
        #expect(await wait { tx.sending.isEmpty })
        #expect(tx.status == .denied && wa.stops == 1 && wb.stops == 1 && !fake.running)
    }

    @Test func teardownIsIdempotent() async throws {
        let (tx, fake) = make()
        let d = try await DeviceSink(); defer { d.close() }
        let w = try await connect(tx, id: "a", sink: d)
        tx.stopAll(reason: "test"); tx.stopAll(reason: "again")
        tx.stop(peerID: "a", reason: "third", notify: true)
        #expect(w.stops == 1 && !fake.running && tx.sending.isEmpty)
        let tap = SystemAudioTap(); tap.stop(); tap.stop() // never started: nothing to destroy, no crash
    }

    @Test func badAcceptIsRefused() async throws {
        let (tx, fake) = make()
        let w = Wire()
        tx.start(peerID: "a", peerName: "a", peerHost: .ipv4(.loopback), owner: owner) { w.add($0) }
        tx.handle(.audioAccept(sid: try #require(w.offer), udpPort: 5000, key: "AAAA", salt: "AAAAAA=="), peerID: "a") // 3-byte key
        #expect(tx.sending.isEmpty && w.stops == 1 && fake.modes.isEmpty)
    }

    @Test func ringKeepsInterleavedStereoFromInterleavedAndPlanarBuffers() {
        let ring = SampleRing()
        let one = AudioBufferList.allocate(maximumBuffers: 1)
        var inter: [Float] = [1, 2, 3, 4]
        inter.withUnsafeMutableBytes { one[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: 16, mData: $0.baseAddress) }
        ring.write(one.unsafeMutablePointer)
        let two = AudioBufferList.allocate(maximumBuffers: 2)
        var l: [Float] = [5, 6], r: [Float] = [7, 8]
        l.withUnsafeMutableBytes { two[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: $0.baseAddress) }
        r.withUnsafeMutableBytes { two[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: $0.baseAddress) }
        ring.write(two.unsafeMutablePointer)
        var out = [Float](repeating: 0, count: 16)
        let n = out.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, maxFrames: 8) }
        #expect(n == 4 && Array(out.prefix(8)) == [1, 2, 3, 4, 5, 7, 6, 8])
        free(one.unsafeMutablePointer); free(two.unsafeMutablePointer)
    }
}

@Suite struct TapDescriptionTests {
    @Test func productTapExcludesOrbitByBundleIDAndIsExclusive() {
        let d = SystemAudioTap.productDescription(ownObject: nil, bundleID: "com.tenasia.orbit")
        #expect(d.isExclusive)
        if #available(macOS 26, *) { #expect(d.bundleIDs == ["com.tenasia.orbit"]) }
        let withObject = SystemAudioTap.productDescription(ownObject: 42, bundleID: "com.tenasia.orbit")
        #expect(withObject.isExclusive && withObject.processes == [42])
    }
}
