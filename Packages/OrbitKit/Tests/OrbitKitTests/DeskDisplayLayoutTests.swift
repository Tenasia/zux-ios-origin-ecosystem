import Foundation
import Testing
@testable import OrbitKit

struct DeskDisplayLayoutTests {
    @Test func usesOuterEdgeAcrossStaggeredDisplays() {
        let displays = [CGRect(x: 0, y: 0, width: 1710, height: 1107),
                        CGRect(x: 1710, y: -93, width: 1920, height: 1200)]
        #expect(DeskDisplayLayout.edgeDisplay(at: CGPoint(x: 1709, y: 350), displays: displays, right: true) == nil)
        #expect(DeskDisplayLayout.edgeDisplay(at: CGPoint(x: 3629, y: 350), displays: displays, right: true) == 1)
        #expect(DeskDisplayLayout.edgeDisplay(at: CGPoint(x: 0, y: 350), displays: displays, right: false) == 0)
        #expect(DeskDisplayLayout.edgeDisplay(at: CGPoint(x: 1710, y: -40), displays: displays, right: false) == 1)
    }
}
