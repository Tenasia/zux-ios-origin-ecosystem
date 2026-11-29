package orbit.protocol

import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue

class FrameTest {
    @Test fun roundTrip() {
        val payload = "hello".toByteArray()
        val framed = Frame.encode(payload)
        assertContentEquals(byteArrayOf(0, 0, 0, 5) + payload, framed)
        assertContentEquals(payload, FrameDecoder().append(framed).single())
    }

    @Test fun splitAcrossThreeReads() {
        val payload = "split me".toByteArray()
        val framed = Frame.encode(payload)
        val d = FrameDecoder()
        assertTrue(d.append(framed.copyOfRange(0, 2)).isEmpty())
        assertTrue(d.append(framed.copyOfRange(2, 5)).isEmpty())
        assertContentEquals(payload, d.append(framed.copyOfRange(5, framed.size)).single())
    }

    @Test fun splitAtEveryByte() {
        val a = "a".toByteArray(); val b = ByteArray(300) { it.toByte() }; val empty = ByteArray(0)
        val bytes = Frame.encode(a) + Frame.encode(b) + Frame.encode(empty)
        val d = FrameDecoder(); val got = mutableListOf<ByteArray>()
        for (x in bytes) got += d.append(byteArrayOf(x))
        assertEquals(3, got.size)
        assertContentEquals(a, got[0]); assertContentEquals(b, got[1]); assertContentEquals(empty, got[2])
        // and a split at each single position
        for (cut in 1 until bytes.size) {
            val dd = FrameDecoder()
            val out = dd.append(bytes.copyOfRange(0, cut)) + dd.append(bytes.copyOfRange(cut, bytes.size))
            assertEquals(3, out.size, "cut $cut")
        }
    }

    @Test fun multipleFramesInOneRead() {
        val a = "a".toByteArray(); val b = "bb".toByteArray()
        val out = FrameDecoder().append(Frame.encode(a) + Frame.encode(b))
        assertEquals(2, out.size)
        assertContentEquals(a, out[0]); assertContentEquals(b, out[1])
    }

    @Test fun oversizeRejected() {
        assertFailsWith<FrameOversizeException> { Frame.encode(ByteArray(Frame.MAX_LENGTH + 1)) }
        val e = assertFailsWith<FrameOversizeException> { FrameDecoder().append(byteArrayOf(0, 0x10, 0, 1)) } // 1 MiB + 1
        assertEquals((1 shl 20) + 1, e.length)
        assertTrue(FrameDecoder().append(byteArrayOf(0, 0x10, 0, 0)).isEmpty()) // exactly 1 MiB: body pending
        assertEquals(Frame.MAX_LENGTH + 4, Frame.encode(ByteArray(Frame.MAX_LENGTH)).size)
    }

    @Test fun hugeLengthWithHighBitIsOversizeNotNegative() {
        assertFailsWith<FrameOversizeException> { FrameDecoder().append(byteArrayOf(0xFF.toByte(), 0xFF.toByte(), 0xFF.toByte(), 0xFF.toByte())) }
    }
}
