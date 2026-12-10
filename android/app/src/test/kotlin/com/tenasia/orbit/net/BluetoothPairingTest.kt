package com.tenasia.orbit.net

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull

class BluetoothPairingTest {
    private val fingerprint = "ab".repeat(32)
    private val hint = "orbit://pair?id=9247c599-2914-429b-b840-b39d57733e8f&host=192.168.1.12&port=12345&fp=$fingerprint"

    @Test fun acceptsLocalEndpointWithoutACode() {
        val endpoint = assertNotNull(parseBluetoothEndpoint(hint.encodeToByteArray()))
        assertEquals("192.168.1.12", endpoint.host)
        assertEquals(fingerprint, endpoint.fp)
    }

    @Test fun rejectsPublicOrMalformedEndpointsAndAdvertisedCodes() {
        assertNull(parseBluetoothEndpoint(hint.replace("192.168.1.12", "8.8.8.8").encodeToByteArray()))
        assertNull(parseBluetoothEndpoint(hint.replace("192.168.1.12", "mac.local").encodeToByteArray()))
        assertNull(parseBluetoothEndpoint(hint.replace("12345", "65536").encodeToByteArray()))
        assertNull(parseBluetoothEndpoint(hint.replace(fingerprint, "bad-pin").encodeToByteArray()))
        assertNull(parseBluetoothEndpoint("$hint&code=123456".encodeToByteArray()))
    }
}
