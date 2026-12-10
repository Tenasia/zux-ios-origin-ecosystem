import Testing
import Foundation
@testable import OrbitKit

@Suite struct MessageTests {
    static let all: [Message] = [
        .hello(id: "id-1", name: "Mac", kind: .mac, v: 1, caps: ["audio_rx", "file"]),
        .hello(id: "id-2", name: "MacBook Air", kind: .mac, v: 1, caps: ["audio_rx"], model: "Mac16,13"),
        .pairProof(mac: "abcd"), .ping(ts: 1), .pong(ts: 2),
        .audioOffer(sid: "s", rate: 48000, ch: 2, fmt: "s16le", frameMs: 10),
        .audioAccept(sid: "s", udpPort: 5000, key: "a2V5", salt: "c2FsdA=="), .audioStop(sid: "s"),
        .fileOffer(fid: "f", name: "a.txt", size: 3, sha256: "00"), .fileAccept(fid: "f", port: 9),
        .fileReject(fid: "f", reason: "no"), .fileDone(fid: "f", ok: true),
        .dropOffer(did: "d", items: [OfferedFile(fid: "f", name: "a.txt", size: 3, sha256: "00")], text: "t", url: "https://example.com"),
        .dropOffer(did: "d", items: [], text: nil, url: nil), .dropAccept(did: "d", port: 9), .dropDecline(did: "d"),
        .dropDone(did: "d", results: [DropResult(fid: "f", ok: true), DropResult(fid: "g", ok: false)]),
        .screenOffer(sid: "s", codec: "h264", w: 1280, h: 720, fps: 30), .screenAccept(sid: "s", port: 7),
        .screenStop(sid: "s"), .unpair, .error(code: "e", msg: "m"),
    ]

    @Test(arguments: all) func roundTrips(_ m: Message) throws {
        #expect(try Message.decode(json: m.jsonData()) == m)
        var d = FrameDecoder()
        let frames = try d.append(m.framed())
        #expect(try Message.decode(json: frames[0]) == m)
    }

    @Test func unknownTypeIsIgnoredNotFatal() throws {
        let m = try Message.decode(json: Data(#"{"t":"from_the_future","x":1}"#.utf8))
        #expect(m == .unknown)
        #expect(try Message.decode(json: Data(#"{"nothing":1}"#.utf8)) == .unknown)
    }

    @Test func helloWithoutCapsDefaultsEmpty() throws {
        let m = try Message.decode(json: Data(#"{"t":"hello","id":"i","name":"n","kind":"tablet","v":1}"#.utf8))
        #expect(m == .hello(id: "i", name: "n", kind: .tablet, v: 1, caps: []))
    }
}
