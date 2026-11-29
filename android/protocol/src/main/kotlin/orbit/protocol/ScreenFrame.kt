package orbit.protocol

enum class ScreenFrameType(val wire: Int) {
    CONFIG(0), KEYFRAME(1), FRAME(2);
    companion object { fun fromWire(b: Int) = entries.firstOrNull { it.wire == b } }
}

/** One unit of the screen stream (PROTOCOL.md §6). [payload] is Annex-B. */
class ScreenFrame(val type: ScreenFrameType, val ptsUs: Long, val payload: ByteArray) {
    override fun equals(other: Any?) = other is ScreenFrame && type == other.type && ptsUs == other.ptsUs && payload.contentEquals(other.payload)
    override fun hashCode() = (type.hashCode() * 31 + ptsUs.hashCode()) * 31 + payload.contentHashCode()
    override fun toString() = "ScreenFrame($type, pts=$ptsUs, ${payload.size} B)"
}

sealed class ScreenFrameException(msg: String) : Exception(msg) {
    class Oversize(val length: Int) : ScreenFrameException("screen frame length $length")
    class TooShort(val length: Int) : ScreenFrameException("screen frame length $length")
    class BadType(val type: Int) : ScreenFrameException("screen frame type $type")
}

/** `[u32 BE len][u8 type][u64 BE pts_us][payload]`, where `len` counts everything after itself (9 + payload), at most 8 MiB. */
object ScreenFraming {
    const val MAX_LENGTH = 8 shl 20
    const val HEADER_LENGTH = 9

    /** [ScreenFrame.ptsUs] is an unsigned 64-bit value carried in a Long. */
    fun encode(f: ScreenFrame): ByteArray {
        val out = ByteArray(13 + f.payload.size)
        Frame.putU32(out, 0, HEADER_LENGTH + f.payload.size)
        out[4] = f.type.wire.toByte()
        for (i in 0 until 8) out[5 + i] = (f.ptsUs ushr (56 - 8 * i)).toByte()
        f.payload.copyInto(out, 13)
        return out
    }

    /** Checks a screen offer: H.264 only for now, at most 4096 x 4096 and 120 fps. Null when valid, else a reason. */
    fun validate(codec: String, w: Int, h: Int, fps: Int): String? = when {
        codec != "h264" -> "unsupported codec $codec"
        w !in 16..4096 || h !in 16..4096 -> "bad size ${w}x$h"
        fps !in 1..120 -> "bad fps $fps"
        else -> null
    }
}

/** Accumulates bytes from arbitrary read boundaries and yields complete frames. */
class ScreenFrameParser {
    private var buf = ByteArray(8192)
    private var start = 0
    private var end = 0

    /** Throws as soon as a header is invalid (oversize, shorter than the 9 header bytes, unknown type); the caller must then close. */
    fun append(data: ByteArray, offset: Int = 0, length: Int = data.size - offset): List<ScreenFrame> {
        if (end + length > buf.size) {
            buf.copyInto(buf, 0, start, end); end -= start; start = 0
            if (end + length > buf.size) buf = buf.copyOf(maxOf(buf.size * 2, end + length))
        }
        data.copyInto(buf, end, offset, offset + length); end += length
        val frames = ArrayList<ScreenFrame>()
        while (end - start >= 4) {
            val len = Frame.u32(buf, start)
            if (len < 0 || len > ScreenFraming.MAX_LENGTH) throw ScreenFrameException.Oversize(len)
            if (len < ScreenFraming.HEADER_LENGTH) throw ScreenFrameException.TooShort(len)
            if (end - start < 5) break
            val type = ScreenFrameType.fromWire(buf[start + 4].toInt() and 0xFF) ?: throw ScreenFrameException.BadType(buf[start + 4].toInt() and 0xFF)
            if (end - start < 4 + len) break
            var pts = 0L
            for (i in 5 until 13) pts = pts shl 8 or (buf[start + i].toLong() and 0xFF)
            frames += ScreenFrame(type, pts, buf.copyOfRange(start + 13, start + 4 + len))
            start += 4 + len
        }
        if (start == end) { start = 0; end = 0 }
        return frames
    }
}

/** Annex-B (start-code) and AVCC (length-prefixed) conversions for H.264. */
object AnnexB {
    private val START_CODE = byteArrayOf(0, 0, 0, 1)

    /** NAL units without their start codes. */
    fun nalUnits(b: ByteArray): List<ByteArray> {
        val starts = ArrayList<IntArray>() // (start code index, NAL index)
        var i = 0
        while (i + 3 <= b.size) {
            if (b[i].toInt() == 0 && b[i + 1].toInt() == 0 && b[i + 2].toInt() == 1) { starts += intArrayOf(i, i + 3); i += 3 } else i++
        }
        val out = ArrayList<ByteArray>()
        for ((k, s) in starts.withIndex()) {
            var e = if (k + 1 < starts.size) starts[k + 1][0] else b.size
            while (e > s[1] && b[e - 1].toInt() == 0) e-- // the zero of a 4-byte start code
            if (e > s[1]) out += b.copyOfRange(s[1], e)
        }
        return out
    }

    fun avcc(nals: List<ByteArray>): ByteArray {
        val out = java.io.ByteArrayOutputStream()
        val len = ByteArray(4)
        for (n in nals) { Frame.putU32(len, 0, n.size); out.write(len); out.write(n) }
        return out.toByteArray()
    }

    fun annexB(fromAvcc: ByteArray): ByteArray {
        val out = java.io.ByteArrayOutputStream()
        var at = 0
        while (fromAvcc.size - at >= 4) {
            val n = Frame.u32(fromAvcc, at)
            if (n < 0 || at + 4 + n > fromAvcc.size) break
            out.write(START_CODE); out.write(fromAvcc, at + 4, n)
            at += 4 + n
        }
        return out.toByteArray()
    }

    fun annexB(nals: List<ByteArray>): ByteArray {
        val out = java.io.ByteArrayOutputStream()
        for (n in nals) { out.write(START_CODE); out.write(n) }
        return out.toByteArray()
    }

    /** H.264 NAL unit type (low 5 bits of the first byte). */
    fun nalType(nal: ByteArray): Int = nal[0].toInt() and 0x1F
    const val SPS = 7
    const val PPS = 8
    const val IDR = 5
}
