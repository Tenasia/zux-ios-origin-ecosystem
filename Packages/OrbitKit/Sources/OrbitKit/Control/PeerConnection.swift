import Foundation
import Network
import CryptoKit
import Security

public enum TLS {
    /// TLS 1.3 with mutual authentication. `accept` decides, from the peer's leaf-certificate SHA-256, whether to proceed:
    /// pairing mode accepts anything; otherwise compare with the pinned fingerprint(s).
    public static func parameters(identity: Identity, accept: @escaping @Sendable (Data) -> Bool) -> NWParameters {
        let options = NWProtocolTLS.Options()
        let sec = options.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv13)
        sec_protocol_options_set_local_identity(sec, sec_identity_create(identity.secIdentity)!)
        sec_protocol_options_set_peer_authentication_required(sec, true) // makes the listener ask clients for a certificate too
        sec_protocol_options_set_verify_block(sec, { _, trust, complete in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let leaf = (SecTrustCopyCertificateChain(secTrust) as? [SecCertificate])?.first else { return complete(false) }
            complete(accept(Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data))))
        }, DispatchQueue(label: "orbit.tls.verify"))
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        return NWParameters(tls: options, tcp: tcp)
    }

    static func peerFingerprint(of connection: NWConnection) -> Data? {
        guard let meta = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return nil }
        var leaf: Data?
        sec_protocol_metadata_access_peer_certificate_chain(meta.securityProtocolMetadata) { cert in
            if leaf == nil, let c = sec_certificate_copy_ref(cert).takeRetainedValue() as SecCertificate? {
                leaf = Data(SHA256.hash(data: SecCertificateCopyData(c) as Data))
            }
        }
        return leaf
    }
}

/// A framed, ping-supervised control connection. Surfaces `Event`s; pings/pongs are handled internally.
public final class PeerConnection: @unchecked Sendable { // all mutable state is confined to `queue`
    public enum Event: Sendable {
        case ready(peerFingerprint: Data)
        case message(Message)
        case closed(reason: String)
    }

    public let events: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation
    private let connection: NWConnection
    private let hello: Message
    private let pingInterval: TimeInterval
    private let connectTimeout: TimeInterval
    private let queue = DispatchQueue(label: "orbit.peer")
    private var decoder = FrameDecoder()
    private var lastReceived = Date()
    private var timer: DispatchSourceTimer?
    private var isClosed = false
    private var isReady = false

    /// A peer is considered gone after 3 missed pings (3 × `pingInterval`).
    public init(connection: NWConnection, hello: Message, pingInterval: TimeInterval = 5, connectTimeout: TimeInterval = 10) {
        self.connection = connection; self.hello = hello; self.pingInterval = pingInterval; self.connectTimeout = connectTimeout
        (events, continuation) = AsyncStream<Event>.makeStream()
    }

    public func start() {
        connection.stateUpdateHandler = { [self] state in
            switch state {
            case .ready: didBecomeReady()
            case .failed(let e), .waiting(let e): close("\(e)")
            case .cancelled: close("cancelled")
            default: break
            }
        }
        connection.start(queue: queue)
        // A rejected TLS handshake on a Bonjour endpoint never fails the connection (it keeps waiting for other addresses).
        queue.asyncAfter(deadline: .now() + connectTimeout) { [self] in if !isReady { close("connect timeout") } }
    }

    public func send(_ message: Message) {
        queue.async { [self] in
            guard !isClosed, let data = try? message.framed() else { return }
            connection.send(content: data, completion: .contentProcessed { [self] error in
                if let error { close("\(error)") }
            })
        }
    }

    /// Address of the other end (resolved even for Bonjour endpoints), for opening file streams back to it.
    public var remoteHost: NWEndpoint.Host? {
        if case .hostPort(let host, _) = connection.currentPath?.remoteEndpoint ?? connection.endpoint { return host }
        return nil
    }

    public func cancel() { queue.async { [self] in close("cancelled locally") } }

    // MARK: queue-confined

    private func didBecomeReady() {
        guard let fp = TLS.peerFingerprint(of: connection) else { return close("no peer certificate") }
        isReady = true
        lastReceived = Date()
        continuation.yield(.ready(peerFingerprint: fp))
        send(hello)
        receiveLoop()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + pingInterval, repeating: pingInterval)
        t.setEventHandler { [self] in
            if Date().timeIntervalSince(lastReceived) > pingInterval * 3 { return close("ping timeout") }
            send(.ping(ts: Int64(Date().timeIntervalSince1970 * 1000)))
        }
        timer = t
        t.resume()
    }

    private func receiveLoop() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self] data, _, isComplete, error in
            if let data, !data.isEmpty {
                lastReceived = Date()
                do {
                    for frame in try decoder.append(data) {
                        guard let message = try? Message.decode(json: frame) else { continue } // malformed frame: ignore, not fatal
                        switch message {
                        case .ping(let ts): send(.pong(ts: ts))
                        case .pong, .unknown: break
                        default: continuation.yield(.message(message))
                        }
                    }
                } catch { return close("\(error)") }
            }
            if let error { close("\(error)") } else if isComplete { close("peer closed") } else if !isClosed { receiveLoop() }
        }
    }

    private func close(_ reason: String) {
        // Called from the connection's callbacks (on `queue`) or via `cancel()`'s queue hop.
        guard !isClosed else { return }
        isClosed = true
        timer?.cancel(); timer = nil
        continuation.yield(.closed(reason: reason))
        continuation.finish()
        connection.cancel()
    }
}
