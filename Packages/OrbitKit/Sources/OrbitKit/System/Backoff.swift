import Foundation

/// Reconnect delays: 1, 2, 4, 8, 16, then 30 s, each with ±20% jitter and never above 30 s. PROTOCOL.md "Reconnecting".
public struct Backoff: Sendable {
    public static let steps: [TimeInterval] = [1, 2, 4, 8, 16, 30]
    public static let maxDelay: TimeInterval = 30
    public static let jitter = 0.2
    /// Being online this long forgets earlier failures.
    public static let resetAfterOnline: TimeInterval = 30

    public private(set) var attempt = 0

    public init() {}

    /// The delay before the next attempt. Pass how long the last connection stayed online (0 if it never came up).
    /// `random` is in 0..<1 (injectable for tests).
    public mutating func next(afterOnline online: TimeInterval = 0, random: Double = .random(in: 0..<1)) -> TimeInterval {
        if online >= Self.resetAfterOnline { attempt = 0 }
        let base = Self.steps[min(attempt, Self.steps.count - 1)]
        attempt += 1
        return min(Self.maxDelay, base * (1 - Self.jitter + 2 * Self.jitter * random))
    }

    public mutating func reset() { attempt = 0 }
}
