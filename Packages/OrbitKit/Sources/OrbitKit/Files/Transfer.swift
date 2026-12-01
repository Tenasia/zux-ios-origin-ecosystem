import Foundation

public enum TransferDirection: Sendable { case incoming, outgoing }

/// A running transfer, for UI. `progress` is the overall `Progress` (one child per file); `progress.cancel()` aborts it.
public struct Transfer: Identifiable, @unchecked Sendable { // Progress is thread-safe
    public let id: String
    public let direction: TransferDirection
    public let peerName: String
    public let title: String
    public let progress: Progress
}

/// What an incoming offer is asking for, after the peer has been identified as paired.
public struct IncomingDrop: Sendable, Equatable {
    public let id: String, peerID: String, peerName: String
    public let items: [OfferedFile]
    /// Inline payloads of a Quick Drop (already validated: at most 64 KiB, `url` is http or https).
    public var text: String?, url: String?

    public var title: String {
        switch items.count {
        case 0: text != nil ? "Text" : "Link"
        case 1: FileName.sanitize(items[0].name)
        default: "\(items.count) files"
        }
    }
}

public enum DropDecision: Sendable, Equatable {
    /// Accepted by the per-device setting, without asking.
    case autoAccept
    /// Accepted by the user.
    case accept
    case acceptAndOpen
    case decline
    public var accepted: Bool { self != .decline }
}

public struct TransferOutcome: Sendable, Equatable {
    public var files: [FileResult] = []
    public var declined = false
    public var error: String?
    public var decision: DropDecision?
    /// Inline payloads of an accepted drop; the app applies them (clipboard, browser).
    public var text: String?, url: String?
    public var ok: Bool { !declined && error == nil && files.allSatisfy(\.ok) }
}

/// The app's side of transfers: decides on offers and observes progress.
@MainActor public protocol TransferDelegate: AnyObject, Sendable {
    func decide(_ drop: IncomingDrop) async -> DropDecision
    func transferBegan(_ transfer: Transfer)
    func transferEnded(_ transfer: Transfer, _ outcome: TransferOutcome)
}

public enum TransferSettings {
    public static let destinationKey = "orbit.destination"

    /// `~/Downloads/Orbit` unless overridden in UserDefaults.
    public static func destination(defaults: UserDefaults = .standard, fallback: URL? = nil) -> URL {
        defaults.string(forKey: destinationKey).map { URL(filePath: ($0 as NSString).expandingTildeInPath) }
            ?? fallback ?? URL.downloadsDirectory.appending(path: "Orbit")
    }
}
