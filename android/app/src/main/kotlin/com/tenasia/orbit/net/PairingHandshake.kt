package com.tenasia.orbit.net

import orbit.protocol.Message
import orbit.protocol.PairingProof
import orbit.protocol.PairingUri
import orbit.protocol.toHex
import java.security.MessageDigest

sealed interface PairOutcome {
    data object Pending : PairOutcome
    data class Paired(val mac: PairedMac) : PairOutcome
    data class Failed(val reason: String) : PairOutcome
}

/**
 * Device side of PROTOCOL.md §2 pairing, after the TLS handshake. [macFp] is the Mac's cert fingerprint as seen on the wire,
 * [uri] is set when the code came from a scanned QR (then the Mac's id must match too).
 */
class PairingHandshake(private val code: String, private val myFp: ByteArray, private val macFp: ByteArray, private val uri: PairingUri? = null) {
    private var hello: Message.Hello? = null

    /** What to send right after our own hello. */
    fun proof(): Message.PairProof = Message.PairProof(PairingProof.mac(code, macFp, myFp).toHex())

    fun onMessage(m: Message): PairOutcome = when (m) {
        is Message.Hello -> if (uri != null && !m.id.equals(uri.id, ignoreCase = true)) PairOutcome.Failed("Mac id does not match the QR code")
            else PairOutcome.Pending.also { hello = m }
        is Message.PairProof -> {
            val h = hello
            when {
                h == null -> PairOutcome.Failed("proof before hello")
                !PairingProof.isValid(m.mac, code, macFp, myFp) -> PairOutcome.Failed("Mac proof invalid (possible man in the middle)")
                else -> PairOutcome.Paired(PairedMac(h.id, h.name, macFp.toHex()))
            }
        }
        is Message.Error -> PairOutcome.Failed("Mac refused: ${m.code} ${m.msg}")
        else -> PairOutcome.Pending
    }
}

/** QR sanity before connecting: the TLS certificate must be the one the QR names. */
fun qrFingerprintMatches(uri: PairingUri, certFp: ByteArray): Boolean = MessageDigest.isEqual(uri.fpBytes, certFp)
