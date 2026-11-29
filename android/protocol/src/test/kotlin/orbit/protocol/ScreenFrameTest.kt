package orbit.protocol

import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class ScreenFrameTest {
    private fun frame(type: ScreenFrameType = ScreenFrameType.FRAME, pts: Long = 1, size: Int = 10) =
        ScreenFrame(type, pts, ByteArray(size) { (it and 0xFF).toByte() })

    @Test fun roundTripAndTwoFramesInOneRead() {
        val a = frame(ScreenFrameType.KEYFRAME, 5); val b = frame(ScreenFrameType.FRAME, 6, 0)
        assertEquals(listOf(a, b), ScreenFrameParser().append(ScreenFraming.encode(a) + ScreenFraming.encode(b)))
    }

    @Test fun splitAtEveryByte() {
        val a = frame(ScreenFrameType.CONFIG, 0xFFFF_FFFF_FFFFL); val b = frame(ScreenFrameType.KEYFRAME, 2, 300)
        val bytes = ScreenFraming.encode(a) + ScreenFraming.encode(b)
        val p = ScreenFrameParser(); val got = ArrayList<ScreenFrame>()
        for (x in bytes) got += p.append(byteArrayOf(x))
        assertEquals(listOf(a, b), got)
    }

    @Test fun highBitPtsSurvives() {
        val f = ScreenFrame(ScreenFrameType.FRAME, -2L, byteArrayOf(1)) // 0xFFFFFFFFFFFFFFFE
        assertEquals(f, ScreenFrameParser().append(ScreenFraming.encode(f)).single())
    }

    @Test fun oversizeFailsFromTheHeaderAlone() {
        val e = assertFailsWith<ScreenFrameException.Oversize> { ScreenFrameParser().append(byteArrayOf(0x00, 0x80.toByte(), 0x00, 0x01)) } // 8 MiB + 1
        assertEquals((8 shl 20) + 1, e.length)
        assertTrue(ScreenFrameParser().append(byteArrayOf(0x00, 0x80.toByte(), 0x00, 0x00)).isEmpty()) // exactly 8 MiB: waits for the body
        assertFailsWith<ScreenFrameException.Oversize> { ScreenFrameParser().append(ByteArray(4) { 0xFF.toByte() }) }
    }

    @Test fun badTypeAndTooShort() {
        assertEquals(7, assertFailsWith<ScreenFrameException.BadType> { ScreenFrameParser().append(byteArrayOf(0, 0, 0, 9, 7)) }.type)
        assertEquals(8, assertFailsWith<ScreenFrameException.TooShort> { ScreenFrameParser().append(byteArrayOf(0, 0, 0, 8)) }.length)
    }

    @Test fun offerValidation() {
        assertNull(ScreenFraming.validate("h264", 1280, 800, 60))
        assertNull(ScreenFraming.validate("h264", 4096, 4096, 120))
        assertNotNull(ScreenFraming.validate("h264", 4097, 800, 30))
        assertNotNull(ScreenFraming.validate("h264", 1280, 0, 30))
        assertNotNull(ScreenFraming.validate("h264", 1280, 800, 121))
        assertNotNull(ScreenFraming.validate("h264", 1280, 800, 0))
        assertNotNull(ScreenFraming.validate("hevc", 1280, 800, 30))
    }

    @Test fun annexBConversions() {
        val sps = byteArrayOf(0x67, 1, 2); val pps = byteArrayOf(0x68, 3); val idr = byteArrayOf(0x65, 9, 9, 9)
        val z4 = byteArrayOf(0, 0, 0, 1); val z3 = byteArrayOf(0, 0, 1)
        val stream = z4 + sps + z3 + pps + z4 + idr
        val nals = AnnexB.nalUnits(stream)
        assertEquals(3, nals.size)
        assertContentEquals(sps, nals[0]); assertContentEquals(pps, nals[1]); assertContentEquals(idr, nals[2])
        assertContentEquals(z4 + sps + z4 + pps + z4 + idr, AnnexB.annexB(fromAvcc = AnnexB.avcc(listOf(sps, pps, idr))))
        assertContentEquals(z4 + sps + z4 + pps, AnnexB.annexB(listOf(sps, pps)))
        assertEquals(listOf(AnnexB.SPS, AnnexB.PPS, AnnexB.IDR), nals.map { AnnexB.nalType(it) })
        assertTrue(AnnexB.nalUnits(ByteArray(0)).isEmpty())
    }
}
