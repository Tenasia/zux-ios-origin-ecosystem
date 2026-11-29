package orbit.protocol

import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNotEquals

class AudioPacketTest {
    private val key = ByteArray(32) { it.toByte() }
    private val salt = byteArrayOf(0xA1.toByte(), 0xB2.toByte(), 0xC3.toByte(), 0xD4.toByte())
    private val payload = ByteArray(1920) { (it and 0xFF).toByte() }
    private val packet = AudioPacket(seq = 7, ts = 3360, payload = payload)
    private val golden = "4f4101000000000700000d20cedf98a27cff6c4a01e4b80e0366879174ec2ccf4ee380041707c340a94e62f55f58fd3286b6151ff56495d9d028c6ccc8ffdbc90ede1ef3b3dc82f0feea68ecbfebc9e0aad07318bb6fc6ea0b67288efb72767b0742a776348f6872e124c92106ae415255583b3c3a745582f3be0b2fc823534a08e163629fb9abe0597e73a8873fcb907a97a2d3c589c2ac4323d1034f2b788d62fc168fa5934cf158f88f640bf4a062344af916a25e0371d52fa7876652561badde404b46f6ada6238ab2cf23e0659ce4c25b3225aefaba9a19c01ba0e71d096884007873afd6dedbc288864849a21be015ef6a72cc1547438f8fd092e35108abbad2d56fc724921fe3982c9681e9de00c79f59eef8a02bf16f1c3eac04dc6d3e7df19d77d25a80559b5c1533fb7be20689c817f3c8e626f67e78905877ddbc46b520a817ebece4863767c045ec1880b03e5dc2f01047e0a321a5ff100f0e1b5b60d148601dcef37c3d87cf60c9ee910c3503111385fbd8a700a18a1527a75f2544b8fd49102e0f9d95630d80022af4c18ff90810373d07ae86e6894706759e89d3f53ea06c7e657803f19ed4d8cf607681e2336c4a268a96e707ae818022cc94dc8dcb403bd5b98ec4a902b36dea06a30c2b140361c201c4284623b252d2fcdec176afd9aee10c9dd50b9817f3133cbe69d537aa1e410aa36f6ef35d47246c2fbb81762fc4bb38afa279cdfdae5534467540ea561b53ab4e6925cfee5d8fdb7b8fe76942fa0ff2e48d352290fa087d1958ce9a3a36d08f5933b0f1c467fa26520d2355056adadb754a5e376c0fca41abee23ddca9d4c0c67653a58bffb75e101f8fff9cd754144223bfc47f92ad307d59173b7cf805e06f8c519f5cbb7aca484057884555e6e2ee9871aadb62694143969560c848d8f7da746e866023204b1e163771195f8aa4625d8ccfdcbf4eeba952c6eb21a5091f8a2c551826cdc010856b2813643a15738f2edaf16d61de0030e844d6475509f302ab9c7b0c8371ff270e9309943608d830882fec2fddbb45c067e64909c7f0e72ca6b030ba54419fd2a5da68bedef760d9384ea1e7618148ab83c8a5f6720de29be91a08378e2d035ab8ac7bd1d6c8328664b47a25d4f2272cb2cf3328b7ac2f47c31d8df0bced885a8294b52a4d3d0c4b272c3e2f34429d543bdc90cd461bb1795119d96608c1df89578b07ef84ec0a0ac4763cb09bd7d3e21c716d219f5f857e715acc5435e775fa9de740656d4fbd1251ab1a0d8a3d5a3597b1626959defb4cebcc04d11fcbd7fd84fee4de19844fe60bfddfcb93ee8a318f21fc450ff30136966f4011999ab7ff5c2a7703d8656f195b628bfbde30d4dbbf9085264b645b8967fd133c17ea668da3c963e9291a29ddaf27efb2e3851c747170125c836244893cc3b71407cdffd2e093c48681095fbd791413d777a7aa846f11acb0979f0ae12f4b69bd633f70e9dbe50ed2ab56e14baf867e431270a3f13c78f9cd47acdc4a0edf4a41b11495e7751d7580a865968953f18b34382c30c93a41a319777e8cf309f8864e785663cca5867974aaab807dc2f3f947921f474b6964b8f1f5e5b614a8ac0b619e1cc0f83dc8241de7d1d749418c95a48675faab14d5cee9c5d02eb276f56cddd114d77042bc3bb2d321102132d1ab14a5b6caf5529bad32f9e2bc7c9f6a2c47c3f22ef98a05ae69135d5887ce62ce517d4bf41a4c58578edc1533c67970bab42383279e3e9e00c1854c98cecede044a79a63ff93f9bce64ef009cdf2b9d74a37a34b808c1d5765934e44fb034bda5a07df021e14c3c282fb0197d8c91c30f807a3dd101aad2d0f52093234bf64e6e34b747988c14dac9b354058162a90b3fc9faf15aad301728198d033903308712a68428fa8c1d635c01be590f205901c015f5dc125f23549e0ce3f4ea4a4a5d8bb29f75bbb399f85d2e01242dda5327cc0005ba48d717d444e0a936f8558a1114a3254a8856bfa61d6ecffd303e5adc677b20bf4397e5b600e2bcaaa03a5b63a81f5d3fce6a3c789f55d6a607506b4dfae17f0b8a6347f703b083a53aa6d5c39f76cb24221771a96a925d7426df0a43ba2444d80f2c1f7c72d7e6ed8ab5f6f6915b0074099464d820629194bbe03c1890ed64a67c8bbb66fe41e5dcbe0ed51b86e4b8a3f6e31a4ed4a92fe8aa30f2b56d237c0e118065fa91506b54d955b7413034d6880c64c476a8befa5c27441a7c9adf5261364dcb9b89fb616acd26ad939d270417d688b037ee0283ab6f4f6ff32b71ec1493681e44f2fed55dbaa22677fb7987d678aa39f99b4c96594e2da8db350e89ab834bcf032cddc2c7659ed05cd42d0aece5d6c7005011656f42d23c5854114e06bc2f4200158a9fabee27488b970cf6ccf935d6d4b88b1b1d55070874243830b7889bfd075c4c3ec78debd1a41fa555c02c36700757b4615065c712e8ec481a9cc5365872df24a83b66231c4e02dab09366d9db0c45324eeab1857ee1363654d660603595e7d85fbb3c3e8bb9248e0560b5ae3b6237a0f2bff8b4b4e23b2deca20b89aedd90c90acf342c08c90b4273ec5c333262a959a2e7004e0ec0deac580d2015c083100da5250bb7fba2a6e1ceb212ab7655217a92e25a457b685bb11e56b982de091ab844da74bcc783f150159bd7183ae95a1bdf75e3365fb27f083a03a73520d9eae170c4397c3f563a22910982b2ad863b0ef870948f92c71d5"

    private fun failure(block: () -> Unit) = assertFailsWith<AudioPacketException> { block() }.failure

    @Test fun roundTrips() {
        val sealed = packet.seal(key, salt)
        assertEquals(1948, sealed.size)
        assertEquals(packet, AudioPacket.open(sealed, key, salt))
    }

    /** Generated independently with Node's OpenSSL AES-256-GCM; copied from docs/PROTOCOL.md section 4.1. */
    @Test fun matchesGoldenPacket() {
        val sealed = packet.seal(key, salt)
        assertEquals("4f4101000000000700000d20", sealed.copyOfRange(0, 12).toHex())
        assertEquals("2910982b2ad863b0ef870948f92c71d5", sealed.copyOfRange(sealed.size - 16, sealed.size).toHex())
        assertEquals(golden, sealed.toHex())
        assertEquals(packet, AudioPacket.open(golden.hexToBytes()!!, key, salt))
    }

    @Test fun tamperedHeaderCiphertextOrTagFails() {
        val sealed = packet.seal(key, salt)
        for (i in listOf(4, 9, 12, 500, 1931, 1947)) { // seq, ts, ciphertext start/middle, tag
            val bad = sealed.copyOf(); bad[i] = (bad[i].toInt() xor 1).toByte()
            failure { AudioPacket.open(bad, key, salt) }
        }
        val flags = sealed.copyOf(); flags[3] = (flags[3].toInt() xor 1).toByte()
        assertEquals(AudioPacket.Failure.AUTHENTICATION, failure { AudioPacket.open(flags, key, salt) })
    }

    @Test fun wrongKeyOrSaltFails() {
        val sealed = packet.seal(key, salt)
        assertEquals(AudioPacket.Failure.AUTHENTICATION, failure { AudioPacket.open(sealed, ByteArray(32) { (it + 1).toByte() }, salt) })
        assertEquals(AudioPacket.Failure.AUTHENTICATION, failure { AudioPacket.open(sealed, key, byteArrayOf(1, 2, 3, 4)) })
        assertEquals(AudioPacket.Failure.BAD_KEY_OR_SALT, failure { AudioPacket.open(sealed, key.copyOf(16), salt) })
        assertEquals(AudioPacket.Failure.BAD_KEY_OR_SALT, failure { AudioPacket.open(sealed, key, salt.copyOf(3)) })
    }

    @Test fun rejectsBadMagicVersionAndLengths() {
        val sealed = packet.seal(key, salt)
        assertEquals(AudioPacket.Failure.BAD_MAGIC, failure { AudioPacket.open(sealed.copyOf().also { it[0] = 0x58 }, key, salt) })
        assertEquals(AudioPacket.Failure.BAD_VERSION, failure { AudioPacket.open(sealed.copyOf().also { it[2] = 2 }, key, salt) })
        assertEquals(AudioPacket.Failure.BAD_LENGTH, failure { AudioPacket.open(sealed.copyOf(sealed.size - 1), key, salt) })
        assertEquals(AudioPacket.Failure.BAD_LENGTH, failure { AudioPacket.open(sealed + byteArrayOf(0), key, salt) })
        assertEquals(AudioPacket.Failure.BAD_LENGTH, failure { AudioPacket.open(ByteArray(0), key, salt) })
        assertEquals(AudioPacket.Failure.BAD_LENGTH, failure { AudioPacket(seq = 0, ts = 0, payload = ByteArray(1919)).seal(key, salt) })
    }

    @Test fun differentSeqChangesCiphertext() {
        val a = AudioPacket(seq = 1, ts = 480, payload = payload).seal(key, salt)
        val b = AudioPacket(seq = 2, ts = 480, payload = payload).seal(key, salt)
        assertNotEquals(a.copyOfRange(12, a.size).toHex(), b.copyOfRange(12, b.size).toHex())
    }

    @Test fun highBitSeqAndTsRoundTrip() {
        val p = AudioPacket(flags = 0x80, seq = -2, ts = -480, payload = payload) // 0xFFFFFFFE, 0xFFFFFE20
        val sealed = p.seal(key, salt)
        assertContentEquals("4f410180fffffffefffffe20".hexToBytes(), sealed.copyOfRange(0, 12))
        assertEquals(p, AudioPacket.open(sealed, key, salt))
    }

    @Test fun audioControlFramesMatchGolden() {
        val sid = "44444444-4444-4444-4444-444444444444"
        val offer = Message.AudioOffer(sid, 48000, 2, "s16le", 10)
        val accept = Message.AudioAccept(sid, 50000, java.util.Base64.getEncoder().encodeToString(key), java.util.Base64.getEncoder().encodeToString(salt))
        assertEquals("AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=", (accept as Message.AudioAccept).key)
        assertEquals("obLD1A==", accept.salt)
        assertEquals(offer, Message.decode(FrameDecoder().append(offer.framed()).single()))
    }
}
