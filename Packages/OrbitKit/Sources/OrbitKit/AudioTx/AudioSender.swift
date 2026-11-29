import CryptoKit
import Foundation
import Network
import Observation
import os

extension Message {
    /// Which audio role handles a control message. Both directions share the three messages, so `audio_offer` can only be
    /// the other side wanting to send to us, `audio_accept` only the answer to our offer, and `audio_stop` can be either
    /// (each role ignores a `sid` it does not own).
    var audioRoute: (receiver: Bool, sender: Bool) {
        switch self {
        case .audioOffer: (true, false)
        case .audioAccept: (false, true)
        case .audioStop: (true, true)
        default: (false, false)
        }
    }
}

/// Sending side of Mac-to-device audio (PROTOCOL.md §3 and §4). Per device: `audio_offer` out, `audio_accept` in (the device
/// picks port, key and salt), then 10 ms packets to the device's control-connection host. One capture feeds every device.
@MainActor @Observable
public final class AudioSender {
    public enum Status: String, Sendable { case notAsked, granted, denied, unavailable }

    /// Devices with an offer out or a stream running (what the toggle shows).
    public private(set) var sending: Set<String> = []
    public private(set) var status: Status = .notAsked
    public private(set) var lastError: String?
    public private(set) var mode: TapMode
    /// Called when `status` changes (the app persists it: macOS cannot be asked whether the permission is granted).
    @ObservationIgnored public var onStatusChange: ((Status) -> Void)?
    @ObservationIgnored private let makeSource: @Sendable () -> any CaptureSource
    @ObservationIgnored private let offerTimeout: TimeInterval
    @ObservationIgnored private var source: (any CaptureSource)?
    @ObservationIgnored private var sessions: [String: Session] = [:]
    @ObservationIgnored private let fanout = Fanout()
    @ObservationIgnored private let log = Logger(subsystem: "com.tenasia.orbit", category: "audio-tx")

    public init(mode: TapMode = .mirror, offerTimeout: TimeInterval = 10, makeSource: @escaping @Sendable () -> any CaptureSource) {
        self.mode = mode; self.offerTimeout = offerTimeout; self.makeSource = makeSource
    }

    private final class Session {
        let sid = UUID().uuidString.lowercased(), peerID: String, name: String, host: NWEndpoint.Host, owner: ObjectIdentifier
        let send: @Sendable (Message) -> Void
        var timeout: Task<Void, Never>?
        var live = false
        init(peerID: String, name: String, host: NWEndpoint.Host, owner: ObjectIdentifier, send: @escaping @Sendable (Message) -> Void) {
            self.peerID = peerID; self.name = name; self.host = host; self.owner = owner; self.send = send
        }
    }

    /// Fan-out of one capture to many devices. Called from the capture's converter thread; targets change on the main actor.
    final class Fanout: @unchecked Sendable {
        final class Target: @unchecked Sendable {
            let id: String, connection: NWConnection, key: SymmetricKey, salt: Data
            var counter: UInt32 = 0 // touched only by `deliver`, which runs on one thread
            init(id: String, connection: NWConnection, key: SymmetricKey, salt: Data) { self.id = id; self.connection = connection; self.key = key; self.salt = salt }
        }
        private let targets = OSAllocatedUnfairLock(initialState: [String: Target]())
        var count: Int { targets.withLock { $0.count } }
        func add(_ t: Target) { targets.withLock { $0[t.id]?.connection.cancel(); $0[t.id] = t } }
        @discardableResult func remove(_ id: String) -> Bool { targets.withLock { $0.removeValue(forKey: id) }.map { $0.connection.cancel(); return true } ?? false }
        func removeAll() { targets.withLock { $0.values.forEach { $0.connection.cancel() }; $0.removeAll() } }

        /// One 10 ms block to every target. Each target counts from 0, so `ts` always starts at 0 for the receiver.
        func deliver(_ block: Data) {
            for t in targets.withLock({ Array($0.values) }) {
                guard let datagram = try? AudioPacket(seq: t.counter, ts: t.counter &* UInt32(AudioPacket.framesPerPacket), payload: block).seal(key: t.key, salt: t.salt) else { continue }
                t.counter &+= 1
                t.connection.send(content: datagram, completion: .idempotent)
            }
        }
    }

    // MARK: Control

    /// Sends the offer. The stream starts when the device accepts.
    public func start(peerID: String, peerName: String, peerHost: NWEndpoint.Host?, owner: AnyObject, send: @escaping @Sendable (Message) -> Void) {
        guard let peerHost else { return fail(peerID, "\(peerName): unknown address") }
        stop(peerID: peerID, reason: "restarted", notify: true)
        let s = Session(peerID: peerID, name: peerName, host: peerHost, owner: ObjectIdentifier(owner), send: send)
        sessions[peerID] = s
        sending.insert(peerID)
        s.timeout = Task { [weak self, offerTimeout] in
            try? await Task.sleep(for: .seconds(offerTimeout))
            if !Task.isCancelled { self?.stop(peerID: peerID, reason: "no answer to the offer", notify: true) }
        }
        log.notice("offering Mac audio to \(peerName, privacy: .public)")
        send(.audioOffer(sid: s.sid, rate: 48000, ch: 2, fmt: "s16le", frameMs: 10))
    }

    /// `audio_accept` and `audio_stop` from the device.
    public func handle(_ message: Message, peerID: String) {
        guard let s = sessions[peerID] else { return }
        switch message {
        case let .audioStop(sid) where sid == s.sid:
            stop(peerID: peerID, reason: "stopped by device", notify: false)
        case let .audioAccept(sid, port, key, salt) where sid == s.sid && !s.live:
            guard let k = Data(base64Encoded: key), k.count == 32, let sl = Data(base64Encoded: salt), sl.count == 4,
                  let p = NWEndpoint.Port(rawValue: UInt16(truncatingIfNeeded: port)), port > 0, port <= 65535 else {
                log.error("bad audio_accept from \(s.name, privacy: .public)")
                return stop(peerID: peerID, reason: "bad audio_accept", notify: true)
            }
            s.timeout?.cancel()
            let connection = NWConnection(host: s.host, port: p, using: .udp)
            connection.start(queue: DispatchQueue(label: "orbit.audio.tx.\(peerID)"))
            fanout.add(Fanout.Target(id: peerID, connection: connection, key: SymmetricKey(data: k), salt: sl))
            s.live = true
            log.notice("streaming to \(s.name, privacy: .public): udp port \(port)")
            if source == nil { startCapture() }
        default: break
        }
    }

    public func stop(peerID: String, reason: String, notify: Bool) {
        guard let s = sessions.removeValue(forKey: peerID) else { return }
        s.timeout?.cancel()
        fanout.remove(peerID)
        sending.remove(peerID)
        if notify { s.send(.audioStop(sid: s.sid)) }
        log.notice("stopped sending to \(s.name, privacy: .public) (\(reason, privacy: .public))")
        if fanout.count == 0 && !sessions.values.contains(where: \.live) { stopCapture() }
    }

    public func stopAll(reason: String, notify: Bool = true) {
        for id in Array(sessions.keys) { stop(peerID: id, reason: reason, notify: notify) }
        stopCapture()
    }

    /// The device's control connection ended.
    public func connectionClosed(peerID: String, owner: AnyObject) {
        if sessions[peerID]?.owner == ObjectIdentifier(owner) { stop(peerID: peerID, reason: "control connection closed", notify: false) }
    }

    /// A mode change while sending restarts the tap (the mute behaviour is fixed when the tap is created).
    public func setMode(_ new: TapMode) {
        guard new != mode else { return }
        mode = new
        guard source != nil else { return }
        log.notice("mode changed to \(new.rawValue, privacy: .public); restarting the tap")
        stopCapture()
        startCapture()
    }

    // MARK: Capture

    private func startCapture() {
        let source = makeSource()
        let fanout = fanout
        do {
            try source.start(mode: mode, deliver: { fanout.deliver($0) }, onEvent: { [weak self] event in
                Task { @MainActor in self?.captureEvent(event, from: source) }
            })
            self.source = source
        } catch {
            source.stop()
            captureFailed(error as? TapFailure ?? .unavailable("\(error)"))
        }
    }

    private func stopCapture() {
        source?.stop()
        source = nil
    }

    private func captureEvent(_ event: CaptureEvent, from s: any CaptureSource) {
        guard source === s else { return } // a restarted or stopped tap
        switch event {
        case .signal: setStatus(.granted)
        case .failure(let f): captureFailed(f)
        }
    }

    /// Tap failure: every stream ends and the devices are told.
    private func captureFailed(_ failure: TapFailure) {
        log.error("capture failed: \(failure.text, privacy: .public)")
        lastError = failure.text
        setStatus(failure == .permissionDenied ? .denied : .unavailable)
        stopAll(reason: "capture failed")
    }

    private func fail(_ peerID: String, _ text: String) { lastError = text; log.error("\(text, privacy: .public)") }

    private func setStatus(_ s: Status) {
        guard s != status else { return }
        status = s
        onStatusChange?(s)
    }

    /// Restores the last known status at launch (it is only ever inferred from tap attempts).
    public func restore(status s: Status) { status = s }
}
