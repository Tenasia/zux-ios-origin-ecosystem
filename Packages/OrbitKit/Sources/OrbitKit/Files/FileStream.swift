import Foundation
import Network
import CryptoKit
import os

let chunkSize = 1 << 20

public struct FileResult: Sendable, Equatable {
    public let fid: String, name: String, ok: Bool
    public let url: URL?, error: String?
    public init(fid: String, name: String, ok: Bool, url: URL? = nil, error: String? = nil) {
        self.fid = fid; self.name = name; self.ok = ok; self.url = url; self.error = error
    }
}

/// `op`'s result, or nil when it did not finish within `seconds`.
func withTimeout<T: Sendable>(_ seconds: Double, _ op: @escaping @Sendable () async -> T) async -> T? {
    await withTaskGroup(of: T?.self) { group in
        group.addTask { await op() }
        group.addTask { try? await Task.sleep(for: .seconds(seconds)); return nil }
        let r = await group.next() ?? nil
        group.cancelAll()
        return r
    }
}

enum FileHasher {
    /// Streams the file in 1 MiB chunks, off the caller's actor.
    @concurrent static func sha256(of url: URL) async throws -> String {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var hasher = SHA256()
        while let chunk = try fh.read(upToCount: chunkSize), !chunk.isEmpty { hasher.update(data: chunk) }
        return Data(hasher.finalize()).hex
    }
}

/// Async read/write on a connected NWConnection. Reads are exact-length, so framing needs no buffer.
final class ByteStream: @unchecked Sendable { // NWConnection is thread-safe; no other mutable state
    let connection: NWConnection
    init(_ connection: NWConnection) { self.connection = connection }

    /// Waits for the connection (TLS included) to be ready; closes it if that takes longer than `timeout`.
    func start(timeout: TimeInterval = 10) async throws {
        let timer = Task { if (try? await Task.sleep(for: .seconds(timeout))) != nil { connection.cancel() } }
        defer { timer.cancel() }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let once = OnceBox(cont)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume(.success(()))
                case .failed(let e), .waiting(let e): once.resume(.failure(e))
                case .cancelled: once.resume(.failure(CancellationError()))
                default: break
                }
            }
            connection.start(queue: .global())
        }
    }

    func read(exactly n: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            connection.receive(minimumIncompleteLength: n, maximumLength: n) { data, _, _, error in
                if let error { cont.resume(throwing: error) }
                else if let data, data.count == n { cont.resume(returning: data) }
                else { cont.resume(throwing: TransferError.eof) }
            }
        }
    }

    /// Whatever bytes are available (1...`max`); throws at the end of the stream.
    func readSome(max: Int = 1 << 18) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            connection.receive(minimumIncompleteLength: 1, maximumLength: max) { data, _, _, error in
                if let error { cont.resume(throwing: error) }
                else if let data, !data.isEmpty { cont.resume(returning: data) }
                else { cont.resume(throwing: TransferError.eof) }
            }
        }
    }

    /// False only if more data arrives (the peer wrote more than it announced); a close or an error both count as the end.
    func atEnd() async -> Bool {
        (try? await read(exactly: 1)) == nil
    }

    func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in if let error { cont.resume(throwing: error) } else { cont.resume() } })
        }
    }
}

/// Receiver side of a file stream (PROTOCOL.md §5): a one-shot TLS listener that accepts a single pinned peer,
/// then reads `[u32 len][{"fid"}]` + `size` raw bytes per expected file, in offer order.
final class IncomingStream: Sendable {
    private let advertiser: Advertiser
    private let idleTimeout: TimeInterval
    private let active = OSAllocatedUnfairLock<NWConnection?>(initialState: nil)

    init(identity: Identity, pinned: Data, idleTimeout: TimeInterval = 60) throws {
        advertiser = try Advertiser(parameters: TLS.parameters(identity: identity) { $0 == pinned }, info: nil)
        self.idleTimeout = idleTimeout
    }

    func start() async throws -> UInt16 { try await advertiser.start() }

    /// Closes the listener and any connection; an in-flight `receive` then fails its remaining files.
    func cancel() {
        advertiser.stop()
        active.withLock { $0?.cancel() }
    }

    /// One result per expected file. A hash mismatch fails only that file; any other failure fails it and everything after it.
    func receive(_ expected: [OfferedFile], into directory: URL, progress: Progress) async -> [FileResult] {
        let accepted = await withTimeout(idleTimeout) { [advertiser] () -> NWConnection? in
            for await c in advertiser.connections { return c }
            return nil
        } ?? nil
        advertiser.stop() // one-shot: no second connection, ever
        guard let nw = accepted else { return expected.map { FileResult(fid: $0.fid, name: $0.name, ok: false, error: "no connection from sender") } }
        active.withLock { $0 = nw }
        let stream = ByteStream(nw)
        let activity = OSAllocatedUnfairLock(initialState: Date())
        let idle = idleTimeout
        let watchdog = Task { // closes the stream when the sender goes quiet
            while (try? await Task.sleep(for: .seconds(idle / 4))) != nil {
                if Date().timeIntervalSince(activity.withLock { $0 }) > idle { nw.cancel(); return }
            }
        }
        defer { watchdog.cancel(); nw.cancel() }

        var results: [FileResult] = []
        do {
            try await withTaskCancellationHandler {
                try await stream.start()
                for (i, offer) in expected.enumerated() {
                    let len = try await stream.read(exactly: 4).reduce(0) { $0 << 8 | Int($1) }
                    guard len > 0, len <= 4096 else { throw TransferError.protocolViolation("bad header length") }
                    let header = try? JSONDecoder().decode([String: String].self, from: try await stream.read(exactly: len))
                    guard header?["fid"] == offer.fid else { throw TransferError.protocolViolation("unexpected file id") }
                    let file = try IncomingFile(directory: directory, name: offer.name, size: offer.size, sha256: offer.sha256)
                    let fp = Progress(totalUnitCount: Int64(offer.size), parent: progress, pendingUnitCount: Int64(offer.size))
                    do {
                        var left = offer.size
                        while left > 0 {
                            let chunk = try await stream.read(exactly: min(left, chunkSize))
                            try file.write(chunk)
                            left -= chunk.count
                            fp.completedUnitCount += Int64(chunk.count)
                            activity.withLock { $0 = Date() }
                        }
                        if i == expected.count - 1 { // data still arriving after the last announced byte: the sender lied about the size
                            let grace = Task { if (try? await Task.sleep(for: .milliseconds(150))) != nil { nw.cancel() } }
                            let extra = await !stream.atEnd()
                            grace.cancel()
                            if extra { throw TransferError.tooLong }
                        }
                        results.append(FileResult(fid: offer.fid, name: offer.name, ok: true, url: try file.finish()))
                    } catch TransferError.hashMismatch {
                        file.abort()
                        results.append(FileResult(fid: offer.fid, name: offer.name, ok: false, error: "\(TransferError.hashMismatch)"))
                    } catch { file.abort(); throw error }
                }
            } onCancel: { nw.cancel() }
        } catch {
            let why = Task.isCancelled ? "cancelled" : "\(error)"
            results += expected.dropFirst(results.count).map { FileResult(fid: $0.fid, name: $0.name, ok: false, error: why) }
        }
        return results
    }
}

/// Sender side of a file stream: connects to the receiver's listener, pinned, and writes the files in order.
final class OutgoingStream: Sendable {
    struct File: Sendable { let fid: String, url: URL, size: Int, progress: Progress }

    private let stream: ByteStream

    init(host: NWEndpoint.Host, port: UInt16, identity: Identity, pinned: Data) throws {
        guard let p = NWEndpoint.Port(rawValue: port), port != 0 else { throw TransferError.protocolViolation("bad port") }
        stream = ByteStream(NWConnection(host: host, port: p, using: TLS.parameters(identity: identity) { $0 == pinned }))
    }

    func close() { stream.connection.cancel() }

    /// Returns once every byte has been handed to the OS. The caller keeps the stream open until the receiver confirms over the
    /// control channel, then calls `close()` (closing earlier can discard data the receiver has not read yet).
    func send(_ files: [File]) async throws {
        try await withTaskCancellationHandler {
            let stream = stream
            do { try await stream.start() } catch { throw TransferError.io("cannot connect to receiver: \(error)") }
            for f in files {
                try await stream.write(Frame.encode(JSONEncoder().encode(["fid": f.fid])))
                let fh = try FileHandle(forReadingFrom: f.url)
                defer { try? fh.close() }
                var left = f.size
                while left > 0 {
                    try Task.checkCancellation()
                    guard let chunk = try fh.read(upToCount: min(left, chunkSize)), !chunk.isEmpty else { throw TransferError.short }
                    try await stream.write(chunk) // waits for the OS to take the chunk: backpressure
                    left -= chunk.count
                    f.progress.completedUnitCount += Int64(chunk.count)
                }
            }
        } onCancel: { close() }
    }
}
