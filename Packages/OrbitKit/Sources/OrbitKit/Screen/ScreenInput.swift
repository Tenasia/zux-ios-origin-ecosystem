/// Input coordinates are relative to the controlled display, from its upper left, in 0...10_000.
public struct ScreenInput: Codable, Sendable, Equatable {
    public enum Action: String, Codable, Sendable { case tap, hold, swipe, back, home, recents, text, delete, move, leave }
    public let action: Action
    public let x: Int?, y: Int?, endX: Int?, endY: Int?
    public let text: String?

    public init(_ action: Action, x: Int? = nil, y: Int? = nil, endX: Int? = nil, endY: Int? = nil, text: String? = nil) {
        self.action = action
        self.x = x
        self.y = y
        self.endX = endX
        self.endY = endY
        self.text = text
    }
}
