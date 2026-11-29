package com.tenasia.orbit.ui

import android.Manifest
import android.content.pm.PackageManager
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Button
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.MultiFormatReader
import com.google.zxing.NotFoundException
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.common.HybridBinarizer
import java.util.concurrent.Executors

/** Decodes a QR from an 8-bit luminance image (row-major, [width] x [height]); null if none is found. Pure ZXing, no Android. */
fun decodeQr(luma: ByteArray, width: Int, height: Int): String? {
    val reader = MultiFormatReader().apply {
        setHints(mapOf(DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE), DecodeHintType.TRY_HARDER to true))
    }
    return try {
        reader.decodeWithState(BinaryBitmap(HybridBinarizer(PlanarYUVLuminanceSource(luma, width, height, 0, 0, width, height, false)))).text
    } catch (e: NotFoundException) { null } finally { reader.reset() }
}

private fun ImageProxy.lumaOrNull(): Pair<ByteArray, Int>? {
    val plane = planes.firstOrNull() ?: return null
    val buf = plane.buffer; val stride = plane.rowStride
    val out = ByteArray(width * height)
    for (row in 0 until height) { buf.position(row * stride); buf.get(out, row * width, width) }
    return out to width
}

/** Camera preview that reports the first decoded QR text. Asks for the CAMERA permission itself (a system dialog). */
@Composable
fun QrScanner(onText: (String) -> Unit, onCancel: () -> Unit) {
    val context = LocalContext.current
    var granted by remember { mutableStateOf(ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) }
    var denied by remember { mutableStateOf(false) }
    val request = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted = it; denied = !it }
    LaunchedEffect(Unit) { if (!granted) request.launch(Manifest.permission.CAMERA) }
    DisposableEffect(Unit) { onDispose { runCatching { ProcessCameraProvider.getInstance(context).get().unbindAll() } } }

    Column(Modifier.fillMaxSize()) {
        if (granted) {
            val owner = LocalLifecycleOwner.current
            AndroidView(modifier = Modifier.weight(1f).fillMaxWidth(), factory = { ctx ->
                PreviewView(ctx).also { view ->
                    val future = ProcessCameraProvider.getInstance(ctx)
                    future.addListener({
                        val provider = future.get()
                        val preview = Preview.Builder().build().also { it.surfaceProvider = view.surfaceProvider }
                        val analysis = ImageAnalysis.Builder().setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST).build()
                        var done = false
                        analysis.setAnalyzer(Executors.newSingleThreadExecutor()) { image ->
                            image.use { img ->
                                if (done) return@use
                                img.lumaOrNull()?.let { (y, w) -> decodeQr(y, w, img.height) }?.let { text ->
                                    done = true
                                    ContextCompat.getMainExecutor(ctx).execute { onText(text) }
                                }
                            }
                        }
                        provider.unbindAll()
                        provider.bindToLifecycle(owner, CameraSelector.DEFAULT_BACK_CAMERA, preview, analysis)
                    }, ContextCompat.getMainExecutor(ctx))
                }
            })
        } else {
            Text(if (denied) "Camera permission was denied. Use \"Enter code\" instead, or allow the camera for Orbit in app settings."
                else "Waiting for camera permission", Modifier.weight(1f).padding(24.dp))
        }
        Button(onClick = onCancel, modifier = Modifier.padding(16.dp)) { Text("Cancel") }
    }
}
