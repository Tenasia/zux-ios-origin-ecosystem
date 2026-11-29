import Foundation
import Network

/// Offers files to a paired peer over its control connection and streams them to the listener the peer opens (PROTOCOL.md §5).
/// Answers (`file_accept`/`file_reject`/`file_done`) must be fed to `handle`.
@MainActor public final class FileSender {
    private let identity: Identity
    private let store: PairedStore
    private let responseTimeout: TimeInterval, offerTimeout: TimeInterval
    private var waiters: [String: AsyncStream<Message>.Continuation] = [:]

    /// `offerTimeout` is how long a person may take to answer a Quick Drop (the receiver gives up after 60 s).
    public init(identity: Identity, store: PairedStore, responseTimeout: TimeInterval = 60, offerTimeout: TimeInterval = DropSession.offerTimeout + 5) {
        self.identity = identity; self.store = store; self.responseTimeout = responseTimeout; self.offerTimeout = offerTimeout
    }

    public func handle(_ message: Message) {
        switch message {
        case .fileAccept(let fid, _), .fileReject(let fid, _), .fileDone(let fid, _), .dropAccept(let fid, _), .dropDecline(let fid), .dropDone(let fid, _):
            waiters[fid]?.yield(message)
        default: break
        }
    }

    /// Sends the files one after another. `progress` is the overall progress (total set here; one child per file);
    /// cancelling the calling task or `progress` aborts the transfer, and the receiver deletes its partial file.
    /// `nameOverride` announces a different file name (for testing receivers against hostile names).
    public func send(_ urls: [URL], to peerID: String, via conn: PeerConnection, progress: Progress,
                     nameOverride: String? = nil) async -> TransferOutcome {
        guard let peer = store.device(id: peerID), let pinned = Data(hex: peer.fingerprint) else { return TransferOutcome(error: "not paired") }
        let plan: [(url: URL, size: Int)]
        do { plan = try Self.plan(urls) } catch { return TransferOutcome(error: "\(error)") }
        progress.totalUnitCount = Int64(plan.reduce(0) { $0 + $1.size })
        var outcome = TransferOutcome()
        for (url, size) in plan {
            if Task.isCancelled { outcome.files.append(FileResult(fid: "", name: url.lastPathComponent, ok: false, error: "cancelled")); continue }
            let child = Progress(totalUnitCount: Int64(size), parent: progress, pendingUnitCount: Int64(size))
            outcome.files.append(await sendOne(url, name: nameOverride ?? url.lastPathComponent, size: size, progress: child, pinned: pinned, via: conn))
        }
        return outcome
    }

    private static func plan(_ urls: [URL]) throws -> [(url: URL, size: Int)] {
        guard !urls.isEmpty else { throw TransferError.io("nothing to send") }
        return try urls.map { url in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values?.isRegularFile == true, let size = values?.fileSize else { throw TransferError.io("\(url.lastPathComponent) is not a regular file") }
            return (url, size)
        }
    }

    /// Quick Drop: one `drop_offer` for the whole batch (files, and/or inline text, and/or a link), one answer from the person on the
    /// other side, one file stream for all files. `progress` is overall; `outcome.declined` is true if the offer was declined or timed out.
    public func drop(urls: [URL], text: String? = nil, url: String? = nil, to peerID: String, via conn: PeerConnection,
                     progress: Progress) async -> TransferOutcome {
        guard let peer = store.device(id: peerID), let pinned = Data(hex: peer.fingerprint) else { return TransferOutcome(error: "not paired") }
        let plan: [(url: URL, size: Int)]
        do {
            try DropSession.checkInlineSize(text: text, url: url)
            plan = urls.isEmpty ? [] : try Self.plan(urls)
            guard !plan.isEmpty || text != nil || url != nil else { throw DropSession.Invalid.empty }
        } catch { return TransferOutcome(error: "\(error)") }
        progress.totalUnitCount = Int64(plan.reduce(0) { $0 + $1.size })
        var items: [OfferedFile] = []
        for (file, size) in plan {
            do { items.append(OfferedFile(fid: UUID().uuidString.lowercased(), name: file.lastPathComponent, size: size, sha256: try await FileHasher.sha256(of: file))) }
            catch { return TransferOutcome(error: "\(file.lastPathComponent): \(error)") }
        }
        let did = UUID().uuidString.lowercased()
        var session = DropSession(did: did, now: Date())
        let (answers, continuation) = AsyncStream<Message>.makeStream()
        waiters[did] = continuation
        defer { waiters[did] = nil; continuation.finish() }
        func fail(_ why: String) -> TransferOutcome {
            session.fail(why)
            return TransferOutcome(files: items.map { FileResult(fid: $0.fid, name: $0.name, ok: false, error: why) }, error: Task.isCancelled ? "cancelled" : why)
        }

        conn.send(.dropOffer(did: did, items: items, text: text, url: url))
        switch await next(answers, timeout: offerTimeout) {
        case .dropDecline: session.decline(); return TransferOutcome(declined: true)
        case .dropAccept(_, let port)?:
            guard session.accept(port: port, now: Date()) else { return fail("offer expired") }
            if !items.isEmpty {
                guard let host = conn.remoteHost else { return fail("unknown peer address") }
                do {
                    let out = try OutgoingStream(host: host, port: UInt16(clamping: port), identity: identity, pinned: pinned)
                    defer { out.close() }
                    session.begin()
                    let files = zip(plan, items).map { OutgoingStream.File(fid: $1.fid, url: $0.url, size: $0.size,
                                                                          progress: Progress(totalUnitCount: Int64($0.size), parent: progress, pendingUnitCount: Int64($0.size))) }
                    try await out.send(files)
                    guard case .dropDone(_, let results)? = await next(answers) else { return fail("no confirmation from receiver") }
                    return finished(results)
                } catch { return fail("\(error)") }
            }
            guard case .dropDone(_, let results)? = await next(answers) else { return fail("no confirmation from receiver") }
            return finished(results)
        default: return fail("no answer from receiver")
        }

        func finished(_ results: [DropResult]) -> TransferOutcome {
            session.finish(results)
            let ok = Dictionary(results.map { ($0.fid, $0.ok) }, uniquingKeysWith: { $1 })
            return TransferOutcome(files: items.map { FileResult(fid: $0.fid, name: $0.name, ok: ok[$0.fid] == true, error: ok[$0.fid] == true ? nil : "failed on the receiver") })
        }
    }

    private func sendOne(_ url: URL, name: String, size: Int, progress: Progress, pinned: Data, via conn: PeerConnection) async -> FileResult {
        let fid = UUID().uuidString.lowercased()
        func fail(_ why: String) -> FileResult { FileResult(fid: fid, name: name, ok: false, error: Task.isCancelled ? "cancelled" : why) }
        let sha: String
        do { sha = try await FileHasher.sha256(of: url) } catch { return fail("\(error)") }
        let (answers, continuation) = AsyncStream<Message>.makeStream()
        waiters[fid] = continuation
        defer { waiters[fid] = nil; continuation.finish() }

        conn.send(.fileOffer(fid: fid, name: name, size: size, sha256: sha))
        switch await next(answers) {
        case .fileReject(_, let reason): return fail("rejected: \(reason)")
        case .fileAccept(_, let port):
            guard let host = conn.remoteHost else { return fail("unknown peer address") }
            do {
                let out = try OutgoingStream(host: host, port: UInt16(clamping: port), identity: identity, pinned: pinned)
                defer { out.close() }
                try await out.send([.init(fid: fid, url: url, size: size, progress: progress)])
                guard case .fileDone(_, let ok)? = await next(answers) else { return fail("no confirmation from receiver") }
                return ok ? FileResult(fid: fid, name: name, ok: true) : fail("receiver reported failure")
            } catch { return fail("\(error)") }
        default: return fail("no answer from receiver")
        }
    }

    private func next(_ answers: AsyncStream<Message>, timeout: TimeInterval? = nil) async -> Message? {
        await withTimeout(timeout ?? responseTimeout) { await answers.first { _ in true } } ?? nil
    }
}
