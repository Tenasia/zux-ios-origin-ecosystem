package orbit.protocol

import java.security.GeneralSecurityException
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

class AudioPacketException(val failure: AudioPacket.Failure) : Exception(failure.name)

/**
 * One 10 ms audio datagram (PROTOCOL.md §4): `"OA" | ver | flags | seq u32 BE | ts u32 BE` (12 B, authenticated as AAD),
 * AES-256-GCM ciphertext of 1920 B of s16le stereo, 16 B tag. Nonce = salt(4) ‖ 0x00000000 ‖ seq(4).
 * `seq` and `ts` are unsigned 32-bit values carried in Ints (compare with `toUInt()`/`toLong() and 0xFFFFFFFF`).
 */
class AudioPacket(val flags: Int = 0, val seq: Int, val ts: Int, val payload: ByteArray) {
    enum class Failure { BAD_LENGTH, BAD_MAGIC, BAD_VERSION, BAD_KEY_OR_SALT, AUTHENTICATION }

    fun seal(key: ByteArray, salt: ByteArray): ByteArray {
        if (payload.size != PAYLOAD_LENGTH) throw AudioPacketException(Failure.BAD_LENGTH)
        val header = ByteArray(HEADER_LENGTH)
        header[0] = 0x4F; header[1] = 0x41; header[2] = 1; header[3] = flags.toByte()
        Frame.putU32(header, 4, seq); Frame.putU32(header, 8, ts)
        val ct = cipher(Cipher.ENCRYPT_MODE, key, salt, seq).run { updateAAD(header); doFinal(payload) } // ciphertext ‖ tag
        return header + ct
    }

    override fun equals(other: Any?) =
        other is AudioPacket && flags == other.flags && seq == other.seq && ts == other.ts && payload.contentEquals(other.payload)
    override fun hashCode() = (flags * 31 + seq) * 31 + ts + payload.contentHashCode()

    companion object {
        const val HEADER_LENGTH = 12
        const val TAG_LENGTH = 16
        const val PAYLOAD_LENGTH = 1920
        const val DATAGRAM_LENGTH = HEADER_LENGTH + PAYLOAD_LENGTH + TAG_LENGTH
        /** Samples per 10 ms frame at 48 kHz, which is also the `ts` step between packets. */
        const val FRAMES_PER_PACKET = 480

        private fun cipher(mode: Int, key: ByteArray, salt: ByteArray, seq: Int): Cipher {
            if (key.size != 32 || salt.size != 4) throw AudioPacketException(Failure.BAD_KEY_OR_SALT)
            val nonce = ByteArray(12)
            salt.copyInto(nonce); Frame.putU32(nonce, 8, seq)
            return Cipher.getInstance("AES/GCM/NoPadding").apply { init(mode, SecretKeySpec(key, "AES"), GCMParameterSpec(128, nonce)) }
        }

        fun open(datagram: ByteArray, key: ByteArray, salt: ByteArray): AudioPacket {
            val d = datagram
            if (d.size != DATAGRAM_LENGTH) throw AudioPacketException(Failure.BAD_LENGTH)
            if (d[0] != 0x4F.toByte() || d[1] != 0x41.toByte()) throw AudioPacketException(Failure.BAD_MAGIC)
            if (d[2] != 1.toByte()) throw AudioPacketException(Failure.BAD_VERSION)
            val seq = Frame.u32(d, 4); val ts = Frame.u32(d, 8)
            val plain = try {
                cipher(Cipher.DECRYPT_MODE, key, salt, seq).run {
                    updateAAD(d, 0, HEADER_LENGTH); doFinal(d, HEADER_LENGTH, d.size - HEADER_LENGTH)
                }
            } catch (e: GeneralSecurityException) { throw AudioPacketException(Failure.AUTHENTICATION) }
            return AudioPacket(d[3].toInt() and 0xFF, seq, ts, plain)
        }
    }
}
