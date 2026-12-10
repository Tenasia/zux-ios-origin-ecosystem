import Darwin
import Foundation
import Network
import Observation
import os

/// Mac-side owner of discovery, the control listener, pairing and per-device connections.
/// Peers (phones/tablets) initiate connections; this side listens, so there is exactly one connection per paired device.
@MainActor @Observable
public final class DeviceHub {
    public private(set) var paired: [PairedDevice]
    public private(set) var online: Set<String> = []
    public private(set) var pairingCode: String?
    public private(set) var pairingTarget: DiscoveredPeer?
    /// Latest discovery/listener failure (for example Local Network permission denied).
    public private(set) var lastError: String?
    public private(set) var port: UInt16?
    /// Set when discovery or the listener failed with the Local Network policy-denied error (macOS has no query API for this).
    public private(set) var localNetworkDenied = false
    private var discovered: [DiscoveredPeer] = []

    /// Discovered peers that are not paired yet.
    public var nearby: [DiscoveredPeer] {
        let ids = Set(paired.map(\.id))
        return discovered.filter { !ids.contains($0.id) }
    }

    public let deviceID: String
    private let deviceName: String
    private let hardwareModel: String? = {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &bytes, &size, nil, 0) == 0 else { return nil }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }()
    private let identity: Identity
    private let store: PairedStore
    public let receiver: FileReceiver
    public let audio: AudioReceiver
    /// Device-to-Mac screen mirroring.
    public let screen: ScreenReceiver
    public let screenSender: ScreenSender
    /// Mac-to-device audio.
    public let tx: AudioSender
    /// `hello` caps of each online device.
    public private(set) var capabilities: [String: [String]] = [:]
    public private(set) var deskSessions: [String: String] = [:]
    public var onDeskSessionEnded: ((String) -> Void)?
    private let sender: FileSender
    private var session = PairingSession()
    private var pairingGeneration = 0
    private struct PairingGate: Sendable { var open = false; var fingerprintPrefix: String? }
    private let pairingGate = OSAllocatedUnfairLock(initialState: PairingGate()) // read by the TLS verify block off the main actor
    private var connections: [String: PeerConnection] = [:]
    private var advertiser: Advertiser?
    private var browser: Browser?
    /// "stopped", "starting", "ready", "waiting: …", "failed: …" or "cancelled".
    public private(set) var listenerState = "stopped"
    /// Last network path seen by the monitor, e.g. "satisfied [en0]".
    public private(set) var lastPath = "unknown"
    private var listenerGeneration = 0
    private var restartPending = false
    private var listenerBackoff = Backoff()
    private var listenerReadySince: Date?
    private var pathMonitor: NWPathMonitor?
    private var lastInterfaces: [String]?
    private var lastSatisfied = true
    private let log = Logger(subsystem: "com.tenasia.orbit", category: "hub")

    public init(identity: Identity, deviceID: String, deviceName: String, store: PairedStore = PairedStore(),
                destination: @escaping @Sendable () -> URL = { TransferSettings.destination() }, mixer: AudioMixer = AudioMixer(),
                capture: @escaping @Sendable () -> any CaptureSource = { SystemAudioTap() }, audioMode: TapMode = .mirror) {
        self.identity = identity; self.deviceID = deviceID; self.deviceName = deviceName; self.store = store
        receiver = FileReceiver(identity: identity, store: store, destination: destination)
        sender = FileSender(identity: identity, store: store)
        audio = AudioReceiver(mixer: mixer, store: store)
        screen = ScreenReceiver(identity: identity, store: store)
        screenSender = ScreenSender(identity: identity)
        tx = AudioSender(mode: audioMode, makeSource: capture)
        paired = store.devices
    }

    public func start() async {
        await startListener(reason: "start")
        startPathMonitor()

        let b = Browser(ignoringID: deviceID)
        browser = b
        b.start()
        Task { for await peers in b.peers { self.discovered = peers } }
        Task { for await e in b.errors { self.noteDenial(e); self.fail("discovery: \(e)") } }
    }

    // MARK: Listener resilience

    /// (Re)starts the control listener and its Bonjour advertisement on the same port when possible (else any free port).
    /// A newer call supersedes an older one, and the old listener is cancelled; established connections are untouched.
    private func startListener(reason: String) async {
        listenerGeneration += 1
        restartPending = false
        let gen = listenerGeneration
        advertiser?.stop(); advertiser = nil
        listenerState = "starting"
        log.notice("listener starting (\(reason, privacy: .public)), preferred port \(self.port.map(String.init) ?? "any", privacy: .public)")
        let store = store, gate = pairingGate
        let params = TLS.parameters(identity: identity) { fp in
            gate.withLock { $0.open && ($0.fingerprintPrefix.map { fp.hex.hasPrefix($0) } ?? true) }
                || store.devices.contains { $0.fingerprint == fp.hex }
        }
        params.allowLocalEndpointReuse = true
        let info = DeviceInfo(id: deviceID, name: deviceName, kind: .mac, fingerprintHex: identity.fingerprintHex)
        for preferred in (port.map { [Optional($0), nil] } ?? [nil]) {
            var attempt: Advertiser?
            do {
                let adv = try Advertiser(parameters: params, info: info, port: preferred.flatMap { NWEndpoint.Port(rawValue: $0) })
                attempt = adv
                advertiser = adv
                let bound = try await adv.start()
                guard gen == listenerGeneration else { adv.stop(); return }
                port = bound
                listenerState = "ready"
                listenerReadySince = Date()
                localNetworkDenied = false
                if lastError?.hasPrefix("listener") == true { lastError = nil }
                log.notice("listening on port \(bound, privacy: .public) as \(self.deviceID, privacy: .public)")
                Task { for await c in adv.connections { self.accept(c) } }
                Task { for await s in adv.states { self.listenerStateChanged(s, generation: gen) } }
                return
            } catch {
                attempt?.stop()
                guard gen == listenerGeneration else { return }
                noteDenial(error)
                fail("listener: \(error)")
                listenerState = "failed: \(error)"
            }
        }
        scheduleRestart(reason: "start failed")
    }

    private func listenerStateChanged(_ state: NWListener.State, generation: Int) {
        guard generation == listenerGeneration else { return }
        log.notice("listener state \(String(describing: state), privacy: .public)")
        switch state {
        case .ready: listenerState = "ready"
        case .waiting(let e): listenerState = "waiting: \(e)"; noteDenial(e)
        case .failed(let e): listenerState = "failed: \(e)"; noteDenial(e); scheduleRestart(reason: "listener failed")
        case .cancelled: listenerState = "cancelled"; scheduleRestart(reason: "listener cancelled")
        default: break
        }
    }

    /// Restart after 1, 2, 4 … 30 s (see `Backoff`); a restart for any other reason supersedes the wait.
    private func scheduleRestart(reason: String) {
        guard !restartPending else { return }
        restartPending = true
        let online = listenerReadySince.map { Date().timeIntervalSince($0) } ?? 0
        listenerReadySince = nil
        let delay = listenerBackoff.next(afterOnline: online), gen = listenerGeneration
        log.notice("listener restart in \(delay, format: .fixed(precision: 1), privacy: .public) s (\(reason, privacy: .public))")
        Task {
            try? await Task.sleep(for: .seconds(delay))
            if gen == listenerGeneration { await startListener(reason: "backoff after \(reason)") }
        }
    }

    private func startPathMonitor() {
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let interfaces = path.availableInterfaces.map(\.name).sorted(), satisfied = path.status == .satisfied
            Task { @MainActor in self?.pathChanged(satisfied: satisfied, interfaces: interfaces) }
        }
        monitor.start(queue: DispatchQueue(label: "orbit.path"))
    }

    /// Network path update. Restarts the listener and advertisement when connectivity is back or the interfaces changed
    /// (the old registration may point at a gone network), or when the listener is not running. Internal to the hub
    /// except for the debug hook that replays an interface change.
    public func pathChanged(satisfied: Bool, interfaces: [String]) {
        let first = lastInterfaces == nil
        let changed = satisfied != lastSatisfied || interfaces != lastInterfaces
        lastSatisfied = satisfied; lastInterfaces = interfaces
        lastPath = "\(satisfied ? "satisfied" : "unsatisfied") [\(interfaces.joined(separator: ","))]"
        log.notice("network path \(self.lastPath, privacy: .public) changed=\(changed, privacy: .public) listener=\(self.listenerState, privacy: .public)")
        let notReady = listenerState != "ready"
        guard satisfied, first ? notReady : (changed || notReady) else { return }
        Task { await startListener(reason: "network path change") }
    }

    // MARK: Pairing

    /// Starts a one-time code (valid 2 minutes). Nil while locked out.
    @discardableResult
    public func beginPairing(target: DiscoveredPeer? = nil) -> String? {
        guard let code = session.start() else { fail("pairing locked out, try again in a minute"); return nil }
        pairingTarget = target
        pairingGate.withLock { $0 = PairingGate(open: true, fingerprintPrefix: target?.fingerprintPrefix) }
        pairingCode = code
        pairingGeneration += 1
        let generation = pairingGeneration, ttl = session.ttl
        Task {
            try? await Task.sleep(for: .seconds(ttl))
            if generation == pairingGeneration { cancelPairing() }
        }
        return code
    }

    public func cancelPairing() {
        session.cancel()
        pairingGate.withLock { $0 = PairingGate() }
        pairingTarget = nil
        pairingCode = nil
    }

    /// Content of the pairing QR code (PROTOCOL.md §3.2).
    public var pairingURI: String? {
        guard let code = pairingCode, let port, let host = Self.localIPv4() else { return nil }
        var c = URLComponents()
        c.scheme = "orbit"; c.host = "pair"
        c.queryItems = [("id", deviceID), ("host", host), ("port", String(port)), ("fp", identity.fingerprintHex), ("code", code)]
            .map { URLQueryItem(name: $0.0, value: $0.1) }
        return c.string
    }

    public func setAutoAccept(id: String, _ value: Bool) {
        try? store.setAutoAccept(id: id, value)
        paired = store.devices
    }

    public func setReceiveAudio(id: String, _ value: Bool) {
        audio.setReceiveAudio(id: id, value)
        paired = store.devices
    }

    public func setReceiveScreen(id: String, _ value: Bool) {
        try? store.setReceiveScreen(id: id, value)
        paired = store.devices
        if !value { screen.teardown(peerID: id, reason: "accept screen turned off") }
    }

    public func setVolume(id: String, _ value: Double) {
        audio.setVolume(id: id, value)
        paired = store.devices
    }

    /// Whether the device said `audio_rx` in its hello, so the Mac may send it audio.
    public func supportsAudioRx(_ id: String) -> Bool { capabilities[id]?.contains("audio_rx") == true }

    /// Starts or stops sending the Mac's audio to an online device that advertises `audio_rx`.
    public func sendMacAudio(id: String, _ on: Bool) {
        guard on else { return tx.stop(peerID: id, reason: "turned off", notify: true) }
        guard let conn = connections[id], supportsAudioRx(id), let peer = store.device(id: id) else { return }
        tx.start(peerID: id, peerName: peer.name, peerHost: conn.remoteHost, owner: conn) { conn.send($0) }
    }

    public func supportsScreenRx(_ id: String) -> Bool { capabilities[id]?.contains("screen_rx") == true }

    public func shareScreen(id: String, source: any ScreenSource, width: Int, height: Int, fps: Int, codec: ScreenCodec) {
        guard let conn = connections[id], supportsScreenRx(id), let peer = store.device(id: id) else { source.stop(); return }
        screenSender.start(peer: peer, via: conn, source: source, width: width, height: height, fps: fps, codec: codec)
    }

    public func unpair(id: String) {
        connections[id]?.send(.unpair)
        try? store.remove(id: id)
        paired = store.devices
        audio.teardown(peerID: id, reason: "unpaired", notify: false)
        tx.stop(peerID: id, reason: "unpaired", notify: false)
        screen.teardown(peerID: id, reason: "unpaired")
        if screenSender.sharing == id { screenSender.stop() }
        // Give the unpair frame a moment to flush before dropping the connection.
        if let c = connections[id] { Task { try? await Task.sleep(for: .milliseconds(200)); c.cancel() } }
    }

    /// Sends files to an online paired device. See `FileSender.send`.
    public func sendFiles(_ urls: [URL], to id: String, progress: Progress) async -> TransferOutcome {
        guard let conn = connections[id] else { return TransferOutcome(error: "device is offline") }
        return await sender.send(urls, to: id, via: conn, progress: progress)
    }

    /// Quick Drop to an online paired device. See `FileSender.drop`.
    public func sendDrop(urls: [URL], text: String? = nil, url: String? = nil, to id: String, progress: Progress) async -> TransferOutcome {
        guard let conn = connections[id] else { return TransferOutcome(error: "device is offline") }
        return await sender.drop(urls: urls, text: text, url: url, to: id, via: conn, progress: progress)
    }

    public func sendDeskInput(_ input: ScreenInput, to id: String, sid: String) {
        guard deskSessions[id] == sid else { return }
        connections[id]?.send(.screenInput(sid: sid, input: input))
    }

    private func endDeskSession(_ id: String) {
        if deskSessions.removeValue(forKey: id) != nil { onDeskSessionEnded?(id) }
    }

    // MARK: Connections

    private func accept(_ nw: NWConnection) {
        let conn = PeerConnection(connection: nw, hello: .hello(
            id: deviceID, name: deviceName, kind: .mac, v: OrbitKit.protocolVersion,
            caps: ["audio_rx", "file", "screen_rx", "screen_tx", "screen_control_rx", "desk_control"],
            model: hardwareModel
        ))
        conn.start()
        Task { await run(conn) }
    }

    private func run(_ conn: PeerConnection) async {
        let state = ConnState()
        // An inbound connection that has not authenticated soon is dropped (pairing mode accepts any certificate).
        Task { try? await Task.sleep(for: .seconds(10)); if state.authenticatedID == nil { conn.cancel() } }

        for await event in conn.events {
            switch event {
            case .ready(let fp): state.peerFP = fp
            case .message(.hello(let id, let name, let kind, _, let caps, _)):
                guard state.peer == nil else { break }
                state.peer = (id, name, kind)
                state.caps = caps
                if let fp = state.peerFP, let known = store.device(id: id), known.fingerprint == fp.hex {
                    state.authenticatedID = id
                    markOnline(id, conn, caps: state.caps)
                } else if !session.isActive() {
                    conn.send(.error(code: "not_paired", msg: "device is not paired"))
                    conn.cancel()
                }
            case .message(.pairProof(let mac)):
                guard session.isActive(), !state.attemptedPairing, let peer = state.peer, let fp = state.peerFP else { break }
                if let target = pairingTarget, target.id != peer.id || !fp.hex.hasPrefix(target.fingerprintPrefix) {
                    conn.send(.error(code: "pair_failed", msg: "a different device was selected"))
                    if state.authenticatedID == nil { conn.cancel() }
                    break
                }
                state.attemptedPairing = true
                let code = session.code
                let outcome = session.verify(peerProofHex: mac, fpMac: identity.fingerprint, fpPeer: fp)
                cancelPairing()
                guard outcome == .ok, let code else {
                    log.notice("pairing failed: \(String(describing: outcome), privacy: .public)")
                    conn.send(.error(code: "pair_failed", msg: "\(outcome)"))
                    conn.cancel()
                    break
                }
                var record = store.device(id: peer.id).flatMap { $0.fingerprint == fp.hex ? $0 : nil }
                    ?? PairedDevice(id: peer.id, name: peer.name, kind: peer.kind, fingerprint: fp.hex)
                record.name = peer.name
                record.kind = peer.kind
                do { try store.upsert(record) } catch {
                    conn.send(.error(code: "pair_failed", msg: "could not save the device"))
                    conn.cancel()
                    break
                }
                paired = store.devices
                log.notice("paired with \(peer.name, privacy: .public) (\(peer.id, privacy: .public))")
                conn.send(.pairProof(mac: PairingProof.mac(code: code, fpMac: identity.fingerprint, fpPeer: fp).hex))
                state.authenticatedID = peer.id
                markOnline(peer.id, conn, caps: state.caps)
            case .message(.unpair):
                if let id = state.authenticatedID {
                    try? store.remove(id: id)
                    paired = store.devices
                    conn.cancel()
                }
            case .message(let m) where m.isFileMessage:
                if let id = state.authenticatedID { receiver.handle(m, peerID: id, via: conn); sender.handle(m) }
            case .message(let m) where m.isAudioMessage:
                if let id = state.authenticatedID {
                    let route = m.audioRoute
                    if route.receiver { audio.handle(m, peerID: id, peerHost: conn.remoteHost, owner: conn) { conn.send($0) } }
                    if route.sender { tx.handle(m, peerID: id) }
                }
            case .message(.deskShare(let sid, let enabled)):
                guard let id = state.authenticatedID, connections[id] === conn,
                      state.caps.contains("desk_control"), UUID(uuidString: sid) != nil else { break }
                if enabled {
                    if let old = deskSessions[id], old != sid { endDeskSession(id) }
                    deskSessions[id] = sid
                } else if deskSessions[id] == sid { endDeskSession(id) }
            case .message(let m) where m.isScreenMessage:
                if let id = state.authenticatedID {
                    screen.handle(m, peerID: id, owner: conn) { conn.send($0) }
                    screenSender.handle(m, via: conn)
                }
            case .message(let other):
                log.debug("unhandled message \(String(describing: other), privacy: .public)")
            case .closed(let reason):
                screenSender.connectionClosed(conn)
                if let id = state.authenticatedID { audio.connectionClosed(peerID: id, owner: conn); tx.connectionClosed(peerID: id, owner: conn); screen.connectionClosed(peerID: id, owner: conn) }
                if let id = state.authenticatedID, connections[id] === conn {
                    connections[id] = nil
                    online.remove(id)
                    endDeskSession(id)
                    capabilities[id] = nil
                    log.notice("offline \(id, privacy: .public): \(reason, privacy: .public)")
                }
            }
        }
    }

    @MainActor private final class ConnState {
        var peerFP: Data?
        var peer: (id: String, name: String, kind: DeviceKind)?
        var authenticatedID: String?
        var caps: [String] = []
        var attemptedPairing = false
    }

    private func markOnline(_ id: String, _ conn: PeerConnection, caps: [String]) {
        if let old = connections[id], old !== conn { endDeskSession(id); old.cancel() }
        connections[id] = conn
        capabilities[id] = caps
        online.insert(id)
        log.notice("online \(id, privacy: .public)")
    }

    private func noteDenial(_ error: Error) {
        if let e = error as? NWError, LocalNetwork.isPolicyDenied(e) { localNetworkDenied = true }
    }

    private func fail(_ message: String) {
        lastError = message
        log.error("\(message, privacy: .public)")
    }

    /// First private-range IPv4 address on an up interface (en0 and friends), for the pairing QR.
    static func localIPv4() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let a = p.pointee
            guard let addr = a.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET), a.ifa_flags & UInt32(IFF_UP | IFF_LOOPBACK) == UInt32(IFF_UP) else { continue }
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: buf)
            if ip.hasPrefix("192.168.") || ip.hasPrefix("10.") || ip.hasPrefix("172.") { return ip }
        }
        return nil
    }
}
