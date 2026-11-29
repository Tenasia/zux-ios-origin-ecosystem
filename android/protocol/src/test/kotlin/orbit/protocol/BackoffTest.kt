package orbit.protocol

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

class BackoffTest {
    @Test fun sequenceWithoutJitterAndCap() {
        val b = Backoff()
        // random 0.5 is the middle of the jitter range: exactly the base step
        assertEquals(listOf(1.0, 2.0, 4.0, 8.0, 16.0, 30.0, 30.0, 30.0, 30.0), (0 until 9).map { b.next(random = 0.5) })
    }

    @Test fun jitterStaysWithinBoundsAndCap() {
        repeat(500) {
            val b = Backoff()
            for (base in Backoff.STEPS.toList() + listOf(30.0, 30.0)) {
                val d = b.next()
                assertTrue(d >= base * 0.8 - 1e-9 && d <= minOf(30.0, base * 1.2) + 1e-9, "$d for $base")
            }
        }
        val b = Backoff()
        assertEquals(0.8, b.next(random = 0.0), 1e-12)
        repeat(5) { b.next(random = 1.0) }
        assertEquals(30.0, b.next(random = 1.0))
    }

    @Test fun resetsOnlyAfterEnoughOnlineTime() {
        val b = Backoff()
        repeat(4) { b.next(random = 0.5) }
        assertEquals(16.0, b.next(afterOnline = 29.0, random = 0.5)) // short stay: keeps growing
        assertEquals(1.0, b.next(afterOnline = 30.0, random = 0.5))  // 30 s online: starts over
        b.reset()
        assertEquals(0, b.attempt)
    }
}
