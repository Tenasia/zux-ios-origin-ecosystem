package com.tenasia.orbit.media

import orbit.protocol.AnnexB
import orbit.protocol.Message
import java.util.Base64
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class MediaWireTest {
    @Test fun adoptsOnlyTheWireAudioFormat() {
        val format = Message.AudioOffer("stream", 48_000, 2, "s16le", 10)
        assertTrue(validAudioOffer(format))
        assertFalse(validAudioOffer(format.copy(rate = 44_100)))
        assertFalse(validAudioOffer(format.copy(frameMs = 20)))
    }

    @Test fun validatesTheNegotiatedEndpoint() {
        val encoder = Base64.getEncoder()
        val key = ByteArray(32) { it.toByte() }
        val salt = ByteArray(4) { (16 + it).toByte() }
        val reply = Message.AudioAccept("audio", 51820, encoder.encodeToString(key), encoder.encodeToString(salt))

        assertContentEquals(key, AudioEndpoint.from(reply).key)
        assertContentEquals(salt, AudioEndpoint.from(reply).salt)
        assertFailsWith<IllegalArgumentException> { AudioEndpoint.from(reply.copy(udpPort = 0)) }
        assertFailsWith<IllegalArgumentException> { AudioEndpoint.from(reply.copy(salt = "")) }
    }

    @Test fun normalizesAnnexBAndLengthPrefixedEncoderOutput() {
        val sps = byteArrayOf(0x67, 0x32, 0x11)
        val pps = byteArrayOf(0x68, 0x42)
        val key = byteArrayOf(0x65, 0x56)
        val source = listOf(sps, pps, key)
        for (wire in listOf(AnnexB.annexB(source), AnnexB.avcc(source))) {
            val decoded = codecNals(wire)
            assertEquals(listOf(7, 8, 5), decoded.map(AnnexB::nalType))
            source.zip(decoded).forEach { (expected, actual) -> assertContentEquals(expected, actual) }
        }
    }

    @Test fun rotationKeepsTheLongEdgeAt1920AndUsesEvenDimensions() {
        assertEquals(CaptureSize(864, 1920, 440), CaptureSize(1080, 2400, 440).forEncoder())
        assertEquals(CaptureSize(1920, 864, 440), CaptureSize(2400, 1080, 440).forEncoder())
        assertEquals(CaptureSize(720, 1280, 320), CaptureSize(721, 1281, 320).forEncoder())
    }
    @Test fun offers60FpsWithA30FpsFallback() {
        val profiles = screenProfiles(CaptureSize(1080, 2400, 440))
        assertEquals(ScreenProfile(CaptureSize(720, 1600, 440), 60), profiles.first())
        assertTrue(profiles.any { it.fps == 30 })
    }

    @Test fun bitrateBendsUnderPressureAndRecoversGradually() {
        val bitrate = ScreenBitrate(4_000_000)
        assertEquals(null, bitrate.update(1000, true))
        assertEquals(3_000_000, bitrate.update(1200, true))
        assertEquals(null, bitrate.update(5000, false))
        assertEquals(3_400_000, bitrate.update(8200, false))
    }

}
