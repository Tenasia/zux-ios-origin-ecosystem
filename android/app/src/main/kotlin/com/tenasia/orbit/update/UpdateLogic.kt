package com.tenasia.orbit.update

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.security.MessageDigest

@Serializable
data class Feed(
    val versionCode: Int,
    val versionName: String,
    val url: String,
    val sha256: String,
    val minSdk: Int = 29,
)

private val json = Json { ignoreUnknownKeys = true }

/** Parses android.json; null if malformed or the APK url is not https. */
fun parseFeed(text: String): Feed? {
    val f = try { json.decodeFromString<Feed>(text) } catch (e: Exception) { return null }
    return f.takeIf { it.url.startsWith("https://") && it.sha256.length == 64 }
}

fun isNewer(feed: Feed, installedCode: Int, deviceSdk: Int): Boolean =
    feed.versionCode > installedCode && feed.minSdk <= deviceSdk

fun sha256Hex(bytes: ByteArray): String =
    MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

fun hashMatches(actualHex: String, expectedHex: String): Boolean =
    actualHex.equals(expectedHex, ignoreCase = true)
