import Foundation
import Network

/// Offers files to a paired peer over its control connection and streams them to the listener the peer opens (PROTOCOL.md §5).
/// Answers (`file_accept`/`file_reject`/`file_done`) must be fed to `handle`.
@MainActor public final class FileSender {
    private let identity: Identity
    private let store: PairedStore
    private let responseTimeout: TimeInterval
    private var waiters: [String: AsyncStream<Message>.Continuation] = [:]

    public init(identity: Identity, store: PairedStore, responseTimeout: TimeInterval = 60) {
        self.identity = identity; self.store = store; self.responseTimeout = responseTimeout
    }

    public func handle(_ message: Message) {
        switch message {
        case .fileAccept(let fid, _), .fileReject(let fid, _), .fileDone(let fid, _): waiters[fid]?.yield(message)
        default: break
        }
    }

    /// Sends the files one after another. `progress` is the overall progress (total set here; one child per file);
    /// cancelling the calling task or `progress` aborts the transfer, and the receiver deletes its partial file.
    /// `nameOverride` announces a different file name (for testing receivers against hostile names).
    public func send(_ urls: [URL], to peerID: String, via conn: PeerConnection, progress: Progress,
                     nameOverride: String? = nil) async -> TransferOutcome {
        guard let peer = store.device(id: peerID), let pinned = Data(hex: peer.fingerprint) else { return TransferOutcome(error: "not paired") }
        var plan: [(url: URL, size: Int)] = []
        for url in urls {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values?.isRegularFile == true, let size = values?.fileSize else { return TransferOutcome(error: "\(url.lastPathComponent) is not a regular file") }
            plan.append((url, size))
        }
        progress.totalUnitCount = Int64(plan.reduce(0) { $0 + $1.size })
        var outcome = TransferOutcome()
        for (url, size) in plan {
            if Task.isCancelled { outcome.files.append(FileResult(fid: "", name: url.lastPathComponent, ok: false, error: "cancelled")); continue }
            let child = Progress(totalUnitCount: Int64(size), parent: progress, pendingUnitCount: Int64(size))
            outcome.files.append(await sendOne(url, name: nameOverride ?? url.lastPathComponent, size: size, progress: child, pinned: pinned, via: conn))
        }
        return outcome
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

    private func next(_ answers: AsyncStream<Message>) async -> Message? {
        await withTimeout(responseTimeout) { await answers.first { _ in true } } ?? nil
    }
}
