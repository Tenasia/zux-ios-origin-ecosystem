package com.tenasia.orbit.update

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class UpdateLogicTest {
    private val hash = "a".repeat(64)
    private fun feed(code: Int = 5, url: String = "https://x/y.apk", min: Int = 29) =
        """{"versionCode":$code,"versionName":"1.0","url":"$url","sha256":"$hash","minSdk":$min,"extra":1}"""

    @Test fun parsesValidFeedIgnoringUnknownKeys() = assertEquals(5, parseFeed(feed())?.versionCode)
    @Test fun rejectsMalformedJson() { assertNull(parseFeed("not json")); assertNull(parseFeed("{}")) }
    @Test fun rejectsNonHttpsUrl() = assertNull(parseFeed(feed(url = "http://x/y.apk")))
    @Test fun rejectsBadHashLength() = assertNull(parseFeed(feed().replace(hash, "abc")))
    @Test fun higherVersionIsNewer() = assertTrue(isNewer(assertNotNull(parseFeed(feed(5))), 4, 36))
    @Test fun equalOrLowerIsNotNewer() {
        val f = assertNotNull(parseFeed(feed(5)))
        assertFalse(isNewer(f, 5, 36)); assertFalse(isNewer(f, 6, 36))
    }
    @Test fun minSdkAboveDeviceIsNotNewer() = assertFalse(isNewer(assertNotNull(parseFeed(feed(5, min = 40))), 4, 36))
    @Test fun sha256KnownVector() =
        assertEquals("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", sha256Hex("abc".toByteArray()))
    @Test fun hashMismatchRejected() {
        assertTrue(hashMatches(sha256Hex("abc".toByteArray()).uppercase(), sha256Hex("abc".toByteArray())))
        assertFalse(hashMatches(sha256Hex("abd".toByteArray()), sha256Hex("abc".toByteArray())))
    }
}
