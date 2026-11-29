package com.tenasia.orbit

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.material3.Button
import androidx.compose.material3.Text
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.tenasia.orbit.update.Updater

class MainActivity : ComponentActivity() {
    private lateinit var updater: Updater

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge() // dark status-bar icons on the light background
        super.onCreate(savedInstanceState)
        updater = Updater(applicationContext)
        updater.checkIfDue()
        com.tenasia.orbit.service.OrbitService.start(this)
        val kind = if (resources.configuration.smallestScreenWidthDp >= 600) "tablet" else "phone"
        setContent {
            Column(
                Modifier.fillMaxSize().safeDrawingPadding().padding(24.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Text("Orbit")
                Text("Version ${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})")
                Text("Kind: $kind")
                Text(updater.status.value)
                Button(onClick = { updater.check() }) { Text("Check for updates") }
                updater.available.value?.let { f ->
                    Button(onClick = { updater.install(this@MainActivity, f) }) { Text("Update to ${f.versionName}") }
                }
            }
        }
    }
}
