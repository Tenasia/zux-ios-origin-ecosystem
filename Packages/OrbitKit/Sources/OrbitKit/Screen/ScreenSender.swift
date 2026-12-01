import CoreVideo
import Foundation
import Network
import Observation
import os

@MainActor public protocol ScreenSource: AnyObject {
    func start(frame: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void,
               ended: @escaping @Sendable (String) -> Void) async throws
    func stop()
}

/// One outgoing share. Starts capture after the paired receiver has accepted and the data connection is pinned.
@MainActor @Observable public final class ScreenSender {
    public private(set) var sharing: String?
    public private(set) var streaming = false
    public private(set) var lastError: String?
    private let identity: Identity
    private var session: Session?

    @MainActor private final class Session {
        let sid = UUID().uuidString.lowercased()
        let peerID: String
        let connection: PeerConnection
        let source: any ScreenSource
        let reply = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingOldest(1))
        var encoder: ScreenEncoder?
        var writer: ScreenStreamWriter?
        var task: Task<Void, Never>?
        var accepted = false

        init(peerID: String, connection: PeerConnection, source: any ScreenSource) {
            self.peerID = peerID
            self.connection = connection
            self.source = source
        }
    }

    public init(identity: Identity) { self.identity = identity }

    public func start(peer: PairedDevice, via connection: PeerConnection, source: any ScreenSource,
                      width: Int, height: Int, fps: Int, codec: ScreenCodec) {
        stop()
        lastError = nil
        guard let host = connection.remoteHost else { lastError = "Device address is unavailable"; source.stop(); return }
        if let invalid = ScreenFraming.validate(codec: codec.rawValue, w: width, h: height, fps: fps) {
            lastError = invalid
            source.stop()
            return
        }

        let s = Session(peerID: peer.id, connection: connection, source: source)
        session = s
        sharing = peer.id
        connection.send(.screenOffer(sid: s.sid, codec: codec.rawValue, w: width, h: height, fps: fps))
        s.task = Task { [weak self, weak s] in
            guard let self, let s else { return }
            do {
                try await run(s, host: host, pin: peer.fingerprint, width: width, height: height, fps: fps, codec: codec)
            } catch {
                if session === s { end(notify: true, error: error.localizedDescription) }
            }
        }
    }

    func handle(_ message: Message, via connection: PeerConnection) {
        guard let s = session, s.connection === connection else { return }
        switch message {
        case let .screenAccept(sid, port) where sid == s.sid && !s.accepted:
            s.accepted = true
            if (1...65535).contains(port) { s.reply.continuation.yield(port); s.reply.continuation.finish() }
            else { end(notify: true, error: "Device sent an invalid screen port") }
        case let .screenStop(sid) where sid == s.sid:
            end(notify: false, error: s.accepted ? nil : "Device declined screen sharing")
        case let .keyframeReq(sid) where sid == s.sid:
            s.encoder?.requestKeyframe()
        default: break
        }
    }

    func connectionClosed(_ connection: PeerConnection) {
        if session?.connection === connection { end(notify: false, error: "Device disconnected") }
    }

    public func stop() { end(notify: true, error: nil) }

    private func end(notify: Bool, error: String?) {
        guard let s = session else { return }
        session = nil
        sharing = nil
        streaming = false
        lastError = error
        if notify { s.connection.send(.screenStop(sid: s.sid)) }
        s.reply.continuation.finish()
        s.task?.cancel()
        s.writer?.close()
        s.source.stop()
    }

    private func run(_ s: Session, host: NWEndpoint.Host, pin: String, width: Int, height: Int,
                     fps: Int, codec: ScreenCodec) async throws {
        let reply = s.reply.stream
        guard let port = await withTimeout(15, { await reply.first(where: { _ in true }) }) ?? nil else {
            throw ShareError.failed("Device did not answer the screen offer")
        }
        try Task.checkCancellation()
        let writer = try ScreenStreamWriter(host: host, port: UInt16(port), identity: identity, pinnedHex: pin)
        s.writer = writer
        defer { writer.close() }
        try await writer.start()
        try Task.checkCancellation()

        // Drop whole access units on backpressure. Once a reference frame is lost, wait for a fresh keyframe.
        let (units, queue) = AsyncStream<[ScreenFrame]>.makeStream(bufferingPolicy: .bufferingOldest(3))
        let needsKeyframe = OSAllocatedUnfairLock(initialState: false)
        let encoder = try ScreenEncoder(width: width, height: height, fps: fps, codec: codec, onFrames: { unit in
            needsKeyframe.withLock { lost in
                let key = unit.last?.type == .keyframe
                guard !lost || key else { return }
                if case .dropped = queue.yield(unit) { lost = true }
                else if key { lost = false }
            }
        })
        s.encoder = encoder
        defer { queue.finish() }
        try await s.source.start(frame: { pixels, pts in
            if needsKeyframe.withLock({ $0 }) { encoder.requestKeyframe() }
            encoder.encode(pixels, ptsUs: pts)
        }, ended: { [weak self, weak s] reason in
            Task { @MainActor in
                if let self, let s, self.session === s { self.end(notify: true, error: reason) }
            }
        })
        try Task.checkCancellation()
        streaming = true

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for await unit in units {
                    for frame in unit { try await writer.send(frame) }
                }
            }
            group.addTask { await writer.waitForClose() }
            defer { writer.close(); group.cancelAll() }
            try await group.next()
        }
        try Task.checkCancellation()
        throw ShareError.failed("Device closed the screen stream")
    }

    private enum ShareError: LocalizedError {
        case failed(String)
        var errorDescription: String? { if case let .failed(reason) = self { return reason }; return nil }
    }
}
