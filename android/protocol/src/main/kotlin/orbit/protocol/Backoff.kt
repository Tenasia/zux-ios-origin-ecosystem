package orbit.protocol

import kotlin.random.Random

/** Reconnect delays: 1, 2, 4, 8, 16, then 30 s, each with ±20% jitter and never above 30 s. PROTOCOL.md "Reconnecting". */
class Backoff {
    companion object {
        val STEPS = doubleArrayOf(1.0, 2.0, 4.0, 8.0, 16.0, 30.0)
        const val MAX_DELAY = 30.0
        const val JITTER = 0.2
        /** Being online this long forgets earlier failures. */
        const val RESET_AFTER_ONLINE = 30.0
    }

    var attempt = 0
        private set

    /**
     * The delay in seconds before the next attempt. Pass how long the last connection stayed online (0 if it never came up).
     * [random] is in 0 until 1 (injectable for tests).
     */
    fun next(afterOnline: Double = 0.0, random: Double = Random.nextDouble()): Double {
        if (afterOnline >= RESET_AFTER_ONLINE) attempt = 0
        val base = STEPS[minOf(attempt, STEPS.size - 1)]
        attempt++
        return minOf(MAX_DELAY, base * (1 - JITTER + 2 * JITTER * random))
    }

    fun reset() { attempt = 0 }
}
