package com.tenasia.orbit.net

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class ReconnectControllerTest {
    private fun ctl() = ReconnectController(random = { 0.5 }) // factor 1.0, so delays are exact
    private fun retry(d: Decision) = (d as Decision.Retry).delaySec

    @Test fun delaysFollowBackoffSchedule() {
        val c = ctl()
        val delays = (1..8).map { retry(c.onAttemptEnded(0.0, EndReason.ConnectFailed, true)) }
        assertEquals(listOf(1.0, 2.0, 4.0, 8.0, 16.0, 30.0, 30.0, 30.0), delays)
    }

    @Test fun staysOnlineLongEnoughResetsSequence() {
        val c = ctl()
        repeat(3) { c.onAttemptEnded(0.0, EndReason.Closed, true) }
        assertEquals(1.0, retry(c.onAttemptEnded(31.0, EndReason.Closed, true)))
    }

    @Test fun droppingSoonerKeepsCountingUp() {
        val c = ctl()
        c.onAttemptEnded(0.0, EndReason.Closed, true)
        assertEquals(2.0, retry(c.onAttemptEnded(5.0, EndReason.Closed, true)))
    }

    @Test fun unpairAndPinMismatchStopForGood() {
        assertEquals(Decision.Stop(EndReason.PinMismatch), ctl().onAttemptEnded(0.0, EndReason.PinMismatch, true))
        assertEquals(Decision.Stop(EndReason.Unpaired), ctl().onAttemptEnded(100.0, EndReason.Unpaired, true))
    }

    @Test fun presentAllAlongNeverSkipsTheWait() {
        val c = ctl()
        c.onAttemptEnded(0.0, EndReason.Closed, macPresent = true)
        assertFalse(c.onPresence(true))
    }

    @Test fun vanishAndReappearSkipsTheWait() {
        val c = ctl()
        c.onAttemptEnded(0.0, EndReason.Closed, macPresent = true)
        assertFalse(c.onPresence(false))
        assertTrue(c.onPresence(true))
    }

    @Test fun alreadyAbsentAtDisconnectThenReappearsSkips() {
        val c = ctl()
        c.onAttemptEnded(0.0, EndReason.Closed, macPresent = false)
        assertTrue(c.onPresence(true))
    }

    @Test fun livenessTimesOutAfterFifteenSeconds() {
        var now = 0L
        val l = Liveness(15_000) { now }
        now = 15_000; assertFalse(l.timedOut())
        now = 15_001; assertTrue(l.timedOut())
        l.touch(); assertFalse(l.timedOut())
    }
}
