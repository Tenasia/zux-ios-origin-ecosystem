package com.tenasia.orbit

import android.content.Context
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.material3.Button
import androidx.compose.material3.Text
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import com.tenasia.orbit.service.OrbitService
import com.tenasia.orbit.ui.HomeScreen
import com.tenasia.orbit.ui.Onboarding
import com.tenasia.orbit.ui.QrPairing
import com.tenasia.orbit.ui.QrScanner
import com.tenasia.orbit.update.Updater

private enum class Screen { Home, Setup, Scan }

class MainActivity : ComponentActivity() {
    private lateinit var updater: Updater

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge() // dark status-bar icons on the light background
        super.onCreate(savedInstanceState)
        updater = Updater(applicationContext)
        updater.checkIfDue()
        OrbitService.start(this)
        val prefs = getSharedPreferences("orbit", Context.MODE_PRIVATE)
        val hub = orbit.hub
        val kind = orbit.kind.wire
        setContent {
            var screen by remember { mutableStateOf(if (prefs.getBoolean("onboarded", false)) Screen.Home else Screen.Setup) }
            var scanned by remember { mutableStateOf<String?>(null) }
            BackHandler(screen != Screen.Home) { screen = Screen.Home }
            Column(Modifier.fillMaxSize().safeDrawingPadding()) {
                when (screen) {
                    Screen.Home -> HomeScreen(hub, onScan = { screen = Screen.Scan }, onSetup = { screen = Screen.Setup }, header = {
                        Text("Orbit")
                        Text("Version ${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE}), $kind")
                        Text(updater.status.value)
                        Button(onClick = { updater.check() }) { Text("Check for updates") }
                        updater.available.value?.let { f -> Button(onClick = { updater.install(this@MainActivity, f) }) { Text("Update to ${f.versionName}") } }
                    })
                    Screen.Setup -> Onboarding(onDone = { prefs.edit().putBoolean("onboarded", true).apply(); screen = Screen.Home })
                    Screen.Scan -> if (scanned == null) QrScanner(onText = { scanned = it }, onCancel = { screen = Screen.Home })
                }
                scanned?.let { QrPairing(hub, it, onDone = { scanned = null; screen = Screen.Home }) }
            }
        }
    }
}
