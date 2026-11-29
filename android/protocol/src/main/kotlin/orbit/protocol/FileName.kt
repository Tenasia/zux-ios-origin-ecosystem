package orbit.protocol

import java.text.BreakIterator

/** Names arrive from the peer: a trust boundary (PROTOCOL.md §5). Port of the Swift `FileName`. */
object FileName {
    const val MAX_BYTES = 255

    /** Last path component only, no control or bidi-override characters, no leading dots, at most 255 UTF-8 bytes; empty becomes "file". */
    fun sanitize(raw: String): String {
        var s = raw.split('/', '\\').lastOrNull { it.isNotEmpty() } ?: ""
        s = buildString { s.codePoints().filter { !(Character.getType(it) == Character.CONTROL.toInt() || it in 0x202A..0x202E) }.forEach { appendCodePoint(it) } }
        s = trimSpaces(s)
        s = s.trimStart('.')
        s = trimSpaces(s)
        if (s.isEmpty()) return "file"
        val (stem, ext) = split(s)
        return compose(stem, ext)
    }

    /** `name` for 0, otherwise `stem (i).ext`. */
    fun numbered(name: String, i: Int): String {
        if (i <= 0) return name
        val (stem, ext) = split(name)
        return compose(stem, " ($i)$ext")
    }

    /** Foundation's `.whitespaces`: Unicode Zs plus tab. */
    private fun isSpace(cp: Int) = cp == 9 || Character.getType(cp) == Character.SPACE_SEPARATOR.toInt()

    private fun trimSpaces(s: String): String {
        var a = 0; var b = s.length
        while (a < b && isSpace(s.codePointAt(a))) a += Character.charCount(s.codePointAt(a))
        while (a < b && isSpace(s.codePointBefore(b))) b -= Character.charCount(s.codePointBefore(b))
        return s.substring(a, b)
    }

    private fun utf8Len(s: String) = s.toByteArray(Charsets.UTF_8).size

    /** (stem, ".ext" or ""), like NSString.pathExtension with an extension of at most 16 UTF-8 bytes. */
    private fun split(name: String): Pair<String, String> {
        val dot = name.lastIndexOf('.')
        if (dot <= 0) return name to ""
        val ext = name.substring(dot + 1)
        if (ext.isEmpty() || utf8Len(ext) > 16) return name to ""
        return name.substring(0, dot) to ".$ext"
    }

    /** stem + tail, with the stem shortened (on grapheme boundaries, like Swift `Character`) until the result fits. */
    private fun compose(stem: String, tail: String): String {
        if (utf8Len(stem) + utf8Len(tail) <= MAX_BYTES) return stem + tail
        val it = BreakIterator.getCharacterInstance().apply { setText(stem) }
        var end = stem.length
        while (end > 0 && utf8Len(stem.substring(0, end)) + utf8Len(tail) > MAX_BYTES) end = it.preceding(end).let { if (it == BreakIterator.DONE) 0 else it }
        return stem.substring(0, end) + tail
    }
}
