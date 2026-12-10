package orbit.protocol

import kotlin.test.Test
import kotlin.test.assertEquals

class ScreenInputTest {
    @Test fun inputAndConsentRoundTrip() {
        val swipe = Message.ScreenInput("sid", "swipe", 0, 5000, 10000, 3000)
        assertEquals(swipe, Message.decode(swipe.jsonBytes()))
        val text = Message.ScreenInput("sid", "text", text = "hé🙂")
        assertEquals(text, Message.decode(text.jsonBytes()))
        val control = Message.ScreenControl("sid", true)
        assertEquals(control, Message.decode(control.jsonBytes()))
        val desk = Message.DeskShare("test", true)
        val move = Message.ScreenInput("test", "move", 0, 10_000)
        val leave = Message.ScreenInput("test", "leave")
        for (message in listOf(desk, move, leave)) {
            assertEquals(message, Message.decode(message.jsonBytes()))
        }
    }
}
