import Foundation

public enum DeviceKind: String, Codable, Sendable, CaseIterable {
    case mac, phone, tablet
}

/// One file in an offer. `kind` is reserved (always "file"); text and URLs ride top-level in `drop_offer`.
public struct OfferedFile: Codable, Equatable, Sendable {
    public var fid: String, name: String, size: Int, sha256: String, kind: String
    public init(fid: String, name: String, size: Int, sha256: String, kind: String = "file") {
        self.fid = fid; self.name = name; self.size = size; self.sha256 = sha256; self.kind = kind
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(fid: try c.decode(String.self, forKey: .fid), name: try c.decode(String.self, forKey: .name),
                  size: try c.decode(Int.self, forKey: .size), sha256: try c.decode(String.self, forKey: .sha256),
                  kind: try c.decodeIfPresent(String.self, forKey: .kind) ?? "file")
    }
}

public struct DropResult: Codable, Equatable, Sendable {
    public var fid: String, ok: Bool
    public init(fid: String, ok: Bool) { self.fid = fid; self.ok = ok }
}

/// Control-channel message (PROTOCOL.md §3.3). Unknown `t` values decode to `.unknown` and are ignored.
public enum Message: Codable, Equatable, Sendable {
    case hello(id: String, name: String, kind: DeviceKind, v: Int, caps: [String], model: String? = nil)
    case pairProof(mac: String)
    case ping(ts: Int64)
    case pong(ts: Int64)
    case audioOffer(sid: String, rate: Int, ch: Int, fmt: String, frameMs: Int)
    case audioAccept(sid: String, udpPort: Int, key: String, salt: String)
    case audioStop(sid: String)
    case fileOffer(fid: String, name: String, size: Int, sha256: String)
    case fileAccept(fid: String, port: Int)
    case fileReject(fid: String, reason: String)
    case fileDone(fid: String, ok: Bool)
    case dropOffer(did: String, items: [OfferedFile], text: String?, url: String?)
    case dropAccept(did: String, port: Int)
    case dropDecline(did: String)
    case dropDone(did: String, results: [DropResult])
    case screenOffer(sid: String, codec: String, w: Int, h: Int, fps: Int)
    case screenAccept(sid: String, port: Int)
    case screenStop(sid: String)
    case keyframeReq(sid: String)
    case screenClock(sid: String, sentUs: Int64, phoneUs: Int64?)
    case screenControl(sid: String, enabled: Bool)
    case deskShare(sid: String, enabled: Bool)
    case screenInput(sid: String, input: ScreenInput)
    case unpair
    case error(code: String, msg: String)
    case unknown

    private enum K: String, CodingKey {
        case t, id, name, kind, v, caps, mac, ts, sid, rate, ch, fmt, frame_ms, udp_port, key, salt
        case fid, size, sha256, port, reason, ok, codec, w, h, fps, code, msg
        case did, items, text, url, results, enabled, input, sent_us, phone_us, model
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        switch try c.decodeIfPresent(String.self, forKey: .t) ?? "" {
        case "hello": self = .hello(id: try c.decode(String.self, forKey: .id), name: try c.decode(String.self, forKey: .name),
                                    kind: try c.decode(DeviceKind.self, forKey: .kind), v: try c.decode(Int.self, forKey: .v),
                                    caps: try c.decodeIfPresent([String].self, forKey: .caps) ?? [],
                                    model: try c.decodeIfPresent(String.self, forKey: .model))
        case "pair_proof": self = .pairProof(mac: try c.decode(String.self, forKey: .mac))
        case "ping": self = .ping(ts: try c.decode(Int64.self, forKey: .ts))
        case "pong": self = .pong(ts: try c.decode(Int64.self, forKey: .ts))
        case "audio_offer": self = .audioOffer(sid: try c.decode(String.self, forKey: .sid), rate: try c.decode(Int.self, forKey: .rate),
                                               ch: try c.decode(Int.self, forKey: .ch), fmt: try c.decode(String.self, forKey: .fmt),
                                               frameMs: try c.decode(Int.self, forKey: .frame_ms))
        case "audio_accept": self = .audioAccept(sid: try c.decode(String.self, forKey: .sid), udpPort: try c.decode(Int.self, forKey: .udp_port),
                                                 key: try c.decode(String.self, forKey: .key), salt: try c.decode(String.self, forKey: .salt))
        case "audio_stop": self = .audioStop(sid: try c.decode(String.self, forKey: .sid))
        case "file_offer": self = .fileOffer(fid: try c.decode(String.self, forKey: .fid), name: try c.decode(String.self, forKey: .name),
                                             size: try c.decode(Int.self, forKey: .size), sha256: try c.decode(String.self, forKey: .sha256))
        case "file_accept": self = .fileAccept(fid: try c.decode(String.self, forKey: .fid), port: try c.decode(Int.self, forKey: .port))
        case "file_reject": self = .fileReject(fid: try c.decode(String.self, forKey: .fid), reason: try c.decode(String.self, forKey: .reason))
        case "file_done": self = .fileDone(fid: try c.decode(String.self, forKey: .fid), ok: try c.decode(Bool.self, forKey: .ok))
        case "drop_offer": self = .dropOffer(did: try c.decode(String.self, forKey: .did), items: try c.decodeIfPresent([OfferedFile].self, forKey: .items) ?? [],
                                             text: try c.decodeIfPresent(String.self, forKey: .text), url: try c.decodeIfPresent(String.self, forKey: .url))
        case "drop_accept": self = .dropAccept(did: try c.decode(String.self, forKey: .did), port: try c.decode(Int.self, forKey: .port))
        case "drop_decline": self = .dropDecline(did: try c.decode(String.self, forKey: .did))
        case "drop_done": self = .dropDone(did: try c.decode(String.self, forKey: .did), results: try c.decode([DropResult].self, forKey: .results))
        case "screen_offer": self = .screenOffer(sid: try c.decode(String.self, forKey: .sid), codec: try c.decode(String.self, forKey: .codec),
                                                 w: try c.decode(Int.self, forKey: .w), h: try c.decode(Int.self, forKey: .h),
                                                 fps: try c.decode(Int.self, forKey: .fps))
        case "screen_accept": self = .screenAccept(sid: try c.decode(String.self, forKey: .sid), port: try c.decode(Int.self, forKey: .port))
        case "screen_stop": self = .screenStop(sid: try c.decode(String.self, forKey: .sid))
        case "keyframe_req": self = .keyframeReq(sid: try c.decode(String.self, forKey: .sid))
        case "screen_clock": self = .screenClock(sid: try c.decode(String.self, forKey: .sid), sentUs: try c.decode(Int64.self, forKey: .sent_us), phoneUs: try c.decodeIfPresent(Int64.self, forKey: .phone_us))
        case "screen_control": self = .screenControl(sid: try c.decode(String.self, forKey: .sid), enabled: try c.decode(Bool.self, forKey: .enabled))
        case "desk_share": self = .deskShare(sid: try c.decode(String.self, forKey: .sid), enabled: try c.decode(Bool.self, forKey: .enabled))
        case "screen_input": self = .screenInput(sid: try c.decode(String.self, forKey: .sid), input: try c.decode(ScreenInput.self, forKey: .input))
        case "unpair": self = .unpair
        case "error": self = .error(code: try c.decode(String.self, forKey: .code), msg: try c.decode(String.self, forKey: .msg))
        default: self = .unknown
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: K.self)
        switch self {
        case let .hello(id, name, kind, v, caps, model):
            try c.encode("hello", forKey: .t); try c.encode(id, forKey: .id); try c.encode(name, forKey: .name)
            try c.encode(kind, forKey: .kind); try c.encode(v, forKey: .v); try c.encode(caps, forKey: .caps)
            try c.encodeIfPresent(model, forKey: .model)
        case let .pairProof(mac): try c.encode("pair_proof", forKey: .t); try c.encode(mac, forKey: .mac)
        case let .ping(ts): try c.encode("ping", forKey: .t); try c.encode(ts, forKey: .ts)
        case let .pong(ts): try c.encode("pong", forKey: .t); try c.encode(ts, forKey: .ts)
        case let .audioOffer(sid, rate, ch, fmt, frameMs):
            try c.encode("audio_offer", forKey: .t); try c.encode(sid, forKey: .sid); try c.encode(rate, forKey: .rate)
            try c.encode(ch, forKey: .ch); try c.encode(fmt, forKey: .fmt); try c.encode(frameMs, forKey: .frame_ms)
        case let .audioAccept(sid, udpPort, key, salt):
            try c.encode("audio_accept", forKey: .t); try c.encode(sid, forKey: .sid); try c.encode(udpPort, forKey: .udp_port)
            try c.encode(key, forKey: .key); try c.encode(salt, forKey: .salt)
        case let .audioStop(sid): try c.encode("audio_stop", forKey: .t); try c.encode(sid, forKey: .sid)
        case let .fileOffer(fid, name, size, sha256):
            try c.encode("file_offer", forKey: .t); try c.encode(fid, forKey: .fid); try c.encode(name, forKey: .name)
            try c.encode(size, forKey: .size); try c.encode(sha256, forKey: .sha256)
        case let .fileAccept(fid, port): try c.encode("file_accept", forKey: .t); try c.encode(fid, forKey: .fid); try c.encode(port, forKey: .port)
        case let .fileReject(fid, reason): try c.encode("file_reject", forKey: .t); try c.encode(fid, forKey: .fid); try c.encode(reason, forKey: .reason)
        case let .fileDone(fid, ok): try c.encode("file_done", forKey: .t); try c.encode(fid, forKey: .fid); try c.encode(ok, forKey: .ok)
        case let .dropOffer(did, items, text, url):
            try c.encode("drop_offer", forKey: .t); try c.encode(did, forKey: .did); try c.encode(items, forKey: .items)
            try c.encodeIfPresent(text, forKey: .text); try c.encodeIfPresent(url, forKey: .url)
        case let .dropAccept(did, port): try c.encode("drop_accept", forKey: .t); try c.encode(did, forKey: .did); try c.encode(port, forKey: .port)
        case let .dropDecline(did): try c.encode("drop_decline", forKey: .t); try c.encode(did, forKey: .did)
        case let .dropDone(did, results): try c.encode("drop_done", forKey: .t); try c.encode(did, forKey: .did); try c.encode(results, forKey: .results)
        case let .screenOffer(sid, codec, w, h, fps):
            try c.encode("screen_offer", forKey: .t); try c.encode(sid, forKey: .sid); try c.encode(codec, forKey: .codec)
            try c.encode(w, forKey: .w); try c.encode(h, forKey: .h); try c.encode(fps, forKey: .fps)
        case let .screenAccept(sid, port): try c.encode("screen_accept", forKey: .t); try c.encode(sid, forKey: .sid); try c.encode(port, forKey: .port)
        case let .screenStop(sid): try c.encode("screen_stop", forKey: .t); try c.encode(sid, forKey: .sid)
        case let .keyframeReq(sid): try c.encode("keyframe_req", forKey: .t); try c.encode(sid, forKey: .sid)
        case let .screenClock(sid, sentUs, phoneUs):
            try c.encode("screen_clock", forKey: .t); try c.encode(sid, forKey: .sid)
            try c.encode(sentUs, forKey: .sent_us); try c.encodeIfPresent(phoneUs, forKey: .phone_us)
        case let .screenControl(sid, enabled):
            try c.encode("screen_control", forKey: .t); try c.encode(sid, forKey: .sid); try c.encode(enabled, forKey: .enabled)
        case let .deskShare(sid, enabled):
            try c.encode("desk_share", forKey: .t); try c.encode(sid, forKey: .sid); try c.encode(enabled, forKey: .enabled)
        case let .screenInput(sid, input):
            try c.encode("screen_input", forKey: .t); try c.encode(sid, forKey: .sid); try c.encode(input, forKey: .input)
        case .unpair: try c.encode("unpair", forKey: .t)
        case let .error(code, msg): try c.encode("error", forKey: .t); try c.encode(code, forKey: .code); try c.encode(msg, forKey: .msg)
        case .unknown: try c.encode("unknown", forKey: .t)
        }
    }

    /// File-transfer messages (offers go to the receiving side, answers to the sending side).
    public var isFileMessage: Bool {
        switch self {
        case .fileOffer, .fileAccept, .fileReject, .fileDone, .dropOffer, .dropAccept, .dropDecline, .dropDone: true
        default: false
        }
    }

    public var isScreenMessage: Bool {
        switch self {
        case .screenOffer, .screenAccept, .screenStop, .keyframeReq, .screenControl, .screenInput, .screenClock: true
        default: false
        }
    }

    public var isAudioMessage: Bool {
        switch self {
        case .audioOffer, .audioAccept, .audioStop: true
        default: false
        }
    }

    /// JSON with sorted keys, so the bytes are deterministic (golden vectors).
    public func jsonData() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(self)
    }

    public static func decode(json: Data) throws -> Message {
        try JSONDecoder().decode(Message.self, from: json)
    }

    /// Length-prefixed frame ready to write to the control channel.
    public func framed() throws -> Data { try Frame.encode(jsonData()) }
}
