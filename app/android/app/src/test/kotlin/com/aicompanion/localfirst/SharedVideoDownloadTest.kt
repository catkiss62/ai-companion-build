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
    @Test fun abortBeforeWorkerStartsStopsOnlyTheQueuedRequest() {
        val requests = SharedVideoRequests()
        val queued = checkNotNull(requests.register("queued"))
        val retry = checkNotNull(requests.register("retry"))
        check(requests.abort("queued"))
        check(!requests.abort("queued"))
        check(runCatching { queued.checkActive() }.exceptionOrNull() is IllegalStateException)
        queued.finish()
        retry.checkActive()
        retry.finish()
        check(!requests.abort("retry"))
        check(requests.register("download") == null)
    }

    @Test fun abortDuringConnectionSetupAndSessionResetInvalidateOldTickets() {
        val requests = SharedVideoRequests()
        val opening = checkNotNull(requests.register("upload"))
        opening.checkActive()
        check(requests.register("upload") == null)
        check(requests.abort("upload"))
        check(runCatching { opening.checkActive() }.exceptionOrNull() is IllegalStateException)
        val next = checkNotNull(requests.register("upload"))
        opening.finish()
        next.checkActive()
        requests.clear()
        val newSession = checkNotNull(requests.register("upload"))
        check(!next.active)
        next.finish()
        newSession.checkActive()
        newSession.finish()
    }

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

    @Test fun downloadsRealBodyAfterCrossHost302OnTheSameTransport() {
        val server = ServerSocket(0,8,InetAddress.getByName("127.0.0.1"))
        val dir = Files.createTempDirectory("video-http-redirect").toFile()
        val paths = mutableListOf<String>()
        val serving = thread(isDaemon=true) {
            while (!server.isClosed) {
                val socket = try {server.accept()} catch (_: java.net.SocketException) {break}
                socket.use {
                    val input = it.getInputStream().bufferedReader(Charsets.US_ASCII)
                    val path = input.readLine().substringAfter("GET ").substringBefore(" HTTP/")
                    while (!input.readLine().isNullOrEmpty()) { /* Consume request headers. */ }
                    synchronized(paths) { paths.add(path) }
                    val body = "bytes"
                    val response = if (path=="/start") {
                        "HTTP/1.1 302 Found\r\nLocation: https://edge.bilivideo.cn/media\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    } else {
                        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\n$body"
                    }
                    it.getOutputStream().write(response.toByteArray(Charsets.US_ASCII))
                }
            }
        }
        try {
            val worker = SharedVideoDownload({ address ->
                (URL("http://127.0.0.1:${server.localPort}${URL(address).path}").openConnection() as HttpURLConnection).apply { instanceFollowRedirects = false }
            }, {}, {it.disconnect()}, {_,_,_ ->})
            worker.fetch(dir,"video",listOf("https://first.bilivideo.com/start"))
            check(File(dir,"video").readText()=="bytes")
            check(synchronized(paths) { paths.toList() }==listOf("/start","/media"))
        } finally {
            server.close()
            serving.join(2000)
            dir.deleteRecursively()
        }
    }

    private val entry = "https://first.bilivideo.com/original?token=hidden"
    private val cdn = "https://edge.bilivideo.cn/path/final?token=secret"
    private class Reply(address: String, val status: Int, val headers: Map<String,String>, val bytes: ByteArray = byteArrayOf()) : HttpURLConnection(URL(address)) {
        var released = false
        override fun disconnect() { released = true }
        override fun usingProxy() = false
        override fun connect() {}
        override fun getResponseCode() = status
        override fun getHeaderField(name: String) = headers[name]
        override fun getContentLengthLong() = bytes.size.toLong()
        override fun getInputStream() = bytes.inputStream()
    }

    @Test fun followsOnlyTrustedMediaHopsAndPreservesRange() {
        for (status in listOf(301,302,303,307,308)) {
            val dir = Files.createTempDirectory("video-redirect").toFile()
            try {
                val calls = mutableListOf<Reply>()
                val download = SharedVideoDownload({ url ->
                    val response = when (url) {
                        entry -> Reply(url,status,mapOf("Location" to "/next"))
                        "https://first.bilivideo.com/next" -> Reply(url,307,mapOf("Location" to cdn))
                        cdn -> if (calls.count { it.url.toString() == cdn } == 0)
                            Reply(url,206,mapOf("Content-Range" to "bytes 0-3/8","ETag" to "\"v1\""), byteArrayOf(1,2,3,4))
                        else Reply(url,206,mapOf("Content-Range" to "bytes 4-7/8","ETag" to "\"v1\""), byteArrayOf(5,6,7,8))
                        else -> error("unexpected URL")
                    }
                    calls.add(response); response
                }, {}, {it.disconnect()}, {_,_,_ ->})
                download.fetch(dir,"video",listOf(entry),"BV11A1pzBEp3",2)
                check(calls.all { it.getRequestProperty("Referer")=="https://www.bilibili.com/video/BV11A1pzBEp3/?p=2" })
                check(calls.all { it.getRequestProperty("User-Agent")=="LittleWhale/0.42 (Android)" })
                check(File(dir,"video").readBytes().contentEquals(byteArrayOf(1,2,3,4,5,6,7,8)))
                check(calls.size == 4 && calls.all { it.released && !it.instanceFollowRedirects })
                check(calls.take(3).all { it.getRequestProperty("Range") == "bytes=0-65535" })
                check(calls.last().getRequestProperty("Range") == "bytes=4-")
                check(calls.last().getRequestProperty("If-Range") == "\"v1\"")
                check(!File(dir,"video.properties").readText().contains("secret"))
            } finally {dir.deleteRecursively()}
        }
    }

    @Test fun onlyUnstartedVideoWithAllMirrorsForbiddenCanSelectAnotherFormat() {
        val dir = Files.createTempDirectory("media-formats").toFile()
        try {
            var second = 403
            fun worker() = SharedVideoDownload({ url ->
                Reply(url, if (url == entry) 403 else second, emptyMap(), byteArrayOf(1,2,3))
            }, {}, { it.disconnect() }, { _,_,_ -> })
            fun failure(track: String = "video", html5: Boolean = false) = runCatching {
                worker().fetch(dir, track, listOf(entry, cdn), html5 = html5)
            }.exceptionOrNull()
            check(failure() is VideoTrackDenied)
            check(failure("audio") !is VideoTrackDenied)
            check(failure(html5 = true) !is VideoTrackDenied)
            second = 503
            check(failure() !is VideoTrackDenied)
            second = 403
            File(dir, "video").writeBytes(byteArrayOf(0))
            check(failure() !is VideoTrackDenied)
            File(dir, "video").delete()
            check(!hasHtml5Video(dir))
            second = 200
            worker().fetch(dir, "video", listOf(cdn), html5 = true)
            check(hasHtml5Video(dir))
            check(File(dir, "video").readBytes().contentEquals(byteArrayOf(1,2,3)))
        } finally { dir.deleteRecursively() }
    }

    @Test fun rejectsUntrustedDowngradedAndLoopingMediaHopsAndReportsHttp() {
        val dir = Files.createTempDirectory("reject-media-redirect").toFile()
        try {
            for (location in listOf("http://edge.bilivideo.com/media","https://bilivideo.com.example.org/media","https://user@edge.bilivideo.cn/x","/loop","")) {
                val calls = mutableListOf<Reply>()
                val download = SharedVideoDownload({url -> Reply(url,302,mapOf("Location" to location)).also(calls::add)},
                    {}, {it.disconnect()}, {_,_,_ ->})
                val e=runCatching {download.fetch(dir,"audio",listOf(entry))}.exceptionOrNull()
                check(e is MediaRequestFailure && e.message!!.contains("HTTP 302"))
                check(calls.size == if(location=="/loop") 5 else 1)
                check(calls.all { it.released })
                check(!e.message!!.contains("token") && !File(dir,"audio").exists())
            }
            val download=SharedVideoDownload({url -> Reply(url,403, emptyMap())}, {}, {it.disconnect()}, {_,_,_ ->})
            val failure=runCatching { download.fetch(dir,"video",listOf(entry)) }.exceptionOrNull()
            check(failure is MediaRequestFailure && failure.message=="下载视频轨 · first.bilivideo.com：HTTP 403")
        } finally {dir.deleteRecursively()}
    }

    @Test fun vpnUsesOnlyPermittedDataAndPrefersVerifiedOrPreviouslySuccessfulFormat() {
        val wifi = VideoNetworkRoute(false, true, false)
        val vpn = wifi.copy(vpn = true)
        check(wifi.allowed(false) && vpn.allowed(false) && vpn.waitingReason(false) == null)
        check(vpn.copy(wifi=false).waitingReason(false) == "vpn_unknown")
        check(vpn.copy(cell=true).waitingReason(false) == "vpn_mixed")
        check(vpn.copy(wifi=false, cell=true).waitingReason(false) == "vpn_mobile")
        for (unknownOrMobile in listOf(vpn.copy(wifi=false), vpn.copy(cell=true), vpn.copy(wifi=false, cell=true))) {
            check(!unknownOrMobile.allowed(false) && unknownOrMobile.allowed(true))
        }
        check(!wifi.preferMp4(null, null) && vpn.preferMp4(null, null))
        check(!vpn.preferMp4(null, "dash") && wifi.preferMp4(null, "mp4"))
        check(!vpn.preferMp4(false, "mp4") && wifi.preferMp4(true, "dash"))
    }

    @Test fun restartsOnlyThePartialTrackWhenRouteReturnsADifferentRepresentation() {
        val dir = Files.createTempDirectory("video-reconnect").toFile()
        try {
            val ranges = mutableListOf<String>()
            val worker = SharedVideoDownload({ url ->
                val reply = if (ranges.isEmpty())
                    Reply(url,206,mapOf("Content-Range" to "bytes 2-3/4","ETag" to "\"new\""),byteArrayOf(7,8))
                else Reply(url,200,emptyMap(),byteArrayOf(5,6,7,8))
                reply
            }, {}, { c -> ranges.add(c.getRequestProperty("Range")); c.disconnect() }, { _,_,_ -> })
            File(dir,"video").writeBytes(byteArrayOf(1,2))
            File(dir,"video.properties").writeText("origin=first.bilivideo.com/original\ntag=\"old\"\ntotal=4\n")
            File(dir,"audio").writeText("keep")
            File(dir,"audio.properties").writeText("complete=4")
            val info = worker.fetchTrack(dir,"video",listOf(entry),null,1,false)
            check(info["restarted"] == true && ranges == listOf("bytes=2-", "bytes=0-65535"))
            check(File(dir,"video").readBytes().contentEquals(byteArrayOf(5,6,7,8)))
            check(isCompletedVideoTrack(dir,"video") && !resetIncompleteVideoTrack(dir,"video"))
            check(!resetIncompleteVideoTrack(dir,"audio") && File(dir,"audio").readText() == "keep")
        } finally { dir.deleteRecursively() }
    }

    @Test fun mediaTransportAndServerErrorsCanSelectTheOtherFormatInBothDirections() {
        val dir = Files.createTempDirectory("video-mode").toFile()
        try {
            val worker = SharedVideoDownload({ url ->
                if (url == entry) throw java.net.UnknownHostException("private-address")
                Reply(url, 503, emptyMap())
            }, {}, { it.disconnect() }, { _,_,_ -> })
            for (html5 in listOf(false, true)) {
                val failure = runCatching { worker.fetchTrack(dir,"video",listOf(entry,cdn),null,1,html5) }.exceptionOrNull()
                check(failure is VideoRouteFailure && failure.message.orEmpty().contains("503"))
                check(!failure.message.orEmpty().contains("token"))
            }
            val restricted = SharedVideoDownload({ url -> Reply(url,401,emptyMap()) }, {},
                { it.disconnect() }, { _,_,_ -> })
            val failure = runCatching { restricted.fetchTrack(dir,"video",listOf(entry),null,1,false) }.exceptionOrNull()
            check(failure is MediaRequestFailure && failure !is VideoRouteFailure)
        } finally { dir.deleteRecursively() }
    }

    @Test fun changedRedirectTargetNeverAppendsToAPausedFile() {
        val dir = Files.createTempDirectory("video-target").toFile()
        var next = cdn
        var firstRange = true
        try {
            fun worker() = SharedVideoDownload({url ->
                if(url==entry) Reply(url,302,mapOf("Location" to next))
                else if(firstRange) {
                    firstRange=false
                    Reply(url,206,mapOf("Content-Range" to "bytes 0-3/8","ETag" to "\"v1\""),byteArrayOf(1,2,3,4))
                } else {
                    if(next==cdn) throw java.net.SocketTimeoutException()
                    Reply(url,206,mapOf("Content-Range" to "bytes 4-7/8","ETag" to "\"v1\""),byteArrayOf(5,6,7,8))
                }
            }, {}, {it.disconnect()}, {_,_,_ ->})
            val failed=runCatching {worker().fetch(dir,"video",listOf(entry))}.exceptionOrNull()
            check(failed is MediaRequestFailure && failed.message!!.contains("edge.bilivideo.cn") && failed.message!!.contains("超时"))
            next=cdn.replace("edge.","other.")
            check(runCatching {worker().fetch(dir,"video",listOf(entry))}.exceptionOrNull() is VideoSourceChanged)
            check(File(dir,"video").length()==4L)
            next=cdn.replace("secret","renewed")
            check(worker().fetch(dir,"video",listOf(entry))["resumed"]==true)
            check(File(dir,"video").readBytes().contentEquals(byteArrayOf(1,2,3,4,5,6,7,8)))
        } finally {dir.deleteRecursively()}
    }
}
