package com.tenasia.orbit

import android.Manifest
import android.app.Activity
import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.withFrameNanos
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.Alignment
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import com.tenasia.orbit.media.CaptureMode
import com.tenasia.orbit.net.Link
import com.tenasia.orbit.service.OrbitService
import com.tenasia.orbit.ui.HomeScreen
import com.tenasia.orbit.ui.Onboarding
import com.tenasia.orbit.ui.OrbitCard
import com.tenasia.orbit.ui.OrbitSection
import com.tenasia.orbit.ui.OrbitTheme
import com.tenasia.orbit.ui.QrPairing
import com.tenasia.orbit.ui.QrScanner
import com.tenasia.orbit.ui.ShareActivity
import com.tenasia.orbit.update.Updater

private enum class Screen { Home, Setup, Scan }

class MainActivity : ComponentActivity() {
    private lateinit var updater: Updater
    private var captureMode: CaptureMode? = null
    private var captureMac: String? = null
    private var captureControl = false
    private var showBenchmark by mutableStateOf(false)

    private val captureConsent = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        val mode = captureMode
        val mac = captureMac
        val control = captureControl
        captureControl = false
        captureMode = null
        captureMac = null
        val consent = result.data
        if (result.resultCode != Activity.RESULT_OK || consent == null || mode == null || mac == null) return@registerForActivityResult
        val bounds = if (Build.VERSION.SDK_INT >= 30) windowManager.maximumWindowMetrics.bounds else null
        val metrics = resources.displayMetrics
        runCatching { OrbitService.project(this, consent, mode, mac, bounds?.width() ?: metrics.widthPixels, bounds?.height() ?: metrics.heightPixels, control) }
            .onFailure { orbit.media.reportError(it.message ?: "Could not start capture") }
    }

    private val recordPermission = registerForActivityResult(ActivityResultContracts.RequestPermission()) { allowed ->
        if (allowed) requestProjection()
        else {
            captureMode = null
            captureMac = null
            orbit.media.reportError("Audio playback capture needs the Android audio permission")
        }
    }

    private fun startCapture(mode: CaptureMode, mac: String, control: Boolean) {
        if (captureMode != null || orbit.media.state.value.capture != null) return
        if (orbit.hub.status.value[mac]?.link != Link.Online) {
            orbit.media.reportError("The selected Mac is offline")
            return
        }
        if (control && !com.tenasia.orbit.media.OrbitControlService.available) {
            orbit.media.reportError("Enable Orbit remote control in Android Accessibility, then return and tap Mirror & control again")
            startActivity(Intent(android.provider.Settings.ACTION_ACCESSIBILITY_SETTINGS))
            return
        }
        captureControl = control
        captureMode = mode
        captureMac = mac
        if (mode == CaptureMode.AUDIO && ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            recordPermission.launch(Manifest.permission.RECORD_AUDIO)
        } else {
            requestProjection()
        }
    }

    private fun requestProjection() {
        val projection = getSystemService(MediaProjectionManager::class.java)
        val request = if (captureControl && Build.VERSION.SDK_INT >= 34) {
            projection.createScreenCaptureIntent(android.media.projection.MediaProjectionConfig.createConfigForDefaultDisplay())
        } else {
            projection.createScreenCaptureIntent()
        }
        captureConsent.launch(request)
    }

    private fun handleAction(intent: Intent) {
        val mode = when (intent.action) {
            OrbitService.OPEN_AUDIO_CONSENT -> CaptureMode.AUDIO
            "com.tenasia.orbit.DEBUG_OPEN_SCREEN_CONSENT" -> if (BuildConfig.DEBUG) CaptureMode.SCREEN else return
            else -> return
        }
        if (BuildConfig.DEBUG && intent.action == "com.tenasia.orbit.DEBUG_OPEN_SCREEN_CONSENT") {
            showBenchmark = intent.getBooleanExtra("benchmark", false)
        }
        intent.action = null
        val benchmarkControl = showBenchmark && intent.getBooleanExtra("benchmarkControl", false)
        intent.getStringExtra("mac")?.let { startCapture(mode, it, benchmarkControl) }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleAction(intent)
    }

    override fun onSaveInstanceState(outState: Bundle) {
        outState.putString("pending_capture_mode", captureMode?.name)
        outState.putString("pending_capture_mac", captureMac)
        outState.putBoolean("pending_capture_control", captureControl)
        super.onSaveInstanceState(outState)
    }

    private val pickFiles = registerForActivityResult(ActivityResultContracts.GetMultipleContents()) { uris ->
        if (uris.isEmpty()) return@registerForActivityResult
        // ShareActivity needs its own read grant on what the picker returned.
        startActivity(Intent(this, ShareActivity::class.java).setAction(Intent.ACTION_SEND_MULTIPLE)
            .putParcelableArrayListExtra(Intent.EXTRA_STREAM, ArrayList(uris))
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            .apply {
                clipData = ClipData.newRawUri("", uris.first()).also { clips ->
                    uris.drop(1).forEach { clips.addItem(ClipData.Item(it)) }
                }
            })
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        captureMode = savedInstanceState?.getString("pending_capture_mode")?.let(CaptureMode::valueOf)
        captureMac = savedInstanceState?.getString("pending_capture_mac")
        captureControl = savedInstanceState?.getBoolean("pending_capture_control") == true
        updater = Updater(applicationContext)
        updater.checkIfDue()
        OrbitService.start(this)
        val prefs = getSharedPreferences("orbit", Context.MODE_PRIVATE)
        val hub = orbit.hub
        setContent {
            var screen by remember { mutableStateOf(if (prefs.getBoolean("onboarded", false)) Screen.Home else Screen.Setup) }
            var scanned by remember { mutableStateOf<String?>(null) }
            var offerAudio by remember { mutableStateOf(prefs.getBoolean("offer_audio_on_connect", true)) }
            var promptedMac by rememberSaveable { mutableStateOf<String?>(null) }
            val status by hub.status.collectAsState()
            val lifecycleState by lifecycle.currentStateFlow.collectAsState()
            val audioMac = status.values.singleOrNull()?.takeIf {
                it.link == Link.Online && hub.connection(it.mac.id)?.capabilities?.contains("audio_rx") == true
            }?.mac?.id
            LaunchedEffect(screen, lifecycleState, offerAudio, audioMac) {
                // Android can start playback capture only after the visible system consent flow.
                if (offerAudio && screen == Screen.Home && lifecycleState == Lifecycle.State.RESUMED &&
                    !showBenchmark && audioMac != null && promptedMac != audioMac) {
                    promptedMac = audioMac
                    startCapture(CaptureMode.AUDIO, audioMac, false)
                }
            }
            BackHandler(screen != Screen.Home) { screen = Screen.Home }
            OrbitTheme {
                Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
                    Column(Modifier.fillMaxSize().safeDrawingPadding()) {
                        if (showBenchmark && BuildConfig.DEBUG) {
                            MirrorBenchmark {
                                orbit.media.stopCapture()
                                showBenchmark = false
                            }
                        } else when (screen) {
                            Screen.Home -> HomeScreen(
                                hub, orbit.transfers, orbit.media, orbit.desk,
                                onCapture = { mode, mac, control ->
                                    promptedMac = mac
                                    startCapture(mode, mac, control)
                                },
                                onScan = { screen = Screen.Scan },
                                onSetup = { screen = Screen.Setup },
                                onSendFiles = { pickFiles.launch("*/*") },
                            )
                            Screen.Setup -> Onboarding(onDone = {
                                prefs.edit().putBoolean("onboarded", true).apply()
                                screen = Screen.Home
                            }) {
                                OrbitCard {
                                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                                        Column(Modifier.weight(1f)) {
                                            OrbitSection("Send audio on connect")
                                            Text("Orbit asks to share device audio when your Mac is online.",
                                                style = MaterialTheme.typography.bodyMedium,
                                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                                        }
                                        Switch(checked = offerAudio, onCheckedChange = {
                                            offerAudio = it
                                            prefs.edit().putBoolean("offer_audio_on_connect", it).apply()
                                        }, modifier = Modifier.semantics { contentDescription = "Send audio on connect" })
                                    }
                                }
                                OrbitCard {
                                    OrbitSection("App updates")
                                    Text("Version ${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})")
                                    Text(updater.status.value, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                    Button(onClick = { updater.check() }) { Text("Check for updates") }
                                    updater.available.value?.let { firmware ->
                                        Button(onClick = { updater.install(this@MainActivity, firmware) }) {
                                            Text("Update to ${firmware.versionName}")
                                        }
                                    }
                                }
                            }
                            Screen.Scan -> if (scanned == null) QrScanner(onText = { scanned = it }, onCancel = { screen = Screen.Home })
                        }
                        scanned?.let { QrPairing(hub, it, onDone = { scanned = null; screen = Screen.Home }) }
                    }
                }
            }
        }
        handleAction(intent)
    }
}

/** A continuously moving, synthetic screen for measuring capture without sharing personal content. */
@Composable
private fun MirrorBenchmark(onDone: () -> Unit) {
    val frame = remember { mutableLongStateOf(0) }
    var tapped by remember { mutableStateOf(false) }
    var keyboardTest by remember { mutableStateOf("") }
    LaunchedEffect(Unit) {
        while (true) withFrameNanos { frame.longValue = it }
    }
    Text("Orbit motion test")
    Canvas(Modifier.fillMaxWidth().height(440.dp).clickable { tapped = !tapped }) {
        val phase = (frame.longValue / 8_000_000 % 500) / 500f
        drawRect(if (tapped) Color(0xFF622342) else Color(0xFF142134))
        for (index in 0..9) {
            val x = ((phase + index * 0.12f) % 1f) * size.width
            drawCircle(if (index % 2 == 0) Color(0xFFFFAD35) else Color(0xFF65C9FF),
                radius = size.width * 0.055f, center = Offset(x, (index + 1) * size.height / 11))
        }
        val stamp = ((frame.longValue / 1_000_000 and 0x00FF_FFFF) shl 1 or if (tapped) 1 else 0).toInt()
        val cellWidth = size.width / 32
        val rowHeight = size.height / 24
        for ((row, value) in listOf(0xD66AA659u.toInt(), stamp, stamp.inv()).withIndex()) {
            for (column in 0..31) {
                drawRect(if (value ushr (31 - column) and 1 == 1) Color.White else Color.Black,
                    topLeft = Offset(column * cellWidth, row * rowHeight), size = Size(cellWidth, rowHeight))
            }
        }
    }
    OutlinedTextField(keyboardTest, { keyboardTest = it }, singleLine = true, label = { Text("Keyboard test") })
    Button(onClick = onDone) { Text("Finish test") }
}
