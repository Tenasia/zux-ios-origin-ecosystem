package com.tenasia.orbit.net

import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.security.MessageDigest
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket
import javax.net.ssl.X509TrustManager

/** The Mac presented a certificate other than the pinned one. */
class PinMismatchException : IOException("certificate does not match the pinned fingerprint")

class TlsLink(val socket: SSLSocket, val peerFp: ByteArray)

object Tls {
    fun sha256(b: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(b)

    /**
     * Mutual TLS 1.3 client. [accept] decides from the Mac's leaf-cert SHA-256 whether to proceed: pairing passes
     * `{ true }` (or a QR check), normal operation pins the stored fingerprint. Blocking; call on an IO thread.
     */
    fun connect(identity: Identity, host: InetAddress, port: Int, accept: (ByteArray) -> Boolean, timeoutMs: Int = 10_000): TlsLink {
        var rejected = false
        val trust = object : X509TrustManager {
            override fun checkClientTrusted(chain: Array<X509Certificate>, authType: String) = throw CertificateException("client mode only")
            override fun checkServerTrusted(chain: Array<X509Certificate>, authType: String) {
                if (!accept(sha256(chain[0].encoded))) { rejected = true; throw CertificateException("pin mismatch") }
            }
            override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
        }
        val ctx = SSLContext.getInstance("TLSv1.3").apply { init(arrayOf(identity.keyManager), arrayOf(trust), null) }
        val socket = ctx.socketFactory.createSocket() as SSLSocket
        try {
            socket.enabledProtocols = arrayOf("TLSv1.3")
            socket.connect(InetSocketAddress(host, port), timeoutMs)
            socket.soTimeout = timeoutMs
            socket.startHandshake()
            socket.soTimeout = 0
            socket.tcpNoDelay = true
            socket.keepAlive = true
            return TlsLink(socket, sha256(socket.session.peerCertificates[0].encoded))
        } catch (e: IOException) {
            runCatching { socket.close() }
            throw if (rejected) PinMismatchException() else e
        }
    }
}
