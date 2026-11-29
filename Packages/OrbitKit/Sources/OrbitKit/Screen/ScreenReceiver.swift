import Foundation
import Network
import Observation
import os

public struct ScreenStats: Sendable, Equatable {
    public var received = 0, decoded = 0, dropped = 0, keyframeRequests = 0, errors = 0
    /// Network queue to decoded buffer for the latest frame, ms.
    public var lastDecodeMs = 0.0
}

/// One incoming screen stream. Set `onFrame` and `onEnd` from `ScreenReceiver.onStart`, before any frame arrives.
/// `onFrame` runs on a decoder thread; `onEnd` runs on the main actor, once.
public final class ScreenSession: @unchecked Sendable { // mutable state behind `lock`
    public let sid: String, peerID: String, peerName: String
    public let width: Int, height: Int, fps: Int
    /// Frames waiting for the decoder; more than this and the oldest delta frames are dropped.
    static let queueLimit = 8

    struct State {
        var onFrame: (@Sendable (DecodedFrame) -> Void)?
        var onEnd: (@MainActor @Sendable (String) -> Void)?
        var queue: [(frame: ScreenFrame, at: ContinuousClock.Instant)] = []
        var stats = ScreenStats()
        var connection: NWConnection?
        var ended = false
        var queueDropped = 0
    }
    let lock = OSAllocatedUnfairLock(initialState: State())
    let advertiser: Advertiser
    let send: @Sendable (Message) -> Void
    weak var owner: ScreenReceiver?

    init(sid: String, peerID: String, peerName: String, w: Int, h: Int, fps: Int, advertiser: Advertiser, send: @escaping @Sendable (Message) -> Void) {
        self.sid = sid; self.peerID = peerID; self.peerName = peerName; width = w; height = h; self.fps = fps; self.advertiser = advertiser; self.send = send
    }

    public var onFrame: (@Sendable (DecodedFrame) -> Void)? {
        get { lock.withLock { $0.onFrame } }
        set { lock.withLock { $0.onFrame = newValue } }
    }
    public var onEnd: (@MainActor @Sendable (String) -> Void)? {
        get { lock.withLock { $0.onEnd } }
        set { lock.withLock { $0.onEnd = newValue } }
    }
    public var stats: ScreenStats { lock.withLock { $0.stats } }

    /// Ends the stream from the Mac side and tells the device (`screen_stop`).
    @MainActor public func stop() { owner?.end(peerID: peerID, sid: sid, reason: "closed on this Mac", notify: true) }

    func cancelIO() {
        advertiser.stop()
        lock.withLock { $0.connection?.cancel() }
    }

    /// Queues a frame; true when the queue overflowed with no keyframe left in it (the decoder must wait for a new one).
    func push(_ f: ScreenFrame) -> Bool {
        lock.withLock { s in
            s.stats.received += 1
            s.queue.append((f, .now))
            guard s.queue.count > Self.queueLimit else { return false }
            let drop = s.queue.count
            if let k = s.queue.lastIndex(where: { $0.frame.type == .keyframe }) {
                s.queue = s.queue.enumerated().filter { $0.offset >= k || $0.element.frame.type == .config }.map(\.element)
            } else {
                s.queue = s.queue.filter { $0.frame.type == .config }
            }
            s.queueDropped += drop - s.queue.count
            s.stats.dropped = s.queueDropped
            return !s.queue.contains { $0.frame.type == .keyframe }
        }
    }

    func pop() -> (frame: ScreenFrame, at: ContinuousClock.Instant)? {
        lock.withLock { $0.queue.isEmpty ? nil : $0.queue.removeFirst() }
    }
}

/// Receiving side of device-to-Mac screen mirroring (PROTOCOL.md §3 and §6): turns a `screen_offer` from a paired device into a
/// one-shot pinned TLS listener, decodes the H.264 frames it receives and hands decoded buffers to `onStart`'s owner.
@MainActor @Observable
public final class ScreenReceiver {
    /// Device ids with a live stream.
    public private(set) var active: Set<String> = []
    /// Called on the main actor for each accepted stream, before it starts to run.
    @ObservationIgnored public var onStart: (@MainActor (ScreenSession) -> Void)?
    @ObservationIgnored private let identity: Identity
    @ObservationIgnored private let store: PairedStore
    @ObservationIgnored private var sessions: [String: ScreenSession] = [:]
    /// Offers whose listener is still starting, by device, with the control connection that made them.
    @ObservationIgnored private var pending: [String: ObjectIdentifier] = [:]
    @ObservationIgnored private let log = Logger(subsystem: "com.tenasia.orbit", category: "screen")

    public init(identity: Identity, store: PairedStore) { self.identity = identity; self.store = store }

    /// Handles `screen_offer` and `screen_stop` from an authenticated paired device. `owner` identifies the control connection.
    public func handle(_ message: Message, peerID: String, owner: AnyObject, send: @escaping @Sendable (Message) -> Void) {
        switch message {
        case let .screenOffer(sid, codec, w, h, fps):
            Task { await offer(sid: sid, codec: codec, w: w, h: h, fps: fps, peerID: peerID, owner: ObjectIdentifier(owner), send: send) }
        case let .screenStop(sid): end(peerID: peerID, sid: sid, reason: "stopped by device", notify: false)
        default: break
        }
    }

    private func offer(sid: String, codec: String, w: Int, h: Int, fps: Int, peerID: String, owner: ObjectIdentifier,
                       send: @escaping @Sendable (Message) -> Void) async {
        guard let peer = store.device(id: peerID), let pinned = Data(hex: peer.fingerprint) else { return send(.screenStop(sid: sid)) }
        if let why = ScreenFraming.validate(codec: codec, w: w, h: h, fps: fps) {
            log.notice("refused screen offer from \(peer.name, privacy: .public): \(why, privacy: .public)")
            send(.error(code: "bad_screen_offer", msg: why))
            return send(.screenStop(sid: sid))
        }
        guard peer.receiveScreen else {
            log.notice("screen from \(peer.name, privacy: .public) refused: accept screen is off")
            return send(.screenStop(sid: sid))
        }
        if let old = sessions[peerID] { end(peerID: peerID, sid: old.sid, reason: "replaced by a new offer", notify: true) }
        pending[peerID] = owner
        let advertiser: Advertiser, port: UInt16
        do {
            advertiser = try Advertiser(parameters: TLS.parameters(identity: identity) { $0 == pinned }, info: nil)
            port = try await advertiser.start()
        } catch {
            pending[peerID] = nil
            log.error("screen listener failed: \(error, privacy: .public)")
            return send(.screenStop(sid: sid))
        }
        guard pending[peerID] == owner else { return advertiser.stop() } // the control connection went away meanwhile
        pending[peerID] = nil
        let session = ScreenSession(sid: sid, peerID: peerID, peerName: peer.name, w: w, h: h, fps: fps, advertiser: advertiser, send: send)
        session.owner = self
        sessions[peerID] = session
        active.insert(peerID)
        log.notice("screen stream \(sid.prefix(8), privacy: .public) from \(peer.name, privacy: .public): h264 \(w)x\(h) @\(fps), port \(port, privacy: .public)")
        onStart?(session)
        send(.screenAccept(sid: sid, port: Int(port)))
        Task {
            let reason = await Self.run(session, pinned: pinned, send: send)
            end(peerID: peerID, sid: sid, reason: reason, notify: true)
        }
    }

    /// Control connection `owner` closed: its stream and any offer in flight end with it.
    public func connectionClosed(peerID: String, owner: AnyObject) {
        if pending[peerID] == ObjectIdentifier(owner) { pending[peerID] = nil }
        if let s = sessions[peerID] { end(peerID: peerID, sid: s.sid, reason: "control connection closed", notify: false) }
    }

    public func teardown(peerID: String, reason: String) {
        pending[peerID] = nil
        if let s = sessions[peerID] { end(peerID: peerID, sid: s.sid, reason: reason, notify: true) }
    }

    func end(peerID: String, sid: String, reason: String, notify: Bool) {
        guard let s = sessions[peerID], s.sid == sid else { return }
        sessions[peerID] = nil
        active.remove(peerID)
        let (onEnd, stats) = s.lock.withLock { st -> ((@MainActor @Sendable (String) -> Void)?, ScreenStats) in
            st.ended = true; return (st.onEnd, st.stats)
        }
        s.cancelIO()
        if notify { s.send(.screenStop(sid: sid)) }
        log.notice("screen stream \(sid.prefix(8), privacy: .public) ended (\(reason, privacy: .public)): received \(stats.received) decoded \(stats.decoded) dropped \(stats.dropped) errors \(stats.errors) keyframe_req \(stats.keyframeRequests)")
        onEnd?(reason)
    }

    /// Accepts the one pinned connection, then reads, queues and decodes frames until the stream ends. Returns why it ended.
    @concurrent private static func run(_ s: ScreenSession, pinned: Data, send: @escaping @Sendable (Message) -> Void) async -> String {
        let accepted = await withTimeout(15) { [advertiser = s.advertiser] () -> NWConnection? in
            for await c in advertiser.connections { return c }
            return nil
        } ?? nil
        s.advertiser.stop() // one-shot: no second connection, ever
        guard let nw = accepted else { return "device never connected" }
        s.lock.withLock { $0.connection = nw }
        if s.lock.withLock({ $0.ended }) { nw.cancel(); return "closed" }
        let stream = ByteStream(nw)
        do { try await stream.start() } catch { return "stream did not start: \(error)" }

        let sid = s.sid
        let decoder = ScreenDecoder(onFrame: { f in
            let sink = s.lock.withLock { st -> (@Sendable (DecodedFrame) -> Void)? in st.stats.decoded += 1; st.stats.lastDecodeMs = f.decodeMs; return st.onFrame }
            sink?(f)
        }, onNeedKeyframe: { why in
            s.lock.withLock { $0.stats.keyframeRequests += 1 }
            send(.keyframeReq(sid: sid))
        })
        let (wake, wakeCont) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let consumer = Task.detached {
            for await _ in wake {
                while let item = s.pop() { decoder.decode(item.frame, queuedAt: item.at) }
                let c = decoder.counters
                s.lock.withLock { $0.stats.errors = c.errors; $0.stats.dropped = $0.queueDropped + c.dropped }
            }
        }
        defer { wakeCont.finish(); consumer.cancel(); decoder.invalidate(); nw.cancel() }

        var parser = ScreenFrameParser()
        do {
            while true {
                for f in try parser.append(try await stream.readSome()) {
                    if s.push(f) { decoder.needKeyframe("input queue overflow") }
                    wakeCont.yield()
                }
            }
        } catch let e as ScreenFrameError { return "protocol violation: \(e)" }
        catch { return s.lock.withLock { $0.ended } ? "closed" : "stream ended" }
    }
}
