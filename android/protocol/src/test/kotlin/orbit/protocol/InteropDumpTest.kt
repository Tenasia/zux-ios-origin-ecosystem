package orbit.protocol

import java.io.File
import kotlin.test.Test
import kotlin.test.assertTrue

/**
 * Writes `build/interop-kotlin.txt` (label=hex lines) from fixed inputs. The same inputs run through OrbitKit (Swift) must
 * produce the identical file; see the A1 report. Not an assertion beyond "it ran": the diff is done outside.
 */
class InteropDumpTest {
    private val names = listOf(
        "../../etc/passwd", "..\\x\\y.exe", ".  .hidden. ", "a\u0000b\u0007\u007fc.txt", "é".repeat(200) + ".pdf",
        "👨‍👩‍👧".repeat(30) + ".tar.gz", "　x　.txt", "a b",
        "x".repeat(300) + ".averyveryveryverylongextension", "file.", "🇯🇵🇺🇸".repeat(40) + ".png", "﻿bom.txt",
    )

    @Test fun dump() {
        val out = StringBuilder()
        fun line(k: String, b: ByteArray) { out.append(k).append('=').append(b.toHex()).append('\n') }
        val sid = "aaaaaaaa-0000-4000-8000-000000000001"
        line("audio_offer", Message.AudioOffer(sid, 48000, 2, "s16le", 10).framed())
        val key = ByteArray(32) { (it * 7 + 3).toByte() }; val salt = byteArrayOf(1, 2, 3, 4)
        val b64 = java.util.Base64.getEncoder()
        line("audio_accept", Message.AudioAccept(sid, 41234, b64.encodeToString(key), b64.encodeToString(salt)).framed())
        val payload = ByteArray(1920) { (it * 31 + 7).toByte() }
        line("audio_packet", AudioPacket(0, 123456, 480 * 123456, payload).seal(key, salt))
        line("file_offer", Message.FileOffer("f", "a/b é\"\\\n\r\t\b\u000c\u0001\u007f😀  ", 5_000_000_000L, "0").framed())
        line("drop_offer", Message.DropOffer("d", listOf(OfferedFile("f1", "näme/x.txt", 0, "ab")), "line1\nline2 / 日本 \u0000", "https://example.com/a?b=c&d=e").framed())
        names.forEachIndexed { i, n ->
            line("sanitize$i", FileName.sanitize(n).toByteArray())
            line("numbered$i", FileName.numbered(FileName.sanitize(n), 7).toByteArray())
        }
        val f = File("build/interop-kotlin.txt"); f.parentFile.mkdirs(); f.writeText(out.toString())
        assertTrue(f.length() > 0)
    }
}
