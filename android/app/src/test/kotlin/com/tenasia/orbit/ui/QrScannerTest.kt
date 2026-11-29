package com.tenasia.orbit.ui

import com.google.zxing.BarcodeFormat
import com.google.zxing.qrcode.QRCodeWriter
import orbit.protocol.PairingUri
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull

class QrScannerTest {
    /** Renders [text] as a QR into a luminance buffer the way a camera's Y plane looks (dark = 0, light = 255), with a quiet zone. */
    private fun render(text: String, size: Int = 320): Triple<ByteArray, Int, Int> {
        val m = QRCodeWriter().encode(text, BarcodeFormat.QR_CODE, size, size)
        return Triple(ByteArray(size * size) { i -> if (m[i % size, i / size]) 0 else 255.toByte() }, size, size)
    }

    private val uri = "orbit://pair?id=b38dd7b8-fc4b-4856-ae01-cdcf457e7d00&host=192.168.1.8&port=51657&fp=" + "ab".repeat(32) + "&code=482188"

    @Test fun decodesTheMacsPairingQr() {
        val (y, w, h) = render(uri)
        val parsed = assertNotNull(PairingUri.parse(assertNotNull(decodeQr(y, w, h))))
        assertEquals("192.168.1.8", parsed.host); assertEquals(51657, parsed.port); assertEquals("482188", parsed.code)
    }

    @Test fun blankImageHasNoQr() = assertNull(decodeQr(ByteArray(100 * 100) { 255.toByte() }, 100, 100))

    @Test fun foreignQrDecodesButIsNotAPairingUri() {
        val (y, w, h) = render("https://example.com")
        assertNull(PairingUri.parse(assertNotNull(decodeQr(y, w, h))))
    }
}
