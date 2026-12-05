package com.bounce.app.security

import java.net.Socket
import java.security.MessageDigest
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import javax.net.ssl.SSLEngine
import javax.net.ssl.X509ExtendedTrustManager

/**
 * Trusts exactly one Mac: the server leaf whose SHA-256(DER) equals [pinned].
 * Self-signed certificates are pinned, so there is no chain or hostname check.
 *
 * `pinned == null` is only for code pairing: any leaf is accepted and reported to
 * [onLeaf], and the user then confirms the 6-digit code derived from it.
 */
class PinningTrustManager(
    private val pinned: ByteArray?,
    private val onLeaf: (ByteArray) -> Unit = {},
) : X509ExtendedTrustManager() {

    override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {
        val leaf = chain?.firstOrNull() ?: throw CertificateException("Empty certificate chain")
        val fp = Pairing.fingerprint(leaf.encoded)
        if (pinned != null && !MessageDigest.isEqual(fp, pinned)) {
            throw CertificateException("Mac certificate does not match the paired fingerprint")
        }
        onLeaf(fp)
    }

    override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?, socket: Socket?) =
        checkServerTrusted(chain, authType)

    override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?, engine: SSLEngine?) =
        checkServerTrusted(chain, authType)

    override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) =
        throw CertificateException("The phone never accepts TLS clients")

    override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?, socket: Socket?) =
        checkClientTrusted(chain, authType)

    override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?, engine: SSLEngine?) =
        checkClientTrusted(chain, authType)

    override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
}
