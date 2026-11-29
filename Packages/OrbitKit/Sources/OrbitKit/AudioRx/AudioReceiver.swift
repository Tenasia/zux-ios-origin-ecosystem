import CryptoKit
import Foundation
import Network
import Observation
import Synchronization
import os

/// Receiving side of device-to-Mac audio (PROTOCOL.md §3 and §4): turns an `audio_offer` from a paired device into a UDP listener,
/// a random key and salt, and a mixer stream; tears it down on `audio_stop`, control disconnect, a toggle change or 5 s of silence.
@MainActor @Observable
public final class AudioReceiver {
    /// Device ids that currently have a live stream.
    public private(set) var active: Set<String> = []
    @ObservationIgnored public let mixer: AudioMixer
    @ObservationIgnored private let store: PairedStore
    @ObservationIgnored private let idleTimeout: TimeInterval
    @ObservationIgnored private var sessions: [String: Session] = [:]
    /// Offers whose UDP port is still being bound, by device, with the control connection that made them.
    @ObservationIgnored private var pending: [String: ObjectIdentifier] = [:]
    @ObservationIgnored private let log = Logger(subsystem: "com.tenasia.orbit", category: "audio")

    public init(mixer: AudioMixer, store: PairedStore, idleTimeout: TimeInterval = 5) {
        self.mixer = mixer; self.store = store; self.idleTimeout = idleTimeout
    }

    private final class Session: @unchecked Sendable { // network-queue state is confined to `queue`; the rest is atomic or immutable
        let sid: String, peerID: String, peerName: String
        let owner: ObjectIdentifier
        let send: @Sendable (Message) -> Void
        let listener: NWListener
        let jitter: JitterBuffer
        let key: SymmetricKey, salt: Data
        let allowedHost: String
        let queue = DispatchQueue(label: "orbit.audio.rx")
        let lastPacket: Atomic<UInt64>
        let received = Atomic<Int>(0), rejected = Atomic<Int>(0), foreign = Atomic<Int>(0)
        var flows: [NWConnection] = [] // queue-confined
        var watchdog: Task<Void, Never>?

        init(sid: String, peerID: String, peerName: String, owner: ObjectIdentifier, send: @escaping @Sendable (Message) -> Void,
             listener: NWListener, jitter: JitterBuffer, key: SymmetricKey, salt: Data, allowedHost: String) {
            self.sid = sid; self.peerID = peerID; self.peerName = peerName; self.owner = owner; self.send = send
            self.listener = listener; self.jitter = jitter; self.key = key; self.salt = salt; self.allowedHost = allowedHost
            lastPacket = Atomic(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
        }

        func ingest(_ datagram: Data) {
            guard let packet = try? AudioPacket.open(datagram, key: key, salt: salt), packet.ts % UInt32(AudioPacket.framesPerPacket) == 0 else {
                rejected.wrappingAdd(1, ordering: .relaxed); return
            }
            lastPacket.store(clock_gettime_nsec_np(CLOCK_UPTIME_RAW), ordering: .relaxed)
            received.wrappingAdd(1, ordering: .relaxed)
            packet.payload.withUnsafeBytes { _ = jitter.push(frame: Int64(packet.ts / UInt32(AudioPacket.framesPerPacket)), payload: $0) }
        }

        /// Only the control connection's host may send; anything else is dropped before any crypto.
        func adopt(_ flow: NWConnection) {
            guard case .hostPort(let host, _) = flow.endpoint, AudioReceiver.hostKey(host) == allowedHost else {
                foreign.wrappingAdd(1, ordering: .relaxed); flow.cancel(); return
            }
            flows.append(flow)
            flow.start(queue: queue)
            receive(on: flow)
        }

        private func receive(on flow: NWConnection) {
            flow.receiveMessage { [self] data, _, _, error in
                if let data { ingest(data) }
                if error == nil { receive(on: flow) } else { flow.cancel() }
            }
        }

        func stop() {
            watchdog?.cancel()
            listener.cancel()
            queue.async { [self] in flows.forEach { $0.cancel() }; flows.removeAll() }
        }
    }

    /// Address text without the zone suffix or an IPv4-mapped prefix, so `fe80::1%en0` and `::ffff:10.0.0.2` compare sanely.
    nonisolated static func hostKey(_ host: NWEndpoint.Host) -> String {
        var s = "\(host)"
        if let i = s.firstIndex(of: "%") { s = String(s[..<i]) }
        if s.hasPrefix("::ffff:") { s = String(s.dropFirst(7)) }
        return s
    }

    /// Handles `audio_offer` and `audio_stop` from an authenticated paired device. `owner` identifies the control connection.
    public func handle(_ message: Message, peerID: String, peerHost: NWEndpoint.Host?, owner: AnyObject, send: @escaping @Sendable (Message) -> Void) {
        switch message {
        case let .audioOffer(sid, rate, ch, fmt, frameMs):
            Task { await offer(sid: sid, rate: rate, ch: ch, fmt: fmt, frameMs: frameMs, peerID: peerID, peerHost: peerHost, owner: ObjectIdentifier(owner), send: send) }
        case let .audioStop(sid):
            if sessions[peerID]?.sid == sid { teardown(peerID: peerID, reason: "stopped by device", notify: false) }
        default: break
        }
    }

    private func offer(sid: String, rate: Int, ch: Int, fmt: String, frameMs: Int, peerID: String, peerHost: NWEndpoint.Host?,
                       owner: ObjectIdentifier, send: @escaping @Sendable (Message) -> Void) async {
        guard let peer = store.device(id: peerID) else { return send(.audioStop(sid: sid)) }
        guard rate == 48000, ch == 2, fmt == "s16le", frameMs == 10 else {
            log.notice("refused audio offer from \(peer.name, privacy: .public): \(rate)/\(ch)/\(fmt, privacy: .public)/\(frameMs)")
            send(.error(code: "bad_audio_offer", msg: "only 48000 Hz, 2 ch, s16le, 10 ms frames"))
            return send(.audioStop(sid: sid))
        }
        guard peer.receiveAudio else {
            log.notice("audio from \(peer.name, privacy: .public) refused: receive audio is off")
            return send(.audioStop(sid: sid))
        }
        guard let peerHost else { return send(.audioStop(sid: sid)) }
        teardown(peerID: peerID, reason: "replaced by a new offer", notify: true)
        pending[peerID] = owner
        do {
            let listener = try NWListener(using: .udp)
            let key = SymmetricKey(size: .bits256)
            let salt = Data((0..<4).map { _ in UInt8.random(in: 0...255) })
            let jitter = JitterBuffer(targetMs: mixer.latencyMs)
            let s = Session(sid: sid, peerID: peerID, peerName: peer.name, owner: owner, send: send, listener: listener, jitter: jitter,
                            key: key, salt: salt, allowedHost: Self.hostKey(peerHost))
            listener.newConnectionHandler = { [s] in s.adopt($0) }
            let port = try await Self.start(listener, queue: s.queue)
            // The control connection closed (or a newer offer arrived) while the port was being bound.
            guard pending[peerID] == owner else { return s.stop() }
            pending[peerID] = nil
            sessions[peerID] = s
            active.insert(peerID)
            mixer.addStream(id: peerID, jitter: jitter, volume: Float(peer.volume))
            s.watchdog = Task { [weak self, idle = idleTimeout] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(250))
                    let silent = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- s.lastPacket.load(ordering: .relaxed)) / 1e9
                    if silent > idle { self?.teardown(peerID: peerID, reason: "no packets for \(Int(idle)) s", notify: true); return }
                }
            }
            log.notice("audio from \(peer.name, privacy: .public): udp port \(port), expecting host \(s.allowedHost, privacy: .public)")
            send(.audioAccept(sid: sid, udpPort: Int(port), key: Data(key.withUnsafeBytes { Array($0) }).base64EncodedString(), salt: salt.base64EncodedString()))
        } catch {
            if pending[peerID] == owner { pending[peerID] = nil }
            log.error("audio offer from \(peer.name, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            send(.audioStop(sid: sid))
        }
    }

    private static func start(_ listener: NWListener, queue: DispatchQueue) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
            let once = OnceBox(cont)
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: once.resume(.success(listener.port?.rawValue ?? 0))
                case .failed(let e): once.resume(.failure(e))
                case .cancelled: once.resume(.failure(CancellationError()))
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    /// The control connection `owner` of this device ended (or the device was unpaired).
    public func connectionClosed(peerID: String, owner: AnyObject) {
        if pending[peerID] == ObjectIdentifier(owner) { pending[peerID] = nil }
        if sessions[peerID]?.owner == ObjectIdentifier(owner) { teardown(peerID: peerID, reason: "control connection closed", notify: false) }
    }

    public func teardown(peerID: String, reason: String, notify: Bool) {
        guard let s = sessions.removeValue(forKey: peerID) else { return }
        s.stop()
        mixer.removeStream(id: peerID)
        active.remove(peerID)
        if notify { s.send(.audioStop(sid: s.sid)) }
        let c = s.jitter.counters
        log.notice("audio stream from \(s.peerName, privacy: .public) ended (\(reason, privacy: .public)): received=\(s.received.load(ordering: .relaxed)) played=\(c.played) underruns=\(c.underruns) lost=\(c.lost) late=\(c.late) dropped=\(c.dropped) resyncs=\(c.resyncs) overflow=\(c.overflow) bad=\(s.rejected.load(ordering: .relaxed)) foreign=\(s.foreign.load(ordering: .relaxed)) target=\(c.targetFrames * 10)ms")
    }

    // MARK: Per-device settings

    /// Turning it off also ends a running stream.
    public func setReceiveAudio(id: String, _ on: Bool) {
        try? store.setReceiveAudio(id: id, on)
        if !on { teardown(peerID: id, reason: "receive audio turned off", notify: true) }
    }

    public func setVolume(id: String, _ v: Double) {
        try? store.setVolume(id: id, v)
        mixer.setVolume(id: id, Float(v))
    }

    public func level(id: String) -> Float { mixer.level(id: id) }
    public func counters(id: String) -> JitterBuffer.Counters? { sessions[id]?.jitter.counters }
}
