package com.aicompanion.localfirst

import java.io.ByteArrayOutputStream
import java.util.zip.GZIPOutputStream
import java.io.ByteArrayInputStream
import java.net.HttpURLConnection
import java.net.URL
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class BiliPageTransportTest {
    private class Page(val address: URL, val status: Int, val location: String? = null, val bytes: ByteArray = "page".toByteArray()) : HttpURLConnection(address) {
        var closed = false
        override fun disconnect() { closed = true }
        override fun usingProxy() = false
        override fun connect() {}
        override fun getHeaderField(name: String) = if (name == "Location") location else null
        override fun getResponseCode() = status
        override fun getInputStream() = ByteArrayInputStream(bytes)
    }

    @Test fun upstreamRequestHeadersSurviveAnAllowedRedirect() {
        val first = "https://www.bilibili.com/video/BV17x411w7KC/?p=2"
        val last = "https://api.bilibili.com/video"
        val pages = listOf(Page(URL(first),302,last), Page(URL(last),200))
        var opened = 0
        val reply = BiliPageTransport({ pages[opened++] }, { it.disconnect() }, {})
            .get(first, first, "text/html", "zh", "https://www.bilibili.com", "test upstream client")
        assertEquals(last, reply.url)
        assertEquals("page", String(reply.body))
        pages.forEach {
            assertTrue(it.closed)
            assertEquals("test upstream client", it.getRequestProperty("User-Agent"))
            assertEquals(first, it.getRequestProperty("Referer"))
        }
    }

    @Test fun compressedPublicPageIsDecodedBeforeTheExtractorReadsIt() {
        val address = "https://www.bilibili.com/video/BV17x411w7KC/"
        val bytes = ByteArrayOutputStream()
        GZIPOutputStream(bytes).use { it.write("page".toByteArray()) }
        val reply = BiliPageTransport({ Page(URL(address),200,bytes = bytes.toByteArray()) }, { it.disconnect() }, {})
            .get(address, "", "*/*", "", "", "test upstream client")
        assertEquals("page", String(reply.body))
    }

    @Test fun foreignMetadataRedirectNeverOpensASecondConnection() {
        val start = "https://www.bilibili.com/video/BV17x411w7KC/"
        var opened = 0
        val result = runCatching {
            BiliPageTransport({ opened++; Page(URL(start),302,"https://other.invalid/video") }, { it.disconnect() }, {})
                .get(start, "", "*/*", "", "", "test upstream client")
        }
        assertTrue(result.exceptionOrNull() is IllegalArgumentException)
        assertEquals(1, opened)
    }
}
