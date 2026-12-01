package com.aicompanion.localfirst

import com.sun.net.httpserver.HttpServer
import java.io.File
import java.net.HttpURLConnection
import java.net.InetSocketAddress
import java.net.URL
import java.nio.file.Files
import org.junit.Test

class SharedVideoDownloadTest {
    @Test fun resumesActualBytesAcrossNewWorkerAndRejectsChangedEntities() {
        val bytes = ByteArray(524288) { (it % 251).toByte() }
        val ranges = mutableListOf<String>()
        var etag = "\"one\""
        var ignoresRange = false
        val server = HttpServer.create(InetSocketAddress("127.0.0.1",0),0)
        server.createContext("/") { exchange ->
            exchange.use {
                val range = it.requestHeaders.getFirst("Range").orEmpty()
                synchronized(ranges) { ranges.add(range) }
                val partial = !ignoresRange && range.isNotEmpty()
                val start = if (partial) range.substringAfter('=').substringBefore('-').toInt() else 0
                val end = if (partial) range.substringAfter('-').toIntOrNull() ?: bytes.lastIndex else bytes.lastIndex
                if (partial) it.responseHeaders.set("Content-Range","bytes $start-$end/${bytes.size}")
                it.responseHeaders.set("ETag",etag)
                it.sendResponseHeaders(if (partial) 206 else 200,(end-start+1).toLong())
                runCatching { it.responseBody.write(bytes,start,end-start+1) }
            }
        }
        server.start()
        val dir = Files.createTempDirectory("video-range-test").toFile()
        try {
            val endpoint = URL("http://127.0.0.1:${server.address.port}/")
            val urls = listOf("https://test.bilivideo.com/track?temporary=one")
            var stopped = false
            var pause = true
            fun worker() = SharedVideoDownload({endpoint.openConnection() as HttpURLConnection},
                { check(!stopped) },{it.disconnect()},{_,_,verified -> if (pause && verified) stopped = true })
            check(runCatching { worker().fetch(dir,"video",urls) }.isFailure)
            val offset = File(dir,"video").length()
            check(offset in 65537L until bytes.size.toLong())
            stopped = false; pause = false
            etag = "\"two\""
            check(runCatching { worker().fetch(dir,"video",urls) }.exceptionOrNull() is VideoSourceChanged)
            etag = "\"one\""; ignoresRange = true
            check(runCatching { worker().fetch(dir,"video",urls) }.exceptionOrNull() is VideoSourceChanged)
            check(File(dir,"video").length() == offset)
            ignoresRange = false
            val resumed = worker().fetch(dir,"video",listOf("https://test.bilivideo.com/track?temporary=two"))
            check(ranges.last() == "bytes=$offset-")
            check(resumed["resumed"] == true && bytes.contentEquals(File(dir,"video").readBytes()))
            val requests = ranges.size
            worker().fetch(dir,"video",urls)
            check(ranges.size == requests)
            ignoresRange = true; pause = true
            check(worker().fetch(dir,"audio",urls)["resumed"] == false && !stopped)
        } finally { server.stop(0); dir.deleteRecursively() }
    }
}
