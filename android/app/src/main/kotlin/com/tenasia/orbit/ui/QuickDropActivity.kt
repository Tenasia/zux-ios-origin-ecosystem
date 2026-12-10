package com.tenasia.orbit.ui

import android.Manifest
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ContentResolver
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.MediaStore
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Button
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.core.os.bundleOf
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * What the "Drop to Mac" tile opens: send the newest screenshot (needs READ_MEDIA_IMAGES, asked for here, on a tap) or type or paste
 * text. Reading the clipboard happens only from this foreground activity, on the Paste tap. The result goes through [ShareActivity].
 */
class QuickDropActivity : ComponentActivity() {
    private var screenshotJob: Job? = null
    private val photoPermission get() =
        if (Build.VERSION.SDK_INT >= 33) Manifest.permission.READ_MEDIA_IMAGES else Manifest.permission.READ_EXTERNAL_STORAGE

    private fun granted(permission: String) =
        ContextCompat.checkSelfPermission(this, permission) == PackageManager.PERMISSION_GRANTED

    private fun canReadScreenshots() = granted(photoPermission) ||
        (Build.VERSION.SDK_INT >= 34 && granted(Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED))

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContent {
            var text by remember { mutableStateOf("") }
            var partialAccess by remember { mutableStateOf(canReadScreenshots() && !granted(photoPermission)) }
            val ask = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
                partialAccess = canReadScreenshots() && !granted(photoPermission)
                if (canReadScreenshots()) sendScreenshot()
                else Toast.makeText(this, "Screenshots need photo access", Toast.LENGTH_SHORT).show()
            }
            Column(Modifier.padding(24.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text("Drop to Mac")
                Button(onClick = {
                    if (canReadScreenshots()) sendScreenshot()
                    else ask.launch(
                        if (Build.VERSION.SDK_INT >= 34) arrayOf(photoPermission, Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED)
                        else arrayOf(photoPermission),
                    )
                }) { Text("Send newest screenshot") }
                if (Build.VERSION.SDK_INT >= 34 && partialAccess) {
                    OutlinedButton(onClick = {
                        ask.launch(arrayOf(photoPermission, Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED))
                    }) { Text("Change photo access") }
                }
                OutlinedTextField(text, { text = it }, label = { Text("Text or link") })
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedButton(onClick = {
                        text = getSystemService(ClipboardManager::class.java).primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(this@QuickDropActivity)?.toString().orEmpty()
                    }) { Text("Paste") }
                    Button(enabled = text.isNotBlank(), onClick = { share(Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text)) }) { Text("Send text") }
                }
            }
        }
    }

    private fun sendScreenshot() {
        if (screenshotJob?.isActive == true) return
        screenshotJob = lifecycleScope.launch {
            val uri = withContext(Dispatchers.IO) {
                try {
                    newestScreenshot()
                } catch (_: SecurityException) {
                    null
                }
            }
            if (uri == null) {
                Toast.makeText(this@QuickDropActivity, "No accessible screenshot found", Toast.LENGTH_SHORT).show()
                return@launch
            }
            share(Intent(Intent.ACTION_SEND).setType("image/*").putExtra(Intent.EXTRA_STREAM, uri)
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                .apply { clipData = ClipData.newRawUri("", uri) })
        }
    }

    private fun newestScreenshot(): Uri? {
        val collection = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val args = bundleOf(
            ContentResolver.QUERY_ARG_SORT_COLUMNS to arrayOf(MediaStore.Images.Media.DATE_ADDED, MediaStore.Images.Media._ID),
            ContentResolver.QUERY_ARG_SORT_DIRECTION to ContentResolver.QUERY_SORT_DIRECTION_DESCENDING,
        )
        return contentResolver.query(
            collection,
            arrayOf(MediaStore.Images.Media._ID, MediaStore.Images.Media.DISPLAY_NAME, MediaStore.Images.Media.RELATIVE_PATH),
            args, null,
        )?.use {
            while (it.moveToNext()) {
                val name = it.getString(1).orEmpty()
                val path = it.getString(2).orEmpty()
                if (path.contains("screenshot", ignoreCase = true) || name.startsWith("Screenshot", ignoreCase = true)) {
                    return@use Uri.withAppendedPath(collection, it.getLong(0).toString())
                }
            }
            null
        }
    }

    private fun share(i: Intent) { startActivity(i.setClass(this, ShareActivity::class.java)); finish() }
}
