package orbit.protocol

import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class PairingTest {
    private val fpMac = ByteArray(32) { 0xAA.toByte() }
    private val fpPeer = ByteArray(32) { 0xBB.toByte() }

    @Test fun correctCodeValidates() {
        val hex = PairingProof.mac("123456", fpMac, fpPeer).toHex()
        assertTrue(PairingProof.isValid(hex, "123456", fpMac, fpPeer))
        assertTrue(PairingProof.isValid(hex.uppercase(), "123456", fpMac, fpPeer))
    }

    @Test fun wrongCodeOrMitmFingerprintFails() {
        val hex = PairingProof.mac("123456", fpMac, fpPeer).toHex()
        assertFalse(PairingProof.isValid(hex, "000000", fpMac, fpPeer))
        assertFalse(PairingProof.isValid(hex, "123456", ByteArray(32) { 0xCC.toByte() }, fpPeer))
        assertFalse(PairingProof.isValid(hex, "123456", fpPeer, fpMac)) // order matters
        assertFalse(PairingProof.isValid("zz", "123456", fpMac, fpPeer))
        assertFalse(PairingProof.isValid("", "123456", fpMac, fpPeer))
    }

    @Test fun hexHelpers() {
        assertEquals("00ff10", byteArrayOf(0, -1, 16).toHex())
        assertContentEquals(byteArrayOf(0, -1, 16), "00FF10".hexToBytes())
        assertNull("abc".hexToBytes()); assertNull("0g".hexToBytes()); assertNull("+1".hexToBytes())
        assertContentEquals(ByteArray(0), "".hexToBytes())
    }

    private val fp = "00".repeat(32)
    private fun uri(id: String = "00000000-0000-0000-0000-0000000000aa", host: String = "192.168.1.20", port: String = "50123", fp: String = this.fp, code: String = "123456") =
        "orbit://pair?id=$id&host=$host&port=$port&fp=$fp&code=$code"

    @Test fun parsesMacQrUri() {
        val p = assertNotNull(PairingUri.parse(uri()))
        assertEquals(PairingUri("00000000-0000-0000-0000-0000000000aa", "192.168.1.20", 50123, fp, "123456"), p)
        assertContentEquals(ByteArray(32), p.fpBytes)
        // any query order, uppercase fingerprint normalised, unknown keys ignored, percent-encoding decoded
        val q = assertNotNull(PairingUri.parse("orbit://pair?code=000001&x=1&fp=${"AB".repeat(32)}&port=1&host=my%2Dmac.local&id=i"))
        assertEquals(PairingUri("i", "my-mac.local", 1, "ab".repeat(32), "000001"), q)
    }

    @Test fun rejectsInvalidUris() {
        val bad = listOf(
            uri(fp = "00".repeat(31)), uri(fp = "00".repeat(33)), uri(fp = "zz".repeat(32)),
            uri(code = "12345"), uri(code = "1234567"), uri(code = "12345a"), uri(code = "١٢٣٤٥٦"),
            uri(port = "0"), uri(port = "65536"), uri(port = "-1"), uri(port = "abc"), uri(port = ""),
            uri(host = ""), uri(id = ""),
            "http://pair?id=i&host=h&port=1&fp=${fp}&code=123456", "orbit://other?id=i&host=h&port=1&fp=${fp}&code=123456",
            "orbit://pair", "orbit://pair?", "", "not a uri",
            "orbit://pair?id=i&host=h&port=1&code=123456", // no fp
        )
        for (b in bad) assertNull(PairingUri.parse(b), b)
        assertEquals(65535, PairingUri.parse(uri(port = "65535"))?.port)
    }
}
