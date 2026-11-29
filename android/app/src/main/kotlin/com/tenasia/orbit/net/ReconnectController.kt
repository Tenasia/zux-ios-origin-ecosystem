package com.tenasia.orbit.net

import orbit.protocol.Backoff
import kotlin.random.Random

enum class EndReason { Closed, ConnectFailed, PinMismatch, Unpaired }

sealed interface Decision {
    data class Retry(val delaySec: Double) : Decision
    data class Stop(val reason: EndReason) : Decision
}

/** PROTOCOL.md "Reconnecting": backoff via [Backoff], stop for good on unpair / pin mismatch, skip the wait when the Mac reappears in NSD. */
class ReconnectController(private val backoff: Backoff = Backoff(), private val random: () -> Double = { Random.nextDouble() }) {
    private var sawAbsent = false

    /** A connection attempt ended. [onlineSeconds] is how long it stayed up (0 if it never did). */
    fun onAttemptEnded(onlineSeconds: Double, reason: EndReason, macPresent: Boolean): Decision {
        if (reason == EndReason.PinMismatch || reason == EndReason.Unpaired) return Decision.Stop(reason)
        sawAbsent = !macPresent
        return Decision.Retry(backoff.next(onlineSeconds, random()))
    }

    /** Feed the Mac's NSD presence while waiting; true means stop waiting and reconnect now (it vanished and came back). */
    fun onPresence(present: Boolean): Boolean {
        if (!present) { sawAbsent = true; return false }
        return sawAbsent
    }
}

/** Any received frame counts as liveness; [timeoutMs] of silence (3 ping intervals) means the peer is gone. */
class Liveness(private val timeoutMs: Long = 15_000, private val now: () -> Long) {
    private var last = now()
    fun touch() { last = now() }
    fun timedOut() = now() - last > timeoutMs
}
