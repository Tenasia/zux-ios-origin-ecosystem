package orbit.protocol

class FrameOversizeException(val length: Int) : Exception("frame length $length exceeds ${Frame.MAX_LENGTH}")

/** Control-channel framing: `[u32 big-endian length][payload]`, payload at most 1 MiB. */
object Frame {
    const val MAX_LENGTH = 1 shl 20

    fun encode(payload: ByteArray): ByteArray {
        if (payload.size > MAX_LENGTH) throw FrameOversizeException(payload.size)
        val out = ByteArray(4 + payload.size)
        putU32(out, 0, payload.size)
        payload.copyInto(out, 4)
        return out
    }

    internal fun putU32(b: ByteArray, at: Int, v: Int) {
        b[at] = (v ushr 24).toByte(); b[at + 1] = (v ushr 16).toByte(); b[at + 2] = (v ushr 8).toByte(); b[at + 3] = v.toByte()
    }

    /** Big-endian u32 as an Int; values above Int.MAX_VALUE come out negative, which callers reject as oversize. */
    internal fun u32(b: ByteArray, at: Int): Int =
        (b[at].toInt() and 0xFF shl 24) or (b[at + 1].toInt() and 0xFF shl 16) or (b[at + 2].toInt() and 0xFF shl 8) or (b[at + 3].toInt() and 0xFF)
}

/** Accumulates bytes from arbitrary read boundaries and yields complete payloads. */
class FrameDecoder {
    private var buf = ByteArray(4096)
    private var start = 0
    private var end = 0

    /** Throws [FrameOversizeException] as soon as a header announces more than [Frame.MAX_LENGTH]; the caller must then close. */
    fun append(data: ByteArray, offset: Int = 0, length: Int = data.size - offset): List<ByteArray> {
        if (end + length > buf.size) { // compact, then grow
            buf.copyInto(buf, 0, start, end); end -= start; start = 0
            if (end + length > buf.size) buf = buf.copyOf(maxOf(buf.size * 2, end + length))
        }
        data.copyInto(buf, end, offset, offset + length); end += length
        val frames = ArrayList<ByteArray>()
        while (end - start >= 4) {
            val len = Frame.u32(buf, start)
            if (len < 0 || len > Frame.MAX_LENGTH) throw FrameOversizeException(len)
            if (end - start < 4 + len) break
            frames += buf.copyOfRange(start + 4, start + 4 + len)
            start += 4 + len
        }
        if (start == end) { start = 0; end = 0 }
        return frames
    }
}
