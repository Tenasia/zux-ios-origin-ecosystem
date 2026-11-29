import Foundation
import Network

public let orbitServiceType = "_orbit._tcp"

/// What this device advertises (PROTOCOL.md §3.1).
public struct DeviceInfo: Sendable, Equatable {
    public var id: String, name: String, kind: DeviceKind
    /// First 16 hex chars of the certificate SHA-256.
    public var fingerprintPrefix: String

    public init(id: String, name: String, kind: DeviceKind, fingerprintHex: String) {
        self.id = id; self.name = name; self.kind = kind; self.fingerprintPrefix = String(fingerprintHex.prefix(16))
    }

    var txtRecord: NWTXTRecord {
        NWTXTRecord(["id": id, "name": name, "kind": kind.rawValue, "v": String(OrbitKit.protocolVersion), "fp": fingerprintPrefix])
    }
}

public struct DiscoveredPeer: Sendable, Equatable, Identifiable {
    public let id: String, name: String, kind: DeviceKind, fingerprintPrefix: String
    public let endpoint: NWEndpoint
}

/// Listens for control connections and advertises `_orbit._tcp` with the TXT record.
public final class Advertiser: @unchecked Sendable { // NWListener is thread-safe; the only mutable state is the stream continuations
    public let connections: AsyncStream<NWConnection>
    /// Listener states after `start()` (only the newest is kept); finishes when cancelled.
    public let states: AsyncStream<NWListener.State>
    private let connectionsCont: AsyncStream<NWConnection>.Continuation
    private let statesCont: AsyncStream<NWListener.State>.Continuation
    private let listener: NWListener
    private let queue = DispatchQueue(label: "orbit.advertiser")

    /// `info == nil` listens without advertising (tests). `port == nil` takes any free port.
    public init(parameters: NWParameters, info: DeviceInfo?, port: NWEndpoint.Port? = nil) throws {
        listener = try port.map { try NWListener(using: parameters, on: $0) } ?? NWListener(using: parameters)
        if let info {
            listener.service = NWListener.Service(name: info.name, type: orbitServiceType, txtRecord: info.txtRecord)
        }
        (connections, connectionsCont) = AsyncStream<NWConnection>.makeStream()
        (states, statesCont) = AsyncStream<NWListener.State>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let continuation = connectionsCont, statesCont = statesCont
        listener.newConnectionHandler = { continuation.yield($0) }
        listener.stateUpdateHandler = { if case .cancelled = $0 { continuation.finish(); statesCont.finish() } }
    }

    /// Starts listening and returns the OS-assigned port once ready. Throws if it fails, waits or is cancelled first.
    public func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
            let once = OnceBox(cont)
            let connectionsCont = connectionsCont, statesCont = statesCont
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: once.resume(.success(listener.port?.rawValue ?? 0))
                case .failed(let e), .waiting(let e): once.resume(.failure(e))
                case .cancelled: once.resume(.failure(CancellationError()))
                default: break
                }
                statesCont.yield(state)
                if case .cancelled = state { connectionsCont.finish(); statesCont.finish() }
            }
            listener.start(queue: queue)
        }
    }

    public func stop() { listener.cancel() }
}

/// Resumes a continuation at most once, from any thread.
final class OnceBox<T: Sendable>: @unchecked Sendable { // `cont` is guarded by `lock`
    private let lock = NSLock()
    private var cont: CheckedContinuation<T, Error>?
    init(_ cont: CheckedContinuation<T, Error>) { self.cont = cont }
    func resume(_ result: Result<T, Error>) {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        c?.resume(with: result)
    }
}

/// Browses for `_orbit._tcp` peers and publishes the current set (own advertisement excluded by `id`).
public final class Browser: @unchecked Sendable { // NWBrowser is thread-safe
    public let peers: AsyncStream<[DiscoveredPeer]>
    /// Browse failures (including Local Network permission denial; see `LocalNetwork.isPolicyDenied`).
    public let errors: AsyncStream<NWError>
    private let browser: NWBrowser
    private let queue = DispatchQueue(label: "orbit.browser")

    public init(ignoringID ownID: String?) {
        browser = NWBrowser(for: .bonjourWithTXTRecord(type: orbitServiceType, domain: nil), using: .tcp)
        let (peerStream, peerCont) = AsyncStream<[DiscoveredPeer]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (errStream, errCont) = AsyncStream<NWError>.makeStream()
        peers = peerStream; errors = errStream
        browser.browseResultsChangedHandler = { results, _ in
            let found = results.compactMap { Self.peer(from: $0) }.filter { $0.id != ownID }
            peerCont.yield(found.sorted { $0.name < $1.name })
        }
        browser.stateUpdateHandler = { state in
            switch state {
            case .failed(let e), .waiting(let e): errCont.yield(e)
            case .cancelled: peerCont.finish(); errCont.finish()
            default: break
            }
        }
    }

    public func start() { browser.start(queue: queue) }
    public func stop() { browser.cancel() }

    static func peer(from result: NWBrowser.Result) -> DiscoveredPeer? {
        guard case .bonjour(let txt) = result.metadata,
              let id = txt["id"], let name = txt["name"], let kind = txt["kind"].flatMap(DeviceKind.init(rawValue:)) else { return nil }
        return DiscoveredPeer(id: id, name: name, kind: kind, fingerprintPrefix: txt["fp"] ?? "", endpoint: result.endpoint)
    }
}
