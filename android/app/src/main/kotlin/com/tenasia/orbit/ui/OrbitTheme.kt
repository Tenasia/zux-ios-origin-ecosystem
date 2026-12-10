package com.tenasia.orbit.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

private val light = lightColorScheme(
    primary = Color(0xFF1859BA), onPrimary = Color.White,
    primaryContainer = Color(0xFFDEEAFF), onPrimaryContainer = Color(0xFF173B6C),
    secondaryContainer = Color(0xFFE3ECFA), onSecondaryContainer = Color(0xFF253F66),
    background = Color(0xFFF1F5FC), onBackground = Color(0xFF18273D),
    surface = Color(0xFFFCFDFF), onSurface = Color(0xFF18273D),
    surfaceVariant = Color(0xFFE8EFF9), onSurfaceVariant = Color(0xFF465771),
    outlineVariant = Color(0xFFC4D0E1),
)
private val dark = darkColorScheme(
    primary = Color(0xFFA9C9FF), onPrimary = Color(0xFF102C57),
    primaryContainer = Color(0xFF203C65), onPrimaryContainer = Color(0xFFDCE9FF),
    secondaryContainer = Color(0xFF243A58), onSecondaryContainer = Color(0xFFD8E7FF),
    background = Color(0xFF0C1625), onBackground = Color(0xFFE8F0FF),
    surface = Color(0xFF152336), onSurface = Color(0xFFE8F0FF),
    surfaceVariant = Color(0xFF203148), onSurfaceVariant = Color(0xFFBACAE1),
    outlineVariant = Color(0xFF3C506B),
)

@Composable
internal fun OrbitTheme(content: @Composable () -> Unit) {
    MaterialTheme(colorScheme = if (isSystemInDarkTheme()) dark else light, content = content)
}

@Composable
internal fun OrbitTitle(title: String) {
    Text(title, Modifier.semantics { heading() }, style = MaterialTheme.typography.displaySmall.copy(
        fontWeight = FontWeight.SemiBold, letterSpacing = (-1.35).sp,
    ))
}

@Composable
internal fun OrbitSection(title: String) {
    Text(title, Modifier.semantics { heading() }, style = MaterialTheme.typography.titleMedium,
        fontWeight = FontWeight.SemiBold)
}

@Composable
internal fun OrbitCard(content: @Composable ColumnScope.() -> Unit) {
    val colors = MaterialTheme.colorScheme
    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = RoundedCornerShape(28.dp),
        color = colors.surface,
        border = BorderStroke(1.dp, colors.outlineVariant.copy(alpha = .65f)),
    ) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp), content = content)
    }
}
