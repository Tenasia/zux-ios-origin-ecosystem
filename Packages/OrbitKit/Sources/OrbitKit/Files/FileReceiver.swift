import Foundation
import os

/// Answers incoming offers from paired peers: asks the delegate (default: the peer's auto-accept setting), opens a one-shot
/// listener, streams into the destination folder and reports the result over the control channel.
@MainActor public final class FileReceiver {
    public weak var delegate: (any TransferDelegate)?
    private let identity: Identity
    private let store: PairedStore
    private let destination: @Sendable () -> URL
    private let idleTimeout: TimeInterval
    private let offerTimeout: TimeInterval
    private let log = Logger(subsystem: "com.tenasia.orbit", category: "files")

    public init(identity: Identity, store: PairedStore, destination: @escaping @Sendable () -> URL = { TransferSettings.destination() },
                idleTimeout: TimeInterval = 60, offerTimeout: TimeInterval = 60) {
        self.identity = identity; self.store = store; self.destination = destination
        self.idleTimeout = idleTimeout; self.offerTimeout = offerTimeout
    }

    /// Replies to build for the message flavor that started the exchange.
    private struct Replies {
        let accept: @Sendable (Int) -> Message, decline: @Sendable (String) -> Message, done: @Sendable ([FileResult]) -> Message
    }

    /// `peerID` must already be authenticated (paired, fingerprint matched) by the caller.
    public func handle(_ message: Message, peerID: String, via conn: PeerConnection) {
        switch message {
        case let .fileOffer(fid, name, size, sha256):
            let item = OfferedFile(fid: fid, name: name, size: size, sha256: sha256)
            let replies = Replies(accept: { .fileAccept(fid: fid, port: $0) }, decline: { .fileReject(fid: fid, reason: $0) },
                                  done: { .fileDone(fid: fid, ok: $0.allSatisfy(\.ok)) })
            Task { await process(id: fid, items: [item], text: nil, url: nil, peerID: peerID, replies: replies, via: conn) }
        case let .dropOffer(did, items, text, url):
            let replies = Replies(accept: { .dropAccept(did: did, port: $0) }, decline: { _ in .dropDecline(did: did) },
                                  done: { results in .dropDone(did: did, results: results.map { DropResult(fid: $0.fid, ok: $0.ok) }) })
            Task { await process(id: did, items: items, text: text, url: url, peerID: peerID, replies: replies, via: conn) }
        default: break
        }
    }

    private func process(id: String, items: [OfferedFile], text: String?, url: String?, peerID: String, replies: Replies,
                         via conn: PeerConnection) async {
        guard let peer = store.device(id: peerID), let pinned = Data(hex: peer.fingerprint) else {
            return conn.send(replies.decline("not_paired"))
        }
        let drop = IncomingDrop(id: id, peerID: peerID, peerName: peer.name, items: items, text: text, url: url)
        do { try DropSession.validate(items: items, text: text, url: url) } catch {
            log.notice("refused offer \(id, privacy: .public) from \(peer.name, privacy: .public): \(String(describing: error), privacy: .public)")
            conn.send(.error(code: "bad_offer", msg: "\(error)"))
            return conn.send(replies.decline("bad_offer"))
        }
        var session = DropSession(did: id, now: Date())
        let delegate = delegate
        let fallback: DropDecision = peer.autoAccept ? .autoAccept : .decline
        let answer = await withTimeout(offerTimeout) { await delegate?.decide(drop) ?? fallback }
        if answer == nil { session.timeOut() }
        let decision = answer ?? .decline
        log.notice("offer \(id, privacy: .public) from \(peer.name, privacy: .public): \(String(describing: decision), privacy: .public)")

        let total = items.reduce(0) { $0 + Int64($1.size) }
        let transfer = Transfer(id: id, direction: .incoming, peerName: peer.name, title: drop.title, progress: Progress(totalUnitCount: total))
        guard decision.accepted, session.accept(port: 0, now: Date()) else {
            session.decline()
            conn.send(replies.decline(session.state == .timedOut ? "timeout" : "declined"))
            delegate?.transferEnded(transfer, TransferOutcome(declined: true, decision: decision))
            return
        }
        guard !items.isEmpty else { // text/link only: nothing to stream
            conn.send(replies.accept(0))
            delegate?.transferEnded(transfer, TransferOutcome(decision: decision, text: text, url: url))
            return conn.send(replies.done([]))
        }
        let stream: IncomingStream, port: UInt16
        do {
            stream = try IncomingStream(identity: identity, pinned: pinned, idleTimeout: idleTimeout)
            port = try await stream.start()
        } catch {
            conn.send(replies.decline("internal_error"))
            delegate?.transferEnded(transfer, TransferOutcome(error: "\(error)", decision: decision))
            return
        }
        transfer.progress.cancellationHandler = { stream.cancel() }
        session.begin()
        delegate?.transferBegan(transfer)
        conn.send(replies.accept(Int(port)))
        let results = await stream.receive(items, into: destination(), progress: transfer.progress)
        for r in results where !r.ok { log.error("\(r.name, privacy: .public) failed: \(r.error ?? "?", privacy: .public)") }
        session.finish(results.map { DropResult(fid: $0.fid, ok: $0.ok) })
        delegate?.transferEnded(transfer, TransferOutcome(files: results, decision: decision, text: text, url: url))
        conn.send(replies.done(results))
    }
}
