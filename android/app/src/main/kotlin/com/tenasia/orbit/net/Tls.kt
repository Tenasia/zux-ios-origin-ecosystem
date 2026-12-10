package com.tenasia.orbit.net

import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.security.MessageDigest
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import javax.net.ssl.X509TrustManager

/** The Mac presented a certificate other than the pinned one. */
class PinMismatchException : IOException("certificate does not match the pinned fingerprint")

class TlsLink(val socket: SSLSocket, val peerFp: ByteArray)

/** One-shot listener for an incoming file stream: mutual TLS 1.3, only the pinned certificate gets through (PROTOCOL.md §5). */
class TlsListener(private val server: SSLServerSocket) : com.tenasia.orbit.files.StreamListener {
    override val port: Int get() = server.localPort

    /** The first connection that completes the handshake with the pinned certificate; a failed handshake does not use up the slot. */
    override fun accept(timeoutMs: Int): com.tenasia.orbit.files.Duplex? {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (true) {
            val left = (deadline - System.currentTimeMillis()).toInt()
            if (left <= 0) return null
            try {
                server.soTimeout = left
                val s = server.accept() as SSLSocket
                try {
                    s.soTimeout = minOf(left, 10_000)
                    s.startHandshake()
                    s.soTimeout = 0; s.tcpNoDelay = true
                    return com.tenasia.orbit.files.SocketDuplex(s)
                } catch (e: IOException) { runCatching { s.close() } }
            } catch (e: java.net.SocketTimeoutException) { return null
            } catch (e: IOException) { return null } // closed (cancel)
        }
    }

    override fun close() { runCatching { server.close() } }
}

object Tls {
    /** Listens on an OS-chosen port for one peer whose certificate SHA-256 satisfies [accept]. Blocking-free: call [TlsListener.accept] on an IO thread. */
    fun listen(identity: Identity, accept: (ByteArray) -> Boolean): TlsListener {
        val trust = object : X509TrustManager {
            override fun checkClientTrusted(chain: Array<X509Certificate>, authType: String) {
                if (!accept(sha256(chain[0].encoded))) throw CertificateException("pin mismatch")
            }
            override fun checkServerTrusted(chain: Array<X509Certificate>, authType: String) = throw CertificateException("server mode only")
            override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
        }
        val ctx = SSLContext.getInstance("TLSv1.3").apply { init(arrayOf(identity.keyManager), arrayOf(trust), null) }
        val server = ctx.serverSocketFactory.createServerSocket(0) as SSLServerSocket
        server.enabledProtocols = arrayOf("TLSv1.3")
        server.needClientAuth = true
        return TlsListener(server)
    }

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
