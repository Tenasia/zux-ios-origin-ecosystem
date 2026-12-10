package com.tenasia.orbit.net

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import orbit.protocol.toHex
import java.math.BigInteger
import java.net.Socket
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.Principal
import java.security.PrivateKey
import java.security.cert.X509Certificate
import java.security.spec.ECGenParameterSpec
import java.util.Date
import java.util.UUID
import javax.net.ssl.X509ExtendedKeyManager
import javax.security.auth.x500.X500Principal

/** Long-term TLS identity: a P-256 key in AndroidKeyStore (never exportable) and the self-signed cert Keystore generated for it. */
class Identity(private val privateKey: PrivateKey, private val chain: Array<X509Certificate>) {
    /** SHA-256 of the certificate DER (32 bytes). */
    val fingerprint: ByteArray = MessageDigest.getInstance("SHA-256").digest(chain[0].encoded)
    val fingerprintHex: String get() = fingerprint.toHex()

    /** Presents our certificate as a client (control connection, outgoing file stream) and as the server of an incoming file stream. */
    val keyManager = object : X509ExtendedKeyManager() {
        override fun getClientAliases(keyType: String?, issuers: Array<Principal>?) = arrayOf(ALIAS)
        override fun chooseClientAlias(keyType: Array<String>?, issuers: Array<Principal>?, socket: Socket?) = ALIAS
        override fun getServerAliases(keyType: String?, issuers: Array<Principal>?): Array<String>? = arrayOf(ALIAS)
        override fun chooseServerAlias(keyType: String?, issuers: Array<Principal>?, socket: Socket?): String? = ALIAS // file-stream listener (A3)
        override fun getCertificateChain(alias: String?) = if (alias == ALIAS) chain else null
        override fun getPrivateKey(alias: String?) = if (alias == ALIAS) privateKey else null
    }

    companion object {
        const val ALIAS = "orbit-identity"
        private const val PROVIDER = "AndroidKeyStore"

        fun loadOrCreate(): Identity {
            val ks = KeyStore.getInstance(PROVIDER).apply { load(null) }
            if (!ks.containsAlias(ALIAS)) generate()
            val chain = ks.getCertificateChain(ALIAS).map { it as X509Certificate }.toTypedArray()
            return Identity(ks.getKey(ALIAS, null) as PrivateKey, chain)
        }

        private fun generate() {
            val now = System.currentTimeMillis()
            val spec = KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_SIGN or KeyProperties.PURPOSE_VERIFY)
                .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                // NONE is what the TLS stack uses to sign with a Keystore key; SHA256 signs the self-signed cert itself.
                .setDigests(KeyProperties.DIGEST_SHA256, KeyProperties.DIGEST_NONE)
                .setCertificateSubject(X500Principal("CN=Orbit ${UUID.randomUUID()}"))
                .setCertificateSerialNumber(BigInteger.valueOf(now))
                .setCertificateNotBefore(Date(now - 3_600_000L))
                .setCertificateNotAfter(Date(now + 10 * 365 * 86_400_000L))
                .build()
            KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, PROVIDER).apply { initialize(spec) }.generateKeyPair()
        }
    }
}
