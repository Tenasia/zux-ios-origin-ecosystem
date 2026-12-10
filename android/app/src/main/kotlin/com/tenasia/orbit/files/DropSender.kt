package com.tenasia.orbit.files

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import orbit.protocol.DropResult
import orbit.protocol.Message
import orbit.protocol.OfferedFile
import java.io.InputStream
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

/** A file to send: its announced name, size, and a way to open it (called twice: once to hash, once to send). */
class Source(val name: String, val size: Long, val open: () -> InputStream)

data class SendOutcome(val files: List<FileResult> = emptyList(), val declined: Boolean = false, val error: String? = null) {
    val ok get() = !declined && error == null && files.all { it.ok }
}

/**
 * Quick Drop sender (PROTOCOL.md §3.1): one `drop_offer` for the whole batch, then the files back to back on one stream.
 * Answers (`drop_accept` / `drop_decline` / `drop_done`) must be fed to [handle].
 */
class DropSender(private val offerTimeoutMs: Long = DropSession.OFFER_TIMEOUT_MS + 5_000, private val responseTimeoutMs: Long = 60_000) {
    private val waiters = ConcurrentHashMap<Pair<Any, String>, Channel<Message>>()

    fun handle(connection: Any, m: Message) {
        val id = when (m) { is Message.DropAccept -> m.did; is Message.DropDecline -> m.did; is Message.DropDone -> m.did; else -> return }
        waiters[connection to id]?.trySend(m)
    }

    /** [onPhase] gets "Preparing" (hashing), "Waiting" (for the person on the Mac), "Sending", "Finishing". Cancel via [progress]. */
    suspend fun drop(
        connection: Any, send: (Message) -> Unit, connect: suspend (port: Int) -> Duplex,
        sources: List<Source>, text: String?, url: String?, progress: Progress, onPhase: (String) -> Unit = {},
    ): SendOutcome {
        try {
            DropSession.checkInlineSize(text, url)
            if (sources.isEmpty() && text == null && url == null) throw InvalidDrop("nothing to send")
            if (url != null && DropSession.safeUrl(url) == null) throw InvalidDrop("only http and https links can be sent")
        } catch (e: InvalidDrop) { return SendOutcome(error = e.reason) }
        progress.total.set(sources.sumOf { it.size })
        onPhase("Preparing")
        val items = try {
            withContext(Dispatchers.IO) {
                sources.map { source ->
                    val hash = source.open().use { input ->
                        Hashing.sha256(input) {
                            if (progress.cancelled) throw CancellationException("cancelled")
                        }
                    }
                    OfferedFile(UUID.randomUUID().toString(), source.name, source.size, hash)
                }
            }
        } catch (e: CancellationException) { throw e } catch (e: Exception) { return SendOutcome(error = "cannot read file: ${e.message}") }
        val did = UUID.randomUUID().toString()
        val session = DropSession(did, System.currentTimeMillis())
        val answers = Channel<Message>(2)
        val key = connection to did
        waiters[key] = answers
        fun fail(why: String): SendOutcome {
            session.fail(why)
            return SendOutcome(items.map { FileResult(it.fid, it.name, false, error = why) }, error = if (progress.cancelled) "cancelled" else why)
        }
        try {
            send(Message.DropOffer(did, items, text, url))
            onPhase("Waiting")
            when (val a = withTimeoutOrNull(offerTimeoutMs) { answers.receive() }) {
                is Message.DropDecline -> { session.decline(); return SendOutcome(declined = true) }
                is Message.DropAccept -> {
                    if (!session.accept(a.port, System.currentTimeMillis())) return fail("offer expired")
                    if (items.isNotEmpty()) {
                        if (a.port !in 1..65535) return fail("invalid file stream port")
                        onPhase("Sending")
                        val d = try { connect(a.port) } catch (e: CancellationException) { throw e } catch (e: Exception) { return fail("cannot connect to receiver: ${e.message}") }
                        progress.onCancel(d::close)
                        try {
                            session.begin()
                            val out = sources.zip(items) { s, i -> OutFile(i.fid, i.size, s.open) }
                            withContext(Dispatchers.IO) { StreamSender.send(d.output, out, progress) }
                            onPhase("Finishing")
                            return finished(withTimeoutOrNull(responseTimeoutMs) { answers.receive() }, session, items, ::fail)
                        } catch (e: CancellationException) { throw e } catch (e: Exception) { return fail(e.message ?: e.toString()) }
                        finally { d.close() } // only after the receiver confirmed (or we gave up): closing earlier can discard unread bytes
                    }
                    return finished(withTimeoutOrNull(responseTimeoutMs) { answers.receive() }, session, items, ::fail)
                }
                else -> return fail("no answer from receiver")
            }
        } finally { waiters.remove(key); answers.close() }
    }

    private fun finished(m: Message?, session: DropSession, items: List<OfferedFile>, fail: (String) -> SendOutcome): SendOutcome {
        if (m !is Message.DropDone) return fail("no confirmation from receiver")
        session.finish(m.results)
        val ok = m.results.associate { it.fid to it.ok }
        return SendOutcome(items.map { FileResult(it.fid, it.name, ok[it.fid] == true, error = if (ok[it.fid] == true) null else "failed on the receiver") })
    }
}
