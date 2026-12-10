package orbit.protocol

import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith

class MessageTest {
    private val all: List<Message> = listOf(
        Message.Hello("id-1", "Mac", DeviceKind.MAC, 1, listOf("audio_rx", "file")),
        Message.Hello("id-2", "MacBook Air", DeviceKind.MAC, 1, listOf("audio_rx"), "Mac16,13"),
        Message.PairProof("abcd"), Message.Ping(1), Message.Pong(2),
        Message.AudioOffer("s", 48000, 2, "s16le", 10),
        Message.AudioAccept("s", 5000, "a2V5", "c2FsdA=="), Message.AudioStop("s"),
        Message.FileOffer("f", "a.txt", 3, "00"), Message.FileAccept("f", 9),
        Message.FileReject("f", "no"), Message.FileDone("f", true),
        Message.DropOffer("d", listOf(OfferedFile("f", "a.txt", 3, "00")), "t", "https://example.com"),
        Message.DropOffer("d", emptyList(), null, null), Message.DropAccept("d", 9), Message.DropDecline("d"),
        Message.DropDone("d", listOf(DropResult("f", true), DropResult("g", false))),
        Message.ScreenOffer("s", "h264", 1280, 720, 30), Message.ScreenAccept("s", 7),
        Message.ScreenStop("s"), Message.KeyframeReq("s"), Message.Unpair, Message.Error("e", "m"),
        Message.Hello("i", "n", DeviceKind.TABLET, 1, emptyList()),
        Message.FileOffer("f", "big.bin", 5_000_000_000L, "00"),
    )

    @Test fun everyMessageRoundTrips() {
        for (m in all) {
            assertEquals(m, Message.decode(m.jsonBytes()), m.toString())
            val frames = FrameDecoder().append(m.framed())
            assertEquals(m, Message.decode(frames.single()), m.toString())
        }
    }

    @Test fun unknownTypeIsIgnoredNotFatal() {
        assertEquals(Message.Unknown, Message.decode("""{"t":"from_the_future","x":1}""".toByteArray()))
        assertEquals(Message.Unknown, Message.decode("""{"nothing":1}""".toByteArray()))
        assertEquals(Message.Unknown, Message.decode("""{"t":42}""".toByteArray()))
    }

    @Test fun helloWithoutCapsDefaultsEmpty() {
        val m = Message.decode("""{"t":"hello","id":"i","name":"n","kind":"tablet","v":1}""".toByteArray())
        assertEquals(Message.Hello("i", "n", DeviceKind.TABLET, 1, emptyList()), m)
    }

    @Test fun anyKeyOrderAndUnknownKeysAccepted() {
        val m = Message.decode("""{"zzz":[1,{"a":null}],"v":1,"t":"hello","name":"n","kind":"phone","id":"i","caps":["file"],"extra":true}""".toByteArray())
        assertEquals(Message.Hello("i", "n", DeviceKind.PHONE, 1, listOf("file")), m)
    }

    @Test fun dropItemKindDefaultsToFile() {
        val m = Message.decode("""{"t":"drop_offer","did":"d","items":[{"fid":"f","name":"a","size":1,"sha256":"0"}]}""".toByteArray())
        assertEquals(Message.DropOffer("d", listOf(OfferedFile("f", "a", 1, "0", "file")), null, null), m)
    }

    @Test fun missingRequiredFieldOrBadJsonThrows() {
        assertFailsWith<Exception> { Message.decode("""{"t":"ping"}""".toByteArray()) }
        assertFailsWith<Exception> { Message.decode("not json".toByteArray()) }
        assertFailsWith<Exception> { Message.decode("""{"t":"hello","id":"i","name":"n","kind":"toaster","v":1}""".toByteArray()) }
    }

    @Test fun encoderSortsKeysAndEscapesLikeFoundation() {
        // No escaping of '/', non-ASCII stays raw UTF-8, control characters use \u00xx (lowercase), the short escapes for \n \r \t \b \f.
        val m = Message.FileOffer("f", "a/b é\"\\\n\r\t\b\u000c\u0001\u007f😀", 1, "0")
        val expected = "{\"fid\":\"f\",\"name\":\"a/b é\\\"\\\\\\n\\r\\t\\b\\f\\u0001\u007f😀\",\"sha256\":\"0\",\"size\":1,\"t\":\"file_offer\"}"
        assertContentEquals(expected.toByteArray(Charsets.UTF_8), m.jsonBytes())
        assertEquals(m, Message.decode(m.jsonBytes()))
    }
}
