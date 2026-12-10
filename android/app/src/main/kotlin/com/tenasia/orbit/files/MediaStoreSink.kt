package com.tenasia.orbit.files

import android.content.ContentResolver
import android.content.ContentValues
import android.net.Uri
import android.os.Environment
import android.provider.MediaStore
import android.webkit.MimeTypeMap
import orbit.protocol.FileName
import java.io.OutputStream
import java.util.UUID

/**
 * Receives into `Download/Orbit/` through MediaStore (no storage permission on API 29+). The file is a pending, hidden
 * `.<uuid>.orbitpart` until [finish] renames it, so a half-received file is never visible as a real download.
 */
class MediaStoreSink(private val resolver: ContentResolver) : FileSink {
    private val uri: Uri = resolver.insert(DOWNLOADS, ContentValues().apply {
        put(MediaStore.Downloads.DISPLAY_NAME, ".${UUID.randomUUID()}.orbitpart")
        put(MediaStore.Downloads.MIME_TYPE, "application/octet-stream")
        put(MediaStore.Downloads.RELATIVE_PATH, RELATIVE)
        put(MediaStore.Downloads.IS_PENDING, 1)
    }) ?: throw TransferException("cannot create a file in $RELATIVE")
    private val out: OutputStream = try {
        resolver.openOutputStream(uri) ?: throw TransferException("cannot open $uri")
    } catch (e: Exception) {
        runCatching { resolver.delete(uri, null, null) }
        throw e
    }

    override fun write(buf: ByteArray, off: Int, len: Int) = out.write(buf, off, len)

    override fun finish(sanitizedName: String): String {
        out.close()
        for (i in 0 until 10_000) {
            val candidate = FileName.numbered(sanitizedName, i)
            if (exists(candidate)) continue
            val ext = candidate.substringAfterLast('.', "").lowercase()
            val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "application/octet-stream"
            val updated = resolver.update(uri, ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, candidate)
                put(MediaStore.Downloads.MIME_TYPE, mime)
                put(MediaStore.Downloads.IS_PENDING, 0)
            }, null, null)
            if (updated != 1) throw TransferException("cannot publish $candidate")
            return uri.toString()
        }
        throw TransferException("too many name collisions")
    }

    override fun abort() { runCatching { out.close() }; runCatching { resolver.delete(uri, null, null) } }

    private fun exists(name: String): Boolean = resolver.query(
        DOWNLOADS, arrayOf(MediaStore.Downloads._ID),
        "${MediaStore.Downloads.DISPLAY_NAME}=? AND ${MediaStore.Downloads.RELATIVE_PATH}=?", arrayOf(name, RELATIVE), null,
    )?.use { it.count > 0 } ?: false

    companion object {
        private val DOWNLOADS = MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        private val RELATIVE = Environment.DIRECTORY_DOWNLOADS + "/Orbit/"
    }
}
