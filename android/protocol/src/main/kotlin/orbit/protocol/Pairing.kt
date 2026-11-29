package orbit.protocol

import java.net.URLDecoder
import java.security.MessageDigest
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

fun ByteArray.toHex(): String {
    val d = "0123456789abcdef"
    val sb = StringBuilder(size * 2)
    for (b in this) sb.append(d[b.toInt() shr 4 and 15]).append(d[b.toInt() and 15])
    return sb.toString()
}

/** Null for odd length or any non-hex character (either case). */
fun String.hexToBytes(): ByteArray? {
    if (length % 2 != 0) return null
    val out = ByteArray(length / 2)
    for (i in out.indices) {
        val hi = Character.digit(this[2 * i], 16); val lo = Character.digit(this[2 * i + 1], 16)
        if (hi < 0 || lo < 0 || this[2 * i] > 'f' || this[2 * i + 1] > 'f') return null // Character.digit also accepts fullwidth digits
        out[i] = (hi shl 4 or lo).toByte()
    }
    return out
}

object PairingProof {
    private fun message(fpMac: ByteArray, fpPeer: ByteArray) = "orbit-pair-v1".toByteArray(Charsets.UTF_8) + fpMac + fpPeer

    /** HMAC-SHA256(key = UTF-8 code, msg = "orbit-pair-v1" ‖ fpMac ‖ fpPeer), raw 32-byte fingerprints (PROTOCOL.md §2). */
    fun mac(code: String, fpMac: ByteArray, fpPeer: ByteArray): ByteArray =
        Mac.getInstance("HmacSHA256").run {
            init(SecretKeySpec(code.toByteArray(Charsets.UTF_8), "HmacSHA256"))
            doFinal(message(fpMac, fpPeer))
        }

    /** Constant-time check of a received hex proof. */
    fun isValid(hex: String, code: String, fpMac: ByteArray, fpPeer: ByteArray): Boolean {
        val received = hex.hexToBytes() ?: return false
        return MessageDigest.isEqual(received, mac(code, fpMac, fpPeer))
    }
}

/** Content of the Mac's pairing QR: `orbit://pair?id=…&host=…&port=…&fp=<64 hex>&code=<6 digits>`. */
data class PairingUri(val id: String, val host: String, val port: Int, val fp: String, val code: String) {
    val fpBytes: ByteArray get() = fp.hexToBytes()!!

    companion object {
        /** Null unless every field is present and valid; `fp` comes back lowercase. */
        fun parse(s: String): PairingUri? {
            val prefix = "orbit://pair?"
            if (!s.startsWith(prefix)) return null
            val q = HashMap<String, String>()
            for (pair in s.substring(prefix.length).split('&')) {
                val eq = pair.indexOf('=')
                if (eq <= 0) continue
                q[dec(pair.substring(0, eq) ) ?: continue] = dec(pair.substring(eq + 1)) ?: return null
            }
            val id = q["id"]?.takeIf { it.isNotEmpty() } ?: return null
            val host = q["host"]?.takeIf { it.isNotEmpty() } ?: return null
            val port = q["port"]?.takeIf { p -> p.isNotEmpty() && p.length <= 5 && p.all { it in '0'..'9' } }?.toInt()?.takeIf { it in 1..65535 } ?: return null
            val fp = q["fp"]?.lowercase()?.takeIf { it.length == 64 && it.hexToBytes() != null } ?: return null
            val code = q["code"]?.takeIf { c -> c.length == 6 && c.all { it in '0'..'9' } } ?: return null
            return PairingUri(id, host, port, fp, code)
        }

        private fun dec(s: String) = try { URLDecoder.decode(s, "UTF-8") } catch (e: IllegalArgumentException) { null }
    }
}
