import Foundation

public enum DeskDisplayLayout {
    /// Locates the outer desktop edge at the pointer's height. Shared edges between Mac displays stay local.
    public static func edgeDisplay(at pointer: CGPoint, displays: [CGRect], right: Bool) -> Int? {
        let candidates = displays.indices.filter { i in
            let bounds = displays[i]
            return bounds.width > 0 && pointer.y >= bounds.minY && pointer.y < bounds.maxY
        }
        guard let index = candidates.max(by: { left, other in
            let a = displays[left], b = displays[other]
            return right ? a.maxX < b.maxX : a.minX > b.minX
        }) else { return nil }
        let bounds = displays[index]
        let edge = right ? bounds.maxX - 1 : bounds.minX
        return abs(pointer.x - edge) <= 5 ? index : nil
    }
}
