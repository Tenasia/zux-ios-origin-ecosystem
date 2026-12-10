package com.tenasia.orbit.files

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import orbit.protocol.DropResult
import java.util.UUID
import orbit.protocol.Message
import orbit.protocol.OfferedFile

/** What an incoming offer is asking for, after the peer was identified as paired. `text` and `url` are already validated. */
data class IncomingDrop(val peerName: String, val items: List<OfferedFile>, val text: String?, val url: String?) {
    val transferId = UUID.randomUUID().toString()
    val title get() = when (items.size) { 0 -> if (text != null) "Text" else "Link"; 1 -> orbit.protocol.FileName.sanitize(items[0].name); else -> "${items.size} files" }
}

data class ReceiveOutcome(val files: List<FileResult> = emptyList(), val declined: Boolean = false, val error: String? = null)

interface ReceiverEvents {
    /** The file stream is about to open (not called for text/link-only drops). */
    fun began(drop: IncomingDrop, progress: Progress)
    /** Terminal. For an accepted drop, `text` and `url` are the inline payloads for the app to apply. */
    fun ended(drop: IncomingDrop, outcome: ReceiveOutcome)
}

/**
 * Answers incoming `drop_offer` / `file_offer` from paired peers: validates, decides, opens a one-shot listener, streams into sinks
 * and reports over the control channel. The caller has already authenticated the peer; [peerName] yields its name if it is still paired.
 */
class DropReceiver(
    private val scope: CoroutineScope,
    private val peerName: (String) -> String?,
    private val listen: suspend (peerId: String) -> StreamListener,
    private val newSink: () -> FileSink,
    private val events: ReceiverEvents,
    private val decide: suspend (IncomingDrop) -> Boolean = { true },
    private val idleMs: Int = 60_000,
) {
    private class Replies(val accept: (Int) -> Message, val decline: (String) -> Message, val done: (List<FileResult>) -> Message)

    fun handle(m: Message, peerId: String, send: (Message) -> Unit) {
        when (m) {
            is Message.FileOffer -> {
                val r = Replies({ Message.FileAccept(m.fid, it) }, { Message.FileReject(m.fid, it) }, { Message.FileDone(m.fid, it.all(FileResult::ok)) })
                scope.launch { process(m.fid, listOf(OfferedFile(m.fid, m.name, m.size, m.sha256)), null, null, peerId, r, send) }
            }
            is Message.DropOffer -> {
                val r = Replies({ Message.DropAccept(m.did, it) }, { Message.DropDecline(m.did) }, { rs -> Message.DropDone(m.did, rs.map { DropResult(it.fid, it.ok) }) })
                scope.launch { process(m.did, m.items, m.text, m.url, peerId, r, send) }
            }
            else -> {}
        }
    }

    private suspend fun process(id: String, items: List<OfferedFile>, text: String?, url: String?, peerId: String, r: Replies, send: (Message) -> Unit) {
        val name = peerName(peerId) ?: return send(r.decline("not_paired"))
        val drop = IncomingDrop(name, items, text, url)
        try { DropSession.validate(items, text, url) } catch (e: InvalidDrop) {
            send(Message.Error("bad_offer", e.reason)); return send(r.decline("bad_offer"))
        }
        val session = DropSession(id, System.currentTimeMillis())
        val accepted = decide(drop)
        if (!accepted || !session.accept(0, System.currentTimeMillis())) {
            session.decline(); send(r.decline("declined")); return events.ended(drop, ReceiveOutcome(declined = true))
        }
        if (items.isEmpty()) { // text/link only: nothing to stream
            send(r.accept(0))
            try {
                events.ended(drop, ReceiveOutcome())
            } finally {
                send(r.done(emptyList()))
            }
            return
        }
        val listener = try {
            listen(peerId)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            send(r.decline("internal_error"))
            return events.ended(drop, ReceiveOutcome(error = e.message ?: "cannot open file listener"))
        }
        val progress = Progress().also { it.total.set(items.sumOf { item -> item.size }) }
        progress.onCancel(listener::close)
        session.begin()
        val results = try {
            events.began(drop, progress)
            send(r.accept(listener.port))
            withContext(Dispatchers.IO) {
                val stream = listener.accept(idleMs) ?: throw TransferException("no connection from sender")
                listener.close()
                progress.onCancel(stream::close)
                try {
                    stream.setTimeout(idleMs)
                    StreamReceiver.receive(stream, items, newSink, progress)
                } finally {
                    stream.close()
                }
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            val error = e.message ?: "file stream failed"
            items.map { FileResult(it.fid, it.name, false, error = error) }
        } finally {
            listener.close()
        }
        session.finish(results.map { DropResult(it.fid, it.ok) })
        try {
            events.ended(drop, ReceiveOutcome(files = results, error = if (progress.cancelled) "cancelled" else null))
        } finally {
            send(r.done(results))
        }
    }
}
