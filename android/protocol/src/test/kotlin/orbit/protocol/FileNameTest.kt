package orbit.protocol

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

class FileNameTest {
    @Test fun sanitizes() {
        val table = listOf(
            "../../etc/passwd" to "passwd", "../evil" to "evil", "..\\..\\win\\evil.exe" to "evil.exe", ".hidden" to "hidden",
            "..." to "file", "" to "file", "   " to "file", "a/b/" to "b", "résumé 日本語 🚀.pdf" to "résumé 日本語 🚀.pdf",
            "evil‮fdp.exe" to "evilfdp.exe", "a\u0000b\nc.txt" to "abc.txt", "normal.tar.gz" to "normal.tar.gz",
            "/" to "file", "\\\\" to "file", "  .. a.txt  " to "a.txt", " x " to "x", "bidi‪‫‬‭.txt" to "bidi.txt",
        )
        for ((raw, expected) in table) assertEquals(expected, FileName.sanitize(raw), "raw=${raw.map { it.code }}")
    }

    @Test fun capsLengthAtBytesKeepingExtension() {
        val long = "é".repeat(400) + ".pdf"
        val out = FileName.sanitize(long)
        assertTrue(out.toByteArray().size <= 255)
        assertTrue(out.endsWith(".pdf"))
        assertEquals(255, FileName.sanitize("x".repeat(1000)).toByteArray().size)
        assertTrue(FileName.numbered(out, 12).toByteArray().size <= 255)
        assertTrue(FileName.numbered(out, 12).endsWith(" (12).pdf"))
    }

    @Test fun neverSplitsAGraphemeOrSurrogatePair() {
        val out = FileName.sanitize("👨‍👩‍👧".repeat(100) + ".txt") // 18-byte family emoji clusters
        assertTrue(out.toByteArray().size <= 255 && out.endsWith(".txt"))
        assertEquals(0, (out.length - 4) % "👨‍👩‍👧".length) // whole clusters only
        val flags = FileName.sanitize("🚀".repeat(100)) // 4 bytes each, 255 / 4 = 63 whole rockets
        assertEquals(63, flags.codePointCount(0, flags.length))
    }

    @Test fun numbersBeforeExtension() {
        assertEquals("a.txt", FileName.numbered("a.txt", 0))
        assertEquals("a (2).txt", FileName.numbered("a.txt", 2))
        assertEquals("noext (1)", FileName.numbered("noext", 1))
    }
}
