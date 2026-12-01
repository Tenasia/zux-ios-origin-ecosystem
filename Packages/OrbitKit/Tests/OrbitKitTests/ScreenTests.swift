import Testing
import Foundation
import CoreVideo
import Synchronization
import Network
@testable import OrbitKit

@Suite struct ScreenFrameTests {
    static func frame(_ type: ScreenFrameType = .frame, pts: UInt64 = 1, size: Int = 10) -> ScreenFrame {
        ScreenFrame(type: type, ptsUs: pts, payload: Data((0..<size).map { UInt8($0 & 0xFF) }))
    }

    @Test func roundTripAndTwoFramesInOneRead() throws {
        let a = Self.frame(.keyframe, pts: 5), b = Self.frame(.frame, pts: 6, size: 0)
        var p = ScreenFrameParser()
        #expect(try p.append(ScreenFraming.encode(a) + ScreenFraming.encode(b)) == [a, b])
    }

    @Test func splitAtEveryByte() throws {
        let a = Self.frame(.config, pts: 0xFFFF_FFFF_FFFF), b = Self.frame(.keyframe, pts: 2, size: 300)
        let bytes = ScreenFraming.encode(a) + ScreenFraming.encode(b)
        var p = ScreenFrameParser(), got: [ScreenFrame] = []
        for byte in bytes { got += try p.append(Data([byte])) }
        #expect(got == [a, b])
    }

    @Test func oversizeFailsFromTheHeaderAlone() {
        var p = ScreenFrameParser()
        let header = Data([0x00, 0x80, 0x00, 0x01]) // 8 MiB + 1
        #expect(throws: ScreenFrameError.oversize((8 << 20) + 1)) { try p.append(header) }
        var ok = ScreenFrameParser() // exactly 8 MiB is allowed (it just waits for the body)
        #expect((try? ok.append(Data([0x00, 0x80, 0x00, 0x00]))) == [])
    }

    @Test func badTypeAndTooShort() {
        var p = ScreenFrameParser()
        #expect(throws: ScreenFrameError.badType(7)) { try p.append(Data([0, 0, 0, 9, 7])) }
        var q = ScreenFrameParser()
        #expect(throws: ScreenFrameError.tooShort(8)) { try q.append(Data([0, 0, 0, 8])) }
    }

    @Test func offerValidation() {
        #expect(ScreenFraming.validate(codec: "h264", w: 1280, h: 800, fps: 60) == nil)
        #expect(ScreenFraming.validate(codec: "h264", w: 4096, h: 4096, fps: 120) == nil)
        #expect(ScreenFraming.validate(codec: "h264", w: 4097, h: 800, fps: 30) != nil)
        #expect(ScreenFraming.validate(codec: "h264", w: 1280, h: 0, fps: 30) != nil)
        #expect(ScreenFraming.validate(codec: "h264", w: 1280, h: 800, fps: 121) != nil)
        #expect(ScreenFraming.validate(codec: "h264", w: 1280, h: 800, fps: 0) != nil)
        #expect(ScreenFraming.validate(codec: "hevc", w: 1280, h: 800, fps: 30) == nil)
    }

    @Test func annexBConversions() {
        let sps = Data([0x67, 1, 2]), pps = Data([0x68, 3]), idr = Data([0x65, 9, 9, 9])
        let stream = Data([0, 0, 0, 1]) + sps + Data([0, 0, 1]) + pps + Data([0, 0, 0, 1]) + idr
        #expect(AnnexB.nalUnits(stream) == [sps, pps, idr])
        let canonical = [sps, pps, idr].reduce(into: Data()) { result, nal in
            result.append(contentsOf: [0, 0, 0, 1])
            result.append(nal)
        }
        #expect(AnnexB.annexB(fromAVCC: AnnexB.avcc([sps, pps, idr])) == canonical)
    }
}

@Suite struct FrameStampTests {
    @Test func roundTripOnSyntheticBuffer() throws {
        let s = SyntheticScreen(width: 1280, height: 800)
        for (n, ms) in [(0, 0), (1, 0xFFFF_FFFF), (123_456, 0xA5A5_5A5A), (UInt32.max, 1)] as [(UInt32, UInt32)] {
            let pb = try #require(s.makeFrame(number: n, sendMs: ms))
            let r = try #require(FrameStamp.read(pb))
            #expect(r.frame == n && r.sendMs == ms)
        }
    }
}

/// Real VideoToolbox, in process: synthetic frames to H.264 and back.
@Suite(.serialized) struct ScreenCodecTests {
    final class Collector: @unchecked Sendable {
        private let lock = NSLock(); private var _stamps: [UInt32] = [], _asks: [String] = []
        func add(_ f: DecodedFrame) { if let s = FrameStamp.read(f.pixelBuffer) { lock.withLock { _stamps.append(s.frame) } } else { lock.withLock { _stamps.append(.max) } } }
        func ask(_ w: String) { lock.withLock { _asks.append(w) } }
        var stamps: [UInt32] { lock.withLock { _stamps } }
        var asks: [String] { lock.withLock { _asks } }
    }

    static func encode(frames count: Int, keyframeSeconds: Double = 2) throws -> [ScreenFrame] {
        let out = Mutex<[ScreenFrame]>([])
        let enc = try ScreenEncoder(width: 1280, height: 800, fps: 30, keyframeSeconds: keyframeSeconds) { f in out.withLock { $0.append(f) } }
        let synth = SyntheticScreen(width: 1280, height: 800)
        for n in 0..<count { enc.encode(synth.makeFrame(number: UInt32(n), sendMs: FrameStamp.nowMs())!, ptsUs: UInt64(n * 33_333)) }
        enc.finish()
        return out.withLock { $0 }
    }

    static func waitFor(_ cond: @Sendable () -> Bool) async -> Bool {
        for _ in 0..<250 { if cond() { return true }; try? await Task.sleep(for: .milliseconds(20)) }
        return cond()
    }

    @Test func stampsSurviveCompression() async throws {
        let frames = try Self.encode(frames: 20)
        #expect(frames.first?.type == .config && frames.dropFirst().first?.type == .keyframe)
        #expect(frames.filter { $0.type == .frame }.count == 19)
        let c = Collector()
        let dec = ScreenDecoder(onFrame: { c.add($0) }, onNeedKeyframe: { c.ask($0) })
        for f in frames { dec.decode(f) }
        #expect(await Self.waitFor { c.stamps.count == 20 })
        #expect(c.stamps == (0..<20).map { UInt32($0) }) // every frame decoded, in order, with its own number intact
        #expect(c.asks.isEmpty)
        dec.invalidate()
    }

    @Test func corruptFrameAsksForKeyframeAndRecovers() async throws {
        let frames = try Self.encode(frames: 12, keyframeSeconds: 0.2) // keyframe every 6 frames
        let c = Collector()
        let dec = ScreenDecoder(onFrame: { c.add($0) }, onNeedKeyframe: { c.ask($0) })
        var seen = 0
        for var f in frames {
            if f.type == .frame { seen += 1; if seen == 2 { f.payload = Data([0, 0, 0, 1, 0x41] + (0..<64).map { _ in UInt8.random(in: 0...255) }) } }
            dec.decode(f)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await Self.waitFor { c.stamps.last == 11 })
        #expect(c.asks.count >= 1)
        #expect(!c.stamps.contains(.max)) // nothing garbled made it out
        #expect(c.stamps == c.stamps.sorted())
        dec.invalidate()
    }

    @Test func deltaBeforeAnyKeyframeIsDroppedAndAsksOnce() {
        let c = Collector()
        let dec = ScreenDecoder(onFrame: { c.add($0) }, onNeedKeyframe: { c.ask($0) })
        for _ in 0..<5 { dec.decode(ScreenFrame(type: .frame, ptsUs: 0, payload: Data([0, 0, 0, 1, 0x41, 1, 2, 3]))) }
        #expect(c.asks.count == 1 && c.stamps.isEmpty)
        dec.decode(ScreenFrame(type: .keyframe, ptsUs: 0, payload: Data([0, 0, 0, 1, 0x65, 1, 2, 3]))) // no SPS/PPS yet
        #expect(c.stamps.isEmpty)
    }
}

@MainActor @Suite struct ScreenReceiverTests {
    final class Outbox: @unchecked Sendable {
        private let lock = NSLock(); private var items: [Message] = []
        func add(_ m: Message) { lock.withLock { items.append(m) } }
        var all: [Message] { lock.withLock { items } }
        var accept: (sid: String, port: Int)? { for case .screenAccept(let s, let p) in all { return (s, p) }; return nil }
        var stops: Int { all.filter { if case .screenStop = $0 { true } else { false } }.count }
        var errors: [String] { all.compactMap { if case .error(let c, _) = $0 { c } else { nil } } }
        var keyReqs: Int { all.filter { if case .keyframeReq = $0 { true } else { false } }.count }
    }

    struct Rig: @unchecked Sendable {
        let receiver: ScreenReceiver, store: PairedStore, mac: Identity, peer: Identity, outbox = Outbox(), owner = NSObject()
        @MainActor func offer(sid: String = "s1", peerID: String = "dev", codec: String = "h264", w: Int = 1280, h: Int = 800, fps: Int = 30) {
            receiver.handle(.screenOffer(sid: sid, codec: codec, w: w, h: h, fps: fps), peerID: peerID, owner: owner) { [outbox] in outbox.add($0) }
        }
    }

    static func rig(receiveScreen: Bool = true) throws -> Rig {
        let dir = FileManager.default.temporaryDirectory.appending(path: "orbit-screen-\(UUID().uuidString)")
        let mac = try FileIdentityStore(directory: dir.appending(path: "mac")).loadOrCreate()
        let peer = try FileIdentityStore(directory: dir.appending(path: "peer")).loadOrCreate()
        let store = PairedStore(url: dir.appending(path: "paired.json"))
        try store.upsert(PairedDevice(id: "dev", name: "Dev", kind: .phone, fingerprint: peer.fingerprintHex, receiveScreen: receiveScreen))
        return Rig(receiver: ScreenReceiver(identity: mac, store: store), store: store, mac: mac, peer: peer)
    }

    @Test func refusesUnpairedOversizeBadCodecAndToggledOff() async throws {
        let r = try Self.rig()
        r.offer(peerID: "stranger")
        r.offer(w: 5000)
        r.offer(fps: 240)
        r.offer(codec: "vp9")
        #expect(await ScreenCodecTests.waitFor { r.outbox.stops == 4 })
        #expect(r.outbox.accept == nil && r.outbox.errors == ["bad_screen_offer", "bad_screen_offer", "bad_screen_offer"])
        try r.store.setReceiveScreen(id: "dev", false)
        r.offer()
        #expect(await ScreenCodecTests.waitFor { r.outbox.stops == 5 })
        #expect(r.receiver.active.isEmpty)
    }

    @Test func acceptsAndIgnoresStopForUnknownSid() async throws {
        let r = try Self.rig()
        r.offer(sid: "live")
        #expect(await ScreenCodecTests.waitFor { r.outbox.accept != nil })
        #expect(try #require(r.outbox.accept).port > 0)
        #expect(r.receiver.active == ["dev"])
        r.receiver.handle(.screenStop(sid: "someone-else"), peerID: "dev", owner: r.owner) { _ in }
        #expect(r.receiver.active == ["dev"])
        r.receiver.handle(.screenStop(sid: "live"), peerID: "dev", owner: r.owner) { _ in }
        #expect(r.receiver.active.isEmpty)
    }

    @Test func replacementOfferSurvivesClosureOfTheOlderControlConnection() async throws {
        let r = try Self.rig()
        let owner = NSObject()
        let latest = Mutex<ScreenSession?>(nil)
        r.receiver.onStart = { stream in latest.withLock { $0 = stream } }
        r.offer(sid: "initial")
        #expect(await ScreenCodecTests.waitFor { latest.withLock { $0?.sid == "initial" } })
        r.receiver.handle(.screenOffer(sid: "rotated", codec: "h264", w: 480, h: 640, fps: 30),
                          peerID: "dev", owner: owner) { _ in }
        r.receiver.connectionClosed(peerID: "dev", owner: r.owner)
        #expect(await ScreenCodecTests.waitFor { latest.withLock { $0?.sid == "rotated" } })
        let rotated = try #require(latest.withLock { $0 })
        #expect(rotated.width == 480 && rotated.height == 640)
        #expect(r.receiver.active == ["dev"])
        rotated.stop()
    }

    /// The whole pipeline: pinned TLS stream, framing, decode, stamps, a corrupted frame, `keyframe_req`, recovery, stop.
    @Test func streamsDecodesAndRecoversFromCorruption() async throws {
        let r = try Self.rig()
        let got = Collector2()
        r.receiver.onStart = { s in s.onFrame = { got.add($0) }; s.onEnd = { got.ended($0) } }
        r.offer(sid: "live")
        #expect(await ScreenCodecTests.waitFor { r.outbox.accept != nil })
        let a = try #require(r.outbox.accept)
        let writer = try ScreenStreamWriter(host: "127.0.0.1", port: UInt16(a.port), identity: r.peer, pinnedHex: r.mac.fingerprintHex)
        try await writer.start()
        let frames = try ScreenCodecTests.encode(frames: 14, keyframeSeconds: 0.2)
        var deltas = 0
        for var f in frames {
            if f.type == .frame { deltas += 1; if deltas == 3 { f.payload = Data([0, 0, 0, 1, 0x41] + (0..<64).map { _ in UInt8.random(in: 0...255) }) } }
            try await writer.send(f)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await ScreenCodecTests.waitFor { got.stamps.last == 13 })
        #expect(r.outbox.keyReqs >= 1)
        #expect(!got.stamps.contains(.max) && got.stamps == got.stamps.sorted())
        writer.close()
        #expect(await ScreenCodecTests.waitFor { got.reason != nil })
        #expect(r.receiver.active.isEmpty)
    }

    final class Collector2: @unchecked Sendable {
        private let lock = NSLock(); private var _stamps: [UInt32] = [], _reason: String?
        func add(_ f: DecodedFrame) { lock.withLock { _stamps.append(FrameStamp.read(f.pixelBuffer)?.frame ?? .max) } }
        func ended(_ r: String) { lock.withLock { _reason = r } }
        var stamps: [UInt32] { lock.withLock { _stamps } }
        var reason: String? { lock.withLock { _reason } }
    }
}

@MainActor @Suite(.serialized) struct OutgoingScreenTests {
    final class Source: ScreenSource {
        var consume: (@Sendable (CVPixelBuffer, UInt64) -> Void)?
        var stopped = false
        func start(frame: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void,
                   ended: @escaping @Sendable (String) -> Void) async throws { consume = frame }
        func stop() { consume = nil; stopped = true }
    }

    @Test(arguments: ScreenCodec.allCases)
    func sendsScreenOverPinnedTLSAndStopsWhenTheReceiverCloses(codec: ScreenCodec) async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let mac = try FileIdentityStore(directory: dir.appending(path: "mac")).loadOrCreate()
        let tablet = try FileIdentityStore(directory: dir.appending(path: "tablet")).loadOrCreate()
        let macStore = PairedStore(url: dir.appending(path: "mac/paired.json"))
        let tabletStore = PairedStore(url: dir.appending(path: "tablet/paired.json"))
        try macStore.upsert(PairedDevice(id: "tablet", name: "Tablet", kind: .tablet, fingerprint: tablet.fingerprintHex))
        try tabletStore.upsert(PairedDevice(id: "mac", name: "Mac", kind: .mac, fingerprint: mac.fingerprintHex))
        let hub = DeviceHub(identity: mac, deviceID: "mac", deviceName: "Orbit test", store: macStore)
        await hub.start()
        let port = try #require(hub.port)
        let connection = PeerConnection(
            connection: NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!,
                                     using: TLS.parameters(identity: tablet) { $0 == mac.fingerprint }),
            hello: .hello(id: "tablet", name: "Tablet", kind: .tablet, v: OrbitKit.protocolVersion, caps: ["screen_rx"])
        )
        let receiver = ScreenReceiver(identity: tablet, store: tabletStore)
        let frames = ScreenCodecTests.Collector()
        let session = Mutex<ScreenSession?>(nil)
        receiver.onStart = { stream in
            session.withLock { $0 = stream }
            stream.onFrame = { frames.add($0) }
        }
        connection.start()
        let routing = Task {
            for await event in connection.events {
                if case .message(let message) = event { receiver.handle(message, peerID: "mac", owner: connection, send: connection.send) }
            }
        }
        defer { connection.cancel(); routing.cancel(); hub.screenSender.stop() }
        for _ in 0..<100 where !hub.supportsScreenRx("tablet") { try await Task.sleep(for: .milliseconds(20)) }
        try #require(hub.supportsScreenRx("tablet"))
        let size = 640, source = Source()
        hub.shareScreen(id: "tablet", source: source, width: size, height: 480, fps: 30, codec: codec)
        for _ in 0..<100 where source.consume == nil { try await Task.sleep(for: .milliseconds(20)) }
        let consume = try #require(source.consume, Comment(rawValue: hub.screenSender.lastError ?? "no capture"))
        let synth = SyntheticScreen(width: size, height: 480)
        for n in 0..<12 {
            consume(try #require(synth.makeFrame(number: UInt32(n), sendMs: FrameStamp.nowMs())), UInt64(n * 33_333))
            try await Task.sleep(for: .milliseconds(33))
        }
        #expect(await ScreenCodecTests.waitFor { frames.stamps.last == 11 })
        let stream = try #require(session.withLock { $0 })
        #expect(stream.codec == codec)
        stream.stop()
        for _ in 0..<100 where !source.stopped { try await Task.sleep(for: .milliseconds(20)) }
        #expect(source.stopped)
        #expect(hub.screenSender.sharing == nil)
    }
}
