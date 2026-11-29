import Foundation
import Network

/// Device side of a screen stream: connects to the Mac's one-shot listener (pinned, mutual TLS) and writes §6 frames.
/// Used by `orbit-sim screen`; Phase 7 (Mac to tablet) reuses the framing.
public final class ScreenStreamWriter: Sendable {
    private let stream: ByteStream

    public init(host: NWEndpoint.Host, port: UInt16, identity: Identity, pinnedHex: String) throws {
        guard let p = NWEndpoint.Port(rawValue: port), port != 0, let pinned = Data(hex: pinnedHex) else { throw TransferError.protocolViolation("bad port") }
        stream = ByteStream(NWConnection(host: host, port: p, using: TLS.parameters(identity: identity) { $0 == pinned }))
    }

    public func start() async throws { try await stream.start() }
    /// Returns once the OS has taken the bytes (backpressure).
    public func send(_ frame: ScreenFrame) async throws { try await stream.write(ScreenFraming.encode(frame)) }
    /// Writes raw bytes (tests and the sim's corruption switch).
    public func sendRaw(_ data: Data) async throws { try await stream.write(data) }
    public func close() { stream.connection.cancel() }
}
