import Foundation

/// State of one Quick Drop batch, on either side. A pure value type: the caller supplies the clock, so the 60 s offer
/// timeout is testable. Transitions that are not allowed from the current state are ignored (they return false).
public struct DropSession: Sendable {
    public enum State: Equatable, Sendable {
        case offered, accepted(port: Int), transferring
        /// Per-file results; some may be `ok == false` (partial failure).
        case done([DropResult])
        case declined, timedOut, failed(String)
    }

    public enum Invalid: Error, Equatable {
        case empty, badItem, textTooLarge, urlTooLarge, urlNotAllowed
    }

    public static let offerTimeout: TimeInterval = 60
    /// Limit for `text` and `url` payloads, which ride inline in the control message.
    public static let maxInlineBytes = 64 * 1024

    public let did: String
    public let deadline: Date
    public private(set) var state = State.offered

    public init(did: String, now: Date, timeout: TimeInterval = DropSession.offerTimeout) {
        self.did = did
        deadline = now.addingTimeInterval(timeout)
    }

    public var isTerminal: Bool {
        switch state {
        case .done, .declined, .timedOut, .failed: true
        default: false
        }
    }

    /// Files that did not arrive intact (empty unless the state is `.done`).
    public var failedFiles: [String] {
        if case .done(let results) = state { results.filter { !$0.ok }.map(\.fid) } else { [] }
    }

    /// An unanswered offer expires at its deadline.
    public mutating func tick(now: Date) {
        if state == .offered, now >= deadline { state = .timedOut }
    }

    public mutating func timeOut() { if state == .offered { state = .timedOut } }

    /// False if the offer already expired, was declined, or is not pending.
    @discardableResult
    public mutating func accept(port: Int, now: Date) -> Bool {
        tick(now: now)
        guard state == .offered else { return false }
        state = .accepted(port: port)
        return true
    }

    @discardableResult
    public mutating func decline() -> Bool {
        guard state == .offered else { return false }
        state = .declined
        return true
    }

    @discardableResult
    public mutating func begin() -> Bool {
        guard case .accepted = state else { return false }
        state = .transferring
        return true
    }

    @discardableResult
    public mutating func finish(_ results: [DropResult]) -> Bool {
        switch state {
        case .accepted, .transferring: state = .done(results); return true
        default: return false
        }
    }

    public mutating func fail(_ reason: String) { if !isTerminal { state = .failed(reason) } }

    // MARK: Payload validation (trust boundary: receivers run this on every offer)

    public static func checkInlineSize(text: String?, url: String?) throws {
        if let text, text.utf8.count > maxInlineBytes { throw Invalid.textTooLarge }
        if let url, url.utf8.count > maxInlineBytes { throw Invalid.urlTooLarge }
    }

    public static func validate(items: [OfferedFile], text: String?, url: String?) throws {
        guard !items.isEmpty || text != nil || url != nil else { throw Invalid.empty }
        try checkInlineSize(text: text, url: url)
        if let url, safeURL(url) == nil { throw Invalid.urlNotAllowed }
        guard items.allSatisfy({ $0.size >= 0 && $0.kind == "file" && Data(hex: $0.sha256)?.count == 32 }) else { throw Invalid.badItem }
    }

    /// Only `http` and `https` URLs with a host may ever be opened.
    public static func safeURL(_ string: String) -> URL? {
        guard let url = URL(string: string), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }
}
