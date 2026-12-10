package com.tenasia.orbit.files

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import orbit.protocol.FileName
import orbit.protocol.Frame
import orbit.protocol.OfferedFile
import orbit.protocol.toHex
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.Socket
import java.net.SocketTimeoutException
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicLong

const val CHUNK = 1 shl 20

open class TransferException(msg: String) : IOException(msg)
class HashMismatch : TransferException("SHA-256 mismatch")
class TooLong : TransferException("more bytes than announced")

/** Byte counter plus cancel flag shared between the transfer and the UI. [onCancel] closes whatever is blocking. */
class Progress {
    val total = AtomicLong()
    val done = AtomicLong()
    @Volatile var cancelled = false
        private set
    private var close: (() -> Unit)? = null

    @Synchronized
    fun onCancel(action: () -> Unit) {
        if (cancelled) action() else close = action
    }

    @Synchronized
    fun cancel() {
        cancelled = true
        close?.invoke()
        close = null
    }
}

data class FileResult(val fid: String, val name: String, val ok: Boolean, val location: String? = null, val error: String? = null)

/** A connected stream to the peer's one-shot file listener (or from it). */
interface Duplex {
    val input: InputStream
    val output: OutputStream
    fun setTimeout(ms: Int)
    fun close()
}

class SocketDuplex(private val socket: Socket) : Duplex {
    override val input: InputStream get() = socket.getInputStream()
    override val output: OutputStream get() = socket.getOutputStream()
    override fun setTimeout(ms: Int) { socket.soTimeout = ms }
    override fun close() { runCatching { socket.close() } }
}

/** One-shot listener for the stream a sender connects to. */
interface StreamListener {
    val port: Int
    /** The sender's connection, or null if none arrived in time. */
    fun accept(timeoutMs: Int): Duplex?
    fun close()
}

/** Where incoming bytes go. [finish] moves the partial to its final, collision-free name and returns the location. */
interface FileSink {
    fun write(buf: ByteArray, off: Int, len: Int)
    fun finish(sanitizedName: String): String
    fun abort()
}

/**
 * One incoming file: bytes go to the sink (a hidden `.orbitpart`) while SHA-256 is computed incrementally.
 * [finish] renames it to its sanitized name only if the byte count and hash match exactly.
 */
class IncomingFile(private val sink: FileSink, private val size: Long, sha256: String) {
    private val md = MessageDigest.getInstance("SHA-256")
    private val expected = sha256.lowercase()
    var received = 0L
        private set

    fun write(buf: ByteArray, off: Int, len: Int) {
        if (received + len > size) throw TooLong()
        sink.write(buf, off, len); md.update(buf, off, len); received += len
    }

    /** On any throw the caller must [abort]. */
    fun finish(rawName: String): String {
        if (received != size) throw TransferException(if (received < size) "fewer bytes than announced" else "more bytes than announced")
        if (md.digest().toHex() != expected) throw HashMismatch()
        return sink.finish(FileName.sanitize(rawName))
    }

    fun abort() = sink.abort()
}

object Hashing {
    fun sha256(input: InputStream, onBytes: (Int) -> Unit = {}): String {
        val md = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(CHUNK)
        while (true) { val n = input.read(buf); if (n < 0) break; md.update(buf, 0, n); onBytes(n) }
        return md.digest().toHex()
    }
}

/** Receiver side of a file stream (PROTOCOL.md §5): `[u32 len][{"fid"}]` + `size` raw bytes per expected file, in offer order. */
object StreamReceiver {
    /** One result per expected file. A hash mismatch fails only that file; any other failure fails it and everything after it. */
    fun receive(d: Duplex, expected: List<OfferedFile>, newSink: () -> FileSink, progress: Progress): List<FileResult> {
        val results = ArrayList<FileResult>()
        try {
            val input = d.input
            val buf = ByteArray(CHUNK)
            for ((i, o) in expected.withIndex()) {
                if (progress.cancelled) throw TransferException("cancelled")
                val len = readFully(input, 4).fold(0) { a, b -> a shl 8 or (b.toInt() and 0xFF) }
                if (len !in 1..4096) throw TransferException("protocol violation: bad header length")
                val fid = runCatching { Json.parseToJsonElement(readFully(input, len).toString(Charsets.UTF_8)).jsonObject["fid"]?.jsonPrimitive?.contentOrNull }.getOrNull()
                if (fid != o.fid) throw TransferException("protocol violation: unexpected file id")
                val file = IncomingFile(newSink(), o.size, o.sha256)
                try {
                    var left = o.size
                    while (left > 0) {
                        val n = input.read(buf, 0, minOf(left, buf.size.toLong()).toInt())
                        if (n < 0) throw TransferException("stream ended early")
                        file.write(buf, 0, n); left -= n; progress.done.addAndGet(n.toLong())
                    }
                    if (i == expected.lastIndex) { // data still arriving after the last announced byte: the sender lied about the size
                        d.setTimeout(150)
                        val extra = try { input.read() >= 0 } catch (e: SocketTimeoutException) { false } catch (e: IOException) { false }
                        if (extra) throw TooLong()
                    }
                    if (progress.cancelled) throw TransferException("cancelled")
                    results += FileResult(o.fid, FileName.sanitize(o.name), true, location = file.finish(o.name))
                } catch (e: HashMismatch) {
                    file.abort(); results += FileResult(o.fid, o.name, false, error = e.message)
                } catch (e: Throwable) { file.abort(); throw e }
            }
        } catch (e: Exception) {
            val why = if (progress.cancelled) "cancelled" else e.message ?: e.toString()
            results += expected.drop(results.size).map { FileResult(it.fid, it.name, false, error = why) }
        }
        return results
    }

    private fun readFully(input: InputStream, n: Int): ByteArray {
        val b = ByteArray(n); var o = 0
        while (o < n) { val r = input.read(b, o, n - o); if (r < 0) throw TransferException("stream ended early"); o += r }
        return b
    }
}

class OutFile(val fid: String, val size: Long, val open: () -> InputStream)

/** Sender side: writes `[u32 len][{"fid"}]` + exactly `size` bytes per file, back to back. */
object StreamSender {
    fun send(out: OutputStream, files: List<OutFile>, progress: Progress) {
        for (f in files) {
            out.write(Frame.encode(buildJsonObject { put("fid", f.fid) }.toString().toByteArray()))
            f.open().use { input ->
                val buf = ByteArray(CHUNK)
                var left = f.size
                while (left > 0) {
                    if (progress.cancelled) throw TransferException("cancelled")
                    val n = input.read(buf, 0, minOf(left, buf.size.toLong()).toInt())
                    if (n < 0) throw TransferException("fewer bytes than announced")
                    out.write(buf, 0, n); left -= n; progress.done.addAndGet(n.toLong())
                }
            }
        }
        out.flush()
    }
}
