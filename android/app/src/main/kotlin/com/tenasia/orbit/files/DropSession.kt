package com.tenasia.orbit.files

import orbit.protocol.DropResult
import orbit.protocol.OfferedFile
import orbit.protocol.hexToBytes
import java.net.URI

class InvalidDrop(val reason: String) : Exception(reason)

/**
 * State of one Quick Drop batch, on either side (port of OrbitKit `DropSession`). The caller supplies the clock (ms) so the
 * 60 s offer timeout is testable. Transitions not allowed from the current state are ignored and return false.
 */
class DropSession(val did: String, now: Long, timeoutMs: Long = OFFER_TIMEOUT_MS) {
    sealed interface State {
        data object Offered : State
        data class Accepted(val port: Int) : State
        data object Transferring : State
        data class Done(val results: List<DropResult>) : State
        data object Declined : State
        data object TimedOut : State
        data class Failed(val reason: String) : State
    }

    val deadline = now + timeoutMs
    var state: State = State.Offered
        private set

    val isTerminal get() = state is State.Done || state is State.Declined || state is State.TimedOut || state is State.Failed

    fun tick(now: Long) { if (state == State.Offered && now >= deadline) state = State.TimedOut }
    fun timeOut() { if (state == State.Offered) state = State.TimedOut }

    fun accept(port: Int, now: Long): Boolean {
        tick(now)
        if (state != State.Offered) return false
        state = State.Accepted(port); return true
    }

    fun decline(): Boolean { if (state != State.Offered) return false; state = State.Declined; return true }
    fun begin(): Boolean { if (state !is State.Accepted) return false; state = State.Transferring; return true }
    fun finish(results: List<DropResult>): Boolean {
        if (state !is State.Accepted && state != State.Transferring) return false
        state = State.Done(results); return true
    }
    fun fail(reason: String) { if (!isTerminal) state = State.Failed(reason) }

    companion object {
        const val OFFER_TIMEOUT_MS = 60_000L
        /** Limit for `text` and `url`, which ride inline in the control message. */
        const val MAX_INLINE_BYTES = 64 * 1024

        fun checkInlineSize(text: String?, url: String?) {
            if (text != null && text.toByteArray().size > MAX_INLINE_BYTES) throw InvalidDrop("text too large")
            if (url != null && url.toByteArray().size > MAX_INLINE_BYTES) throw InvalidDrop("url too large")
        }

        /** Trust boundary: every incoming offer goes through this. */
        fun validate(items: List<OfferedFile>, text: String?, url: String?) {
            if (items.isEmpty() && text == null && url == null) throw InvalidDrop("empty")
            checkInlineSize(text, url)
            if (url != null && safeUrl(url) == null) throw InvalidDrop("url not allowed")
            if (!items.all { it.size >= 0 && it.kind == "file" && it.sha256.hexToBytes()?.size == 32 }) throw InvalidDrop("bad item")
        }

        /** Only `http` and `https` URLs with a host may ever be opened. */
        fun safeUrl(s: String): String? = try {
            val u = URI(s)
            if (u.scheme?.lowercase() in setOf("http", "https") && !u.host.isNullOrEmpty()) s else null
        } catch (e: Exception) { null }
    }
}
