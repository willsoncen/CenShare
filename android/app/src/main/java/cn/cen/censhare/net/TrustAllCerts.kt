package cn.cen.censhare.net

import android.annotation.SuppressLint
import java.security.SecureRandom
import java.security.cert.X509Certificate
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocketFactory
import javax.net.ssl.TrustManager
import javax.net.ssl.X509TrustManager

/**
 * 直连专用信任管理器：信任自签证书。
 *
 * 为什么需要：局域网 / Tailscale 直连走 HTTPS，但对端没有公开 CA 证书，
 * 只能用自签设备证书。只在以下条件下使用：
 *  - 目标是已配对设备（配对时已校验对方身份）；
 *  - 只用于 directClient（直连），Relay 中转走正规 CA 校验，不用它。
 * 生产加固方向：配对时交换并 pinning 对方证书指纹（publicKeyFingerprint）。
 */
object TrustAllCerts {
    data class Result(val socketFactory: SSLSocketFactory, val trustManager: X509TrustManager)

    @SuppressLint("TrustAllX509TrustManager", "CustomX509TrustManager")
    fun create(): Result {
        val trustManager = object : X509TrustManager {
            override fun checkClientTrusted(chain: Array<X509Certificate>, authType: String) {}
            override fun checkServerTrusted(chain: Array<X509Certificate>, authType: String) {}
            override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
        }
        val sslContext = SSLContext.getInstance("TLS")
        sslContext.init(null, arrayOf<TrustManager>(trustManager), SecureRandom())
        return Result(sslContext.socketFactory, trustManager)
    }
}
