package com.tenasia.orbit.net

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.os.ParcelUuid
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.withTimeoutOrNull
import orbit.protocol.PairingUri
import java.util.UUID

internal data class BluetoothMac(val device: BluetoothDevice, val name: String)

private val serviceId = UUID.fromString("781D997A-5160-46D1-ABCA-B35B7928F44E")
private val endpointId = UUID.fromString("781D997B-5160-46D1-ABCA-B35B7928F44E")

/** A BLE endpoint is untrusted until the person compares the fingerprint and completes Wi-Fi pairing. */
internal fun parseBluetoothEndpoint(value: ByteArray): PairingUri? {
    if (value.size > 384) return null
    val hint = value.toString(Charsets.UTF_8)
    if (hint.substringAfter('?').split('&').any { it.substringBefore('=') == "code" }) return null
    val endpoint = PairingUri.parse("$hint&code=000000") ?: return null
    if (!runCatching { UUID.fromString(endpoint.id).toString().equals(endpoint.id, ignoreCase = true) }.getOrDefault(false)) return null
    val octets = endpoint.host.split('.').map { part ->
        part.toIntOrNull()?.takeIf { it in 0..255 && it.toString() == part } ?: return null
    }
    if (octets.size != 4) return null
    val privateAddress = when (octets[0]) {
        10 -> true
        172 -> octets[1] in 16..31
        192 -> octets[1] == 168
        else -> false
    }
    return endpoint.takeIf { privateAddress }
}

@SuppressLint("MissingPermission") // NearbyPairing starts these only after both permissions are granted.
internal fun scanForBluetoothMacs(context: Context) = callbackFlow {
    val scanner = context.getSystemService(BluetoothManager::class.java)?.adapter?.bluetoothLeScanner
    if (scanner == null) {
        close(IllegalStateException("Turn on Bluetooth to find your Mac."))
        return@callbackFlow
    }
    val callback = object : ScanCallback() {
        override fun onScanResult(callbackType: Int, result: ScanResult) {
            trySend(BluetoothMac(result.device, result.scanRecord?.deviceName ?: "Nearby Mac"))
        }
        override fun onScanFailed(errorCode: Int) {
            close(IllegalStateException("Bluetooth search failed ($errorCode)."))
        }
    }
    scanner.startScan(
        listOf(ScanFilter.Builder().setServiceUuid(ParcelUuid(serviceId)).build()),
        ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build(), callback,
    )
    awaitClose { runCatching { scanner.stopScan(callback) } }
}

@SuppressLint("MissingPermission")
@Suppress("DEPRECATION", "OVERRIDE_DEPRECATION") // Android 12 still delivers the older read callback.
internal suspend fun readBluetoothEndpoint(context: Context, device: BluetoothDevice): PairingUri? = withTimeoutOrNull(10_000) {
    val value = CompletableDeferred<ByteArray?>()
    val gatt = device.connectGatt(context, false, object : BluetoothGattCallback() {
        override fun onConnectionStateChange(gatt: BluetoothGatt, status: Int, newState: Int) {
            if (status != BluetoothGatt.GATT_SUCCESS || newState == BluetoothProfile.STATE_DISCONNECTED) value.complete(null)
            else if (newState == BluetoothProfile.STATE_CONNECTED && !gatt.requestMtu(512) && !gatt.discoverServices()) value.complete(null)
        }

        override fun onMtuChanged(gatt: BluetoothGatt, mtu: Int, status: Int) {
            if (!gatt.discoverServices()) value.complete(null)
        }

        override fun onServicesDiscovered(gatt: BluetoothGatt, status: Int) {
            val endpoint = gatt.getService(serviceId)?.getCharacteristic(endpointId)
            if (status != BluetoothGatt.GATT_SUCCESS || endpoint == null || !gatt.readCharacteristic(endpoint)) value.complete(null)
        }

        override fun onCharacteristicRead(gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic, status: Int) {
            value.complete(characteristic.value?.takeIf { status == BluetoothGatt.GATT_SUCCESS })
        }

        override fun onCharacteristicRead(gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic, bytes: ByteArray, status: Int) {
            value.complete(bytes.takeIf { status == BluetoothGatt.GATT_SUCCESS })
        }
    }, BluetoothDevice.TRANSPORT_LE) ?: return@withTimeoutOrNull null
    try {
        value.await()?.let(::parseBluetoothEndpoint)
    } finally {
        gatt.close()
    }
}
