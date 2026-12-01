package com.aicompanion.localfirst

import java.net.ServerSocket
import kotlin.concurrent.thread
import java.io.File
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.URL
import java.nio.file.Files
import org.junit.Test

class SharedVideoDownloadTest {
    @Test fun resumesActualBytesAcrossNewWorkerAndRejectsChangedEntities() {
        val bytes = ByteArray(524288) { (it % 251).toByte() }
        val ranges = mutableListOf<String>()
        val etag = java.util.concurrent.atomic.AtomicReference("\"one\"")
        val ignoresRange = java.util.concurrent.atomic.AtomicBoolean(false)
        val server = ServerSocket(0,8,InetAddress.getByName("127.0.0.1"))
        val workerThread = thread(isDaemon = true) {
            while (!server.isClosed) {
                val client = try { server.accept() } catch (_: java.net.SocketException) { break }
                client.use { sock ->
                    val headers = sock.getInputStream().bufferedReader(Charsets.US_ASCII)
                    val range = generateSequence { headers.readLine()?.takeIf(String::isNotEmpty) }
                        .mapNotNull { if (it.startsWith("Range:",true)) it.substringAfter(':').trim() else null }
                        .toList().firstOrNull().orEmpty()
                    synchronized(ranges) { ranges.add(range) }
                    val partial = !ignoresRange.get() && range.isNotEmpty()
                    val start = if (partial) range.substringAfter('=').substringBefore('-').toInt() else 0
                    val end = if (partial) range.substringAfter('-').toIntOrNull() ?: bytes.lastIndex else bytes.lastIndex
                    val response = buildString {
                        append(if (partial) "HTTP/1.1 206 Partial Content\r\n" else "HTTP/1.1 200 OK\r\n")
                        if (partial) append("Content-Range: bytes $start-$end/${bytes.size}\r\n")
                        append("ETag: ${etag.get()}\r\nContent-Length: ${end - start + 1}\r\nConnection: close\r\n\r\n")
                    }
                    runCatching {
                        val output = sock.getOutputStream()
                        output.write(response.toByteArray(Charsets.US_ASCII))
                        output.write(bytes,start,end-start+1)
                    }
                }
            }
        }
        val dir = Files.createTempDirectory("video-range-test").toFile()
        try {
            val endpoint = URL("http://127.0.0.1:${server.localPort}/")
            val urls = listOf("https://test.bilivideo.com/track?temporary=one")
            var stopped = false
            var pause = true
            fun worker() = SharedVideoDownload({endpoint.openConnection() as HttpURLConnection},
                { check(!stopped) },{it.disconnect()},{_,_,verified -> if (pause && verified) stopped = true })
            check(runCatching { worker().fetch(dir,"video",urls) }.isFailure)
            val offset = File(dir,"video").length()
            check(offset in 65537L until bytes.size.toLong())
            stopped = false; pause = false
            etag.set("\"two\"")
            check(runCatching { worker().fetch(dir,"video",urls) }.exceptionOrNull() is VideoSourceChanged)
            etag.set("\"one\""); ignoresRange.set(true)
            check(runCatching { worker().fetch(dir,"video",urls) }.exceptionOrNull() is VideoSourceChanged)
            check(File(dir,"video").length() == offset)
            ignoresRange.set(false)
            val resumed = worker().fetch(dir,"video",listOf("https://test.bilivideo.com/track?temporary=two"))
            check(ranges.last() == "bytes=$offset-")
            check(resumed["resumed"] == true && bytes.contentEquals(File(dir,"video").readBytes()))
            val requests = ranges.size
            worker().fetch(dir,"video",urls)
            check(ranges.size == requests)
            ignoresRange.set(true); pause = true
            check(worker().fetch(dir,"audio",urls)["resumed"] == false && !stopped)
        } finally { server.close(); workerThread.join(2000); dir.deleteRecursively() }
    }
}
