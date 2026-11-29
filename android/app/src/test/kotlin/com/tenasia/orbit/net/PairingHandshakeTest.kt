package com.tenasia.orbit.net

import orbit.protocol.DeviceKind
import orbit.protocol.Message
import orbit.protocol.PairingProof
import orbit.protocol.PairingUri
import orbit.protocol.toHex
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertTrue

class PairingHandshakeTest {
    private val mac = ByteArray(32) { 1 }
    private val me = ByteArray(32) { 2 }
    private val hello = Message.Hello("mac-id", "My Mac", DeviceKind.MAC, 1, listOf("file"))
    private fun hs(uri: PairingUri? = null) = PairingHandshake("123456", me, mac, uri)
    private fun macProof(code: String = "123456") = Message.PairProof(PairingProof.mac(code, mac, me).toHex())

    @Test fun ourProofMatchesTheSpecFormula() {
        assertEquals(PairingProof.mac("123456", mac, me).toHex(), hs().proof().mac)
    }

    @Test fun helloThenValidProofPairs() {
        val h = hs()
        assertEquals(PairOutcome.Pending, h.onMessage(hello))
        assertEquals(PairOutcome.Paired(PairedMac("mac-id", "My Mac", mac.toHex())), h.onMessage(macProof()))
    }

    @Test fun wrongCodeProofFails() {
        val h = hs(); h.onMessage(hello)
        assertIs<PairOutcome.Failed>(h.onMessage(macProof("000000")))
    }

    @Test fun proofBeforeHelloFails() { assertIs<PairOutcome.Failed>(hs().onMessage(macProof())) }

    @Test fun macErrorFails() { assertIs<PairOutcome.Failed>(hs().onMessage(Message.Error("pair_failed", "wrongCode"))) }

    @Test fun otherMessagesAreIgnored() = assertEquals(PairOutcome.Pending, hs().onMessage(Message.Unknown))

    @Test fun qrIdMustMatchHelloId() {
        val uri = PairingUri("other-id", "192.168.1.8", 5000, mac.toHex(), "123456")
        assertIs<PairOutcome.Failed>(hs(uri).onMessage(hello))
    }

    @Test fun qrFingerprintCheckAgainstCert() {
        val uri = PairingUri("mac-id", "192.168.1.8", 5000, mac.toHex().uppercase(), "123456")
        assertTrue(qrFingerprintMatches(uri, mac))
        assertFalse(qrFingerprintMatches(uri, ByteArray(32) { 9 }))
    }
}
