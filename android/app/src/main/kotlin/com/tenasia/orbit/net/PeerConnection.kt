package com.tenasia.orbit.net

import android.os.SystemClock
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import orbit.protocol.FrameDecoder
import orbit.protocol.Message
import java.util.concurrent.atomic.AtomicBoolean

/** A framed, ping-supervised control connection over an established TLS link (PROTOCOL.md §3). Ping/pong never reach [run]'s callback. */
class PeerConnection(private val link: TlsLink, private val clock: () -> Long = SystemClock::elapsedRealtime) {
    private val out = Channel<ByteArray>(Channel.UNLIMITED)
    @Volatile var capabilities: List<String> = emptyList()
        internal set
    val peerFp: ByteArray get() = link.peerFp
    /** The Mac's address; file streams connect (or listen for connections) from this host (PROTOCOL.md §5). */
    val remoteHost: java.net.InetAddress get() = link.socket.inetAddress

    fun send(m: Message) { out.trySend(m.framed()) }
    fun close() { runCatching { link.socket.close() } }

    /**
     * Sends [initial] in order, then pumps messages into [onMessage] (called on an IO thread) until the connection ends.
     * Pings every 5 s; 15 s of silence, or no hello from the peer within 10 s, ends it. Returns why it ended.
     */
    suspend fun run(initial: List<Message>, onMessage: (Message) -> Unit): String = coroutineScope {
        val liveness = Liveness(15_000, clock)
        val ended = CompletableDeferred<String>()
        val helloSeen = AtomicBoolean(false)
        val startedAt = clock()
        initial.forEach(::send)
        val reader = launch(Dispatchers.IO) {
            try {
                val decoder = FrameDecoder()
                val buf = ByteArray(16 * 1024)
                val input = link.socket.getInputStream()
                while (true) {
                    val n = input.read(buf)
                    if (n < 0) { ended.complete("peer closed"); return@launch }
                    liveness.touch()
                    for (frame in decoder.append(buf, 0, n)) {
                        val m = runCatching { Message.decode(frame) }.getOrNull() ?: continue // malformed: ignore
                        when (m) {
                            is Message.Ping -> send(Message.Pong(m.ts))
                            is Message.Pong, Message.Unknown -> {}
                            else -> { if (m is Message.Hello) helloSeen.set(true); onMessage(m) }
                        }
                    }
                }
            } catch (e: Exception) { ended.complete("read: ${e.message}") }
        }
        val writer = launch(Dispatchers.IO) {
            try {
                val output = link.socket.getOutputStream()
                for (bytes in out) { output.write(bytes); output.flush() }
            } catch (e: Exception) { ended.complete("write: ${e.message}") }
        }
        val pinger = launch {
            while (true) {
                delay(5_000)
                if (liveness.timedOut()) { ended.complete("ping timeout"); break }
                if (!helloSeen.get() && clock() - startedAt > 10_000) { ended.complete("no hello"); break }
                send(Message.Ping(System.currentTimeMillis()))
            }
        }
        try { ended.await() } finally { close(); out.close(); reader.cancel(); writer.cancel(); pinger.cancel() }
    }
}
