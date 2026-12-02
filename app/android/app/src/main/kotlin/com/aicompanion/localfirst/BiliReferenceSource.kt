package com.aicompanion.localfirst

import android.content.Context
import com.chaquo.python.Python
import com.chaquo.python.android.AndroidPlatform
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.util.zip.GZIPInputStream

internal fun companionPython(context: Context): Python = synchronized(Python::class.java) {
    if (!Python.isStarted()) Python.start(AndroidPlatform(context.applicationContext))
    Python.getInstance()
}

// Public methods are called by Chaquopy. Only Bilibili metadata is read through this adapter.
class BiliPageResponse(val url: String, val status: Int, val contentType: String, val body: ByteArray)

class BiliPageTransport(
    private val open: (String) -> HttpURLConnection,
    private val release: (HttpURLConnection) -> Unit,
    private val checkSession: () -> Unit
) {
    fun get(address: String, referer: String, accept: String, language: String, origin: String, userAgent: String): BiliPageResponse {
        var url = URL(address)
        repeat(5) {
            require(url.protocol == "https" && url.host in setOf("www.bilibili.com", "api.bilibili.com") &&
                    url.userInfo == null && url.port in setOf(-1, 443)) { "不支持的 B 站资料地址" }
            val connection = open(url.toExternalForm())
            try {
                connection.instanceFollowRedirects = false
                connection.setRequestProperty("User-Agent", userAgent)
                connection.setRequestProperty("Accept-Encoding", "gzip")
                if (referer.isNotEmpty()) connection.setRequestProperty("Referer", referer)
                if (origin == "https://www.bilibili.com") connection.setRequestProperty("Origin", origin)
                connection.setRequestProperty("Accept", accept)
                if (language.isNotEmpty()) connection.setRequestProperty("Accept-Language", language)
                val status = connection.responseCode
                if (status in setOf(301, 302, 303, 307, 308)) {
                    url = URL(url, requireNotNull(connection.getHeaderField("Location")))
                } else {
                    val data = ByteArrayOutputStream()
                    if (status in 200..299) connection.inputStream.buffered().use { stream ->
                        // Android can transparently decode gzip. Inspect the entity before decoding it again.
                        stream.mark(2)
                        val gzip = stream.read() == 0x1f && stream.read() == 0x8b
                        stream.reset()
                        val input = if (gzip) GZIPInputStream(stream) else stream
                        input.use { decoded ->
                            val buffer = ByteArray(32768)
                            while (true) {
                                checkSession()
                                val count = decoded.read(buffer)
                                if (count < 0) break
                                require(data.size() + count <= 8 * 1024 * 1024) { "B 站播放资料过大" }
                                data.write(buffer, 0, count)
                            }
                        }
                    }
                    return BiliPageResponse(url.toString(), status, connection.contentType.orEmpty(), data.toByteArray())
                }
            } finally {
                release(connection)
            }
        }
        throw IllegalStateException("B 站资料跳转过多")
    }
}
