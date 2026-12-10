package com.tenasia.orbit.files

import android.content.ContentResolver
import android.net.Uri
import android.provider.OpenableColumns
import java.io.File

/** What a share or the tile wants to send: files by URI, and/or inline text, and/or a link. One payload is one `drop_offer`. */
data class DropPayload(val uris: List<Uri> = emptyList(), val text: String? = null, val url: String? = null)

object Share {
    /** A shared string that is only an http(s) link becomes `url`; anything else is `text`. Blank is nothing. */
    fun classify(raw: String?): Pair<String?, String?> {
        if (raw.isNullOrBlank()) return null to null
        val link = raw.trim()
        return if (!link.any(Char::isWhitespace) && DropSession.safeUrl(link) != null) null to link else raw to null
    }

    /** Name and size of a content or file URI. Opening it is the caller's job via [Source.open]. */
    fun source(resolver: ContentResolver, uri: Uri, checkCancelled: () -> Unit): Source {
        var name: String? = null
        var size = -1L
        if (uri.scheme == "file") File(uri.path!!).let { name = it.name; size = it.length() }
        else resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use {
            if (it.moveToFirst()) {
                name = it.getString(0)
                if (!it.isNull(1)) size = it.getLong(1)
            }
        }
        if (size < 0) size = resolver.openAssetFileDescriptor(uri, "r")?.use { it.length } ?: -1
        if (size < 0) {
            size = resolver.openInputStream(uri)?.use { input ->
                var length = 0L
                val buffer = ByteArray(1 shl 16)
                while (true) {
                    checkCancelled()
                    val read = input.read(buffer)
                    if (read < 0) break
                    length += read
                }
                length
            } ?: throw TransferException("cannot read $uri")
        }
        return Source(name ?: uri.lastPathSegment ?: "file", size) { resolver.openInputStream(uri) ?: throw TransferException("cannot read $uri") }
    }
}
