import Foundation
import Testing
@testable import OrbitKit

struct ScreenInputTests {
    @Test func inputAndConsentRoundTrip() throws {
        let swipe = Message.screenInput(sid: "sid", input: ScreenInput(.swipe, x: 0, y: 5000, endX: 10000, endY: 3000))
        let typing = Message.screenInput(sid: "sid", input: ScreenInput(.text, text: "hé🙂"))
        let enabled = Message.screenControl(sid: "sid", enabled: true)
        let desk = Message.deskShare(sid: "test", enabled: true)
        let move = Message.screenInput(sid: "test", input: ScreenInput(.move, x: 0, y: 10_000))
        let leave = Message.screenInput(sid: "test", input: ScreenInput(.leave))
        for message in [swipe, typing, enabled, desk, move, leave] {
            let encoded = try JSONEncoder().encode(message)
            #expect(try JSONDecoder().decode(Message.self, from: encoded) == message)
        }
    }
}
