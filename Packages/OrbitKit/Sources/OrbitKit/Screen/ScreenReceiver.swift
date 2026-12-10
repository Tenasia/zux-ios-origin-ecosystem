import Foundation
import CoreVideo
import Network
import Observation
import os

public struct ScreenStats: Sendable, Equatable {
    public var received = 0, decoded = 0, dropped = 0, keyframeRequests = 0, errors = 0
    /// Network queue to decoded buffer for the latest frame, ms.
    public var lastDecodeMs = 0.0
    /// An estimate from Android's capture clock through decode, excluding display scanout.
    public var captureToDecodeMs: Double?
    public var clockRTTMs: Double?
    public var decodedWidth = 0, decodedHeight = 0
}

/// One incoming screen stream. Set `onFrame` and `onEnd` from `ScreenReceiver.onStart`, before any frame arrives.
/// `onFrame` runs on a decoder thread; `onEnd` runs on the main actor, once.
public final class ScreenSession: @unchecked Sendable { // mutable state behind `lock`
    public let sid: String, peerID: String, peerName: String
    public let width: Int, height: Int, fps: Int
    public let codec: ScreenCodec
    let connectionOwner: ObjectIdentifier
    /// Frames waiting for the decoder; more than this and the oldest delta frames are dropped.
    static let queueLimit = 5

    struct State {
        var onFrame: (@Sendable (DecodedFrame) -> Void)?
        var onEnd: (@MainActor @Sendable (String) -> Void)?
        var queue: [(frame: ScreenFrame, at: ContinuousClock.Instant)] = []
        var stats = ScreenStats()
        var connection: NWConnection?
        var ended = false
        var canControl = false
        var queueDropped = 0
        var clock = ScreenClockEstimate()
        var awaitingClockUs: Int64?
    }
    let lock = OSAllocatedUnfairLock(initialState: State())
    let advertiser: Advertiser
    let send: @Sendable (Message) -> Void
    weak var owner: ScreenReceiver?

    init(sid: String, peerID: String, peerName: String, w: Int, h: Int, fps: Int, codec: ScreenCodec, connectionOwner: ObjectIdentifier, advertiser: Advertiser, send: @escaping @Sendable (Message) -> Void) {
        self.codec = codec; self.connectionOwner = connectionOwner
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

    func measureClock() {
        let sent = ScreenClockEstimate.nowUs()
        let active = lock.withLock { state in
            guard !state.ended else { return false }
            state.awaitingClockUs = sent
            return true
        }
        if active { send(.screenClock(sid: sid, sentUs: sent, phoneUs: nil)) }
    }

    public var canControl: Bool { lock.withLock { $0.canControl && !$0.ended } }

    public func sendInput(_ input: ScreenInput) {
        if canControl { send(.screenInput(sid: sid, input: input)) }
    }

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
            let count = s.queue.count
            if let key = s.queue.lastIndex(where: { $0.frame.type == .keyframe }),
               count - key < Self.queueLimit {
                let config = s.queue[..<key].last(where: { $0.frame.type == .config })
                s.queue = (config.map { [$0] } ?? []) + Array(s.queue[key...])
            } else {
                s.queue.removeAll()
            }
            s.queueDropped += count - s.queue.count
            s.stats.dropped = s.queueDropped
            return s.queue.isEmpty
        }
    }

    func pop() -> (frame: ScreenFrame, at: ContinuousClock.Instant)? {
        lock.withLock { $0.queue.isEmpty ? nil : $0.queue.removeFirst() }
    }
}

/// Receiving side of device-to-Mac screen mirroring (PROTOCOL.md §3 and §6): turns a `screen_offer` from a paired device into a
/// one-shot pinned TLS listener, decodes the video frames it receives and hands decoded buffers to `onStart`'s owner.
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
    private struct Offer: Equatable { let id = UUID(); let sid: String; let owner: ObjectIdentifier }
    @ObservationIgnored private var pending: [String: Offer] = [:]
    @ObservationIgnored private let log = Logger(subsystem: "com.tenasia.orbit", category: "screen")

    public init(identity: Identity, store: PairedStore) { self.identity = identity; self.store = store }

    /// Handles `screen_offer` and `screen_stop` from an authenticated paired device. `owner` identifies the control connection.
    public func handle(_ message: Message, peerID: String, owner: AnyObject, send: @escaping @Sendable (Message) -> Void) {
        let ownerID = ObjectIdentifier(owner)
        switch message {
        case let .screenOffer(sid, codec, w, h, fps):
            guard let peer = store.device(id: peerID), let pinned = Data(hex: peer.fingerprint) else {
                return send(.screenStop(sid: sid))
            }
            if let why = ScreenFraming.validate(codec: codec, w: w, h: h, fps: fps) {
                send(.error(code: "bad_screen_offer", msg: why))
                return send(.screenStop(sid: sid))
            }
            guard peer.receiveScreen, let codec = ScreenCodec(rawValue: codec) else { return send(.screenStop(sid: sid)) }
            if let old = sessions[peerID] { end(peerID: peerID, sid: old.sid, reason: "replaced by a new offer", notify: true) }
            let offer = Offer(sid: sid, owner: ownerID)
            pending[peerID] = offer
            Task { await accept(offer, peer: peer, pinned: pinned, codec: codec, w: w, h: h, fps: fps, send: send) }
        case let .screenClock(sid, sent, phone?):
            guard let session = sessions[peerID], session.sid == sid, session.connectionOwner == ownerID else { return }
            session.lock.withLock { state in
                guard state.awaitingClockUs == sent else { return }
                state.awaitingClockUs = nil
                let received = ScreenClockEstimate.nowUs()
                state.clock.observe(sent: sent, phone: phone, received: received)
                #if DEBUG
                if CommandLine.arguments.contains("--mirror-benchmark") {
                    Logger(subsystem: "com.tenasia.orbit", category: "mirror-benchmark")
                        .notice("clock \(sent, privacy: .public) \(phone, privacy: .public) \(received, privacy: .public)")
                }
                #endif
            }
        case let .screenControl(sid, enabled):
            if let session = sessions[peerID], session.sid == sid, session.connectionOwner == ownerID {
                session.lock.withLock { $0.canControl = enabled }
            }
        case let .screenStop(sid):
            if let offer = pending[peerID], offer.sid == sid, offer.owner == ownerID { pending[peerID] = nil }
            if sessions[peerID]?.connectionOwner == ownerID { end(peerID: peerID, sid: sid, reason: "stopped by device", notify: false) }
        default: break
        }
    }

    private func accept(_ offer: Offer, peer: PairedDevice, pinned: Data, codec: ScreenCodec, w: Int, h: Int, fps: Int,
                        send: @escaping @Sendable (Message) -> Void) async {
        let peerID = peer.id, sid = offer.sid
        guard pending[peerID] == offer else { return }
        let advertiser: Advertiser, port: UInt16
        do {
            advertiser = try Advertiser(parameters: TLS.parameters(identity: identity) { $0 == pinned }, info: nil)
            port = try await advertiser.start()
        } catch {
            guard pending[peerID] == offer else { return }
            pending[peerID] = nil
            log.error("screen listener failed: \(error, privacy: .public)")
            return send(.screenStop(sid: sid))
        }
        guard pending[peerID] == offer else { return advertiser.stop() } // the control connection went away meanwhile
        pending[peerID] = nil
        let session = ScreenSession(sid: sid, peerID: peerID, peerName: peer.name, w: w, h: h, fps: fps, codec: codec, connectionOwner: offer.owner, advertiser: advertiser, send: send)
        session.owner = self
        sessions[peerID] = session
        active.insert(peerID)
        log.notice("screen stream \(sid.prefix(8), privacy: .public) from \(peer.name, privacy: .public): \(codec.rawValue) \(w)x\(h) @\(fps), port \(port, privacy: .public)")
        onStart?(session)
        send(.screenAccept(sid: sid, port: Int(port)))
        Task {
            let reason = await Self.run(session, send: send)
            if sessions[peerID] === session { end(peerID: peerID, sid: sid, reason: reason, notify: true) }
        }
    }

    /// Control connection `owner` closed: its stream and any offer in flight end with it.
    public func connectionClosed(peerID: String, owner: AnyObject) {
        let ownerID = ObjectIdentifier(owner)
        if pending[peerID]?.owner == ownerID { pending[peerID] = nil }
        if let s = sessions[peerID], s.connectionOwner == ownerID {
            end(peerID: peerID, sid: s.sid, reason: "control connection closed", notify: false)
        }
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
    @concurrent private static func run(_ s: ScreenSession, send: @escaping @Sendable (Message) -> Void) async -> String {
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

        let clockUpdates = Task.detached {
            var count = 0
            while !Task.isCancelled {
                s.measureClock()
                count += 1
                do { try await Task.sleep(for: count < 5 ? .milliseconds(200) : .seconds(4)) }
                catch { return }
            }
        }
        defer { clockUpdates.cancel() }
        let sid = s.sid
        let decoder = ScreenDecoder(codec: s.codec, onFrame: { f in
            let sink = s.lock.withLock { st -> (@Sendable (DecodedFrame) -> Void)? in
                guard !st.ended else { return nil }
                st.stats.decoded += 1
                st.stats.lastDecodeMs = f.decodeMs
                let clock = st.clock.estimate(ptsUs: f.ptsUs, decodedAt: ScreenClockEstimate.nowUs())
                st.stats.captureToDecodeMs = clock?.ageMs
                st.stats.clockRTTMs = clock?.rttMs
                st.stats.decodedWidth = CVPixelBufferGetWidth(f.pixelBuffer)
                st.stats.decodedHeight = CVPixelBufferGetHeight(f.pixelBuffer)
                return st.onFrame
            }
            sink?(f)
        }, onNeedKeyframe: { why in
            s.lock.withLock { $0.stats.keyframeRequests += 1 }
            send(.keyframeReq(sid: sid))
        })
        let (wake, wakeCont) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let consumer = Task.detached {
            defer { decoder.invalidate() }
            for await _ in wake {
                while let item = s.pop() { decoder.decode(item.frame, queuedAt: item.at) }
                let c = decoder.counters
                s.lock.withLock { $0.stats.errors = c.errors; $0.stats.dropped = $0.queueDropped + c.dropped }
            }
        }
        defer { wakeCont.finish(); consumer.cancel(); nw.cancel() }

        var parser = ScreenFrameParser()
        do {
            while true {
                for f in try parser.append(try await stream.readSome(max: 64 * 1024)) {
                    if s.push(f) { decoder.needKeyframe("input queue overflow") }
                    wakeCont.yield()
                }
            }
        } catch let e as ScreenFrameError { return "protocol violation: \(e)" }
        catch { return s.lock.withLock { $0.ended } ? "closed" : "stream ended" }
    }
}
