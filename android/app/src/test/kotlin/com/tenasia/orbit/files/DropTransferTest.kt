package com.tenasia.orbit.files

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import orbit.protocol.Message
import orbit.protocol.OfferedFile
import java.io.ByteArrayOutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class DropTransferTest {
    @Test
    fun oneOfferTransfersThreeFilesAndSanitizesTheDestination() = runBlocking(Dispatchers.IO) {
        val files = listOf(
            "one.jpg" to byteArrayOf(31, 32),
            "../../escape\\two.jpg" to ByteArray(CHUNK + 9) { it.toByte() },
            "three.jpg" to byteArrayOf(),
        )
        val sinks = mutableListOf<MemorySink>()
        val sender = DropSender(responseTimeoutMs = 5000)
        val connection = Any()
        val received = CompletableDeferred<ReceiveOutcome>()
        val receiver = DropReceiver(
            this, peerName = { "Mac" }, listen = { LoopbackListener() },
            newSink = { MemorySink().also(sinks::add) },
            events = object : ReceiverEvents {
                override fun began(drop: IncomingDrop, progress: Progress) = Unit
                override fun ended(drop: IncomingDrop, outcome: ReceiveOutcome) {
                    received.complete(outcome)
                }
            },
            idleMs = 5000,
        )

        var offers = 0
        val progress = Progress()
        val outcome = withTimeout(5000) {
            sender.drop(
                connection,
                send = { offer ->
                    offers++
                    receiver.handle(offer, "paired") { sender.handle(connection, it) }
                },
                connect = { port -> SocketDuplex(Socket(InetAddress.getLoopbackAddress(), port)) },
                sources = files.map { (name, data) -> Source(name, data.size.toLong(), data::inputStream) },
                text = null, url = null, progress = progress,
            )
        }

        assertTrue(outcome.ok, outcome.error)
        assertEquals(1, offers)
        assertEquals(files.sumOf { it.second.size.toLong() }, progress.done.get())
        assertEquals(listOf("one.jpg", "two.jpg", "three.jpg"), received.await().files.map(FileResult::name))
        files.zip(sinks).forEach { (file, sink) -> assertContentEquals(file.second, sink.bytes.toByteArray()) }
    }

    @Test
    fun hashMismatchDiscardsOnlyTheCorruptFile() {
        val first = byteArrayOf(10)
        val second = byteArrayOf(20, 30)
        val offered = listOf(
            OfferedFile("a", "a", 1, "0".repeat(64)),
            OfferedFile("b", "b", 2, Hashing.sha256(second.inputStream())),
        )
        val wire = ByteArrayOutputStream()
        StreamSender.send(wire, listOf(OutFile("a", 1, first::inputStream), OutFile("b", 2, second::inputStream)), Progress())
        val stream = object : Duplex {
            override val input = wire.toByteArray().inputStream()
            override val output get() = error("read-only stream")
            override fun setTimeout(ms: Int) = Unit
            override fun close() = Unit
        }
        val sinks = mutableListOf<MemorySink>()
        val results = StreamReceiver.receive(stream, offered, { MemorySink().also(sinks::add) }, Progress())

        assertEquals(listOf(false, true), results.map(FileResult::ok))
        assertTrue(sinks[0].aborted)
        assertFalse(sinks[1].aborted)
        assertContentEquals(second, sinks[1].bytes.toByteArray())
    }

    @Test
    fun textUsesTheControlChannelAndIgnoresRepliesFromAnotherConnection() = runBlocking {
        val sender = DropSender()
        val connection = Any()
        val payload = "  hello Orbit\n"
        val received = CompletableDeferred<String?>()
        val receiver = DropReceiver(
            this, peerName = { "Mac" }, listen = { error("text needs no listener") },
            newSink = { error("text needs no sink") },
            events = object : ReceiverEvents {
                override fun began(drop: IncomingDrop, progress: Progress) = error("text needs no transfer")
                override fun ended(drop: IncomingDrop, outcome: ReceiveOutcome) {
                    received.complete(drop.text)
                }
            },
        )

        val shared = Share.classify(payload)
        val outcome = withTimeout(5000) {
            sender.drop(
                connection,
                send = { message ->
                    val offer = message as Message.DropOffer
                    sender.handle(Any(), Message.DropDecline(offer.did))
                    receiver.handle(offer, "paired") { sender.handle(connection, it) }
                },
                connect = { error("text needs no socket") },
                sources = emptyList(), text = shared.first, url = shared.second, progress = Progress(),
            )
        }

        assertTrue(outcome.ok)
        assertEquals(payload, received.await())
    }

    @Test
    fun cancelBeforeTheSocketIsReadyStillClosesIt() {
        val progress = Progress()
        progress.cancel()
        var closed = false
        progress.onCancel { closed = true }

        assertTrue(closed)
    }

    private class LoopbackListener : StreamListener {
        private val server = ServerSocket(0, 1, InetAddress.getLoopbackAddress())
        override val port get() = server.localPort
        override fun accept(timeoutMs: Int): Duplex {
            server.soTimeout = timeoutMs
            return SocketDuplex(server.accept())
        }
        override fun close() = server.close()
    }

    private class MemorySink : FileSink {
        val bytes = ByteArrayOutputStream()
        var aborted = false
            private set
        override fun write(buf: ByteArray, off: Int, len: Int) = bytes.write(buf, off, len)
        override fun finish(sanitizedName: String) = sanitizedName
        override fun abort() { aborted = true }
    }
}
