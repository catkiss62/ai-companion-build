package com.aicompanion.localfirst

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

/** All connections, including model uploads, use the active Wi-Fi network selected
 * for this session. Losing the network never migrates the socket to mobile data. */
class SharedVideoHost(context: Context, messenger: BinaryMessenger) {
    private val network = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
    private val root = File(context.cacheDir, "shared_video_preview")
    private val channel = MethodChannel(messenger, "ai_companion/shared_video")
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private val sockets = ConcurrentHashMap<String, HttpURLConnection>()
    @Volatile private var session = ""
    @Volatile private var selected: Network? = null
    private var disposed = false

    init {
        worker.execute { root.deleteRecursively() }
        channel.setMethodCallHandler(::handle)
    }

    private fun stop() {
        session = ""
        selected = null
        sockets.values.forEach { it.disconnect() }
        worker.execute { root.deleteRecursively() }
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        disposed = true
        stop()
        worker.shutdown()
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        val id = call.argument<String>("session").orEmpty()
        when (call.method) {
            "begin" -> {
                stop()
                val active = network.activeNetwork
                if (active == null || network.getNetworkCapabilities(active)
                        ?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) != true) {
                    result.error("wifi", "请连接 Wi-Fi 后再试", null)
                    return
                }
                selected = active
                session = UUID.randomUUID().toString()
                result.success(session)
                return
            }
            "end" -> { if (id == session) stop(); result.success(null); return }
            "abortRequest" -> {
                if (id == session) sockets.remove(call.argument<String>("key").orEmpty())?.disconnect()
                result.success(null)
                return
            }
        }
        worker.execute {
            try {
                var lastNetworkCheck = -1000L
                fun check() {
                    check(id.isNotEmpty() && session == id) { "这次阅读已结束" }
                    val now = android.os.SystemClock.elapsedRealtime()
                    if (now - lastNetworkCheck < 500) return
                    lastNetworkCheck = now
                    val net = selected
                    check(net != null && network.activeNetwork == net &&
                        network.getNetworkCapabilities(net)?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true) {
                        "Wi-Fi 已切换或断开，请重新开始阅读"
                    }
                }
                check()
                val dir = File(root, id)
                dir.mkdirs()
                val data: Any? = when (call.method) {
                    "request" -> request(call, ::check)
                    "download" -> download(call, dir, ::check)
                    "duration" -> SharedVideoFrames.duration(dir)
                    "frames" -> SharedVideoFrames.read(dir, call, ::check)
                    "audio" -> SharedVideoAudio.read(dir, call, ::check)
                    else -> error("未知的视频操作")
                }
                check()
                main.post { if (!disposed) result.success(data) }
            } catch (e: Exception) {
                val message = when (e) {
                    is java.net.SocketTimeoutException -> "网络读取超时"
                    is java.net.UnknownHostException -> "无法连接服务，请检查 Wi-Fi"
                    is java.io.IOException -> "媒体或网络读写失败（${e.javaClass.simpleName}）"
                    is IllegalStateException, is IllegalArgumentException -> e.message?.take(160) ?: "视频处理失败"
                    else -> "处理视频失败（${e.javaClass.simpleName}）"
                }
                main.post { if (!disposed) result.error("video", message, null) }
            }
        }
    }

    private fun open(address: String, key: String, check: () -> Unit): HttpURLConnection {
        check()
        val url = URL(address)
        require(url.protocol == "https") { "视频请求需要 HTTPS" }
        val conn = (checkNotNull(selected).openConnection(url) as HttpURLConnection)
        conn.instanceFollowRedirects = false
        conn.connectTimeout = 20_000
        conn.readTimeout = 100_000
        conn.setRequestProperty("Accept-Encoding", "identity")
        sockets[key] = conn
        return conn
    }

    private fun request(call: MethodCall, check: () -> Unit): Map<String, Any> {
        val key = call.argument<String>("key")!!
        val conn = open(call.argument<String>("url")!!, key, check)
        try {
            conn.requestMethod = call.argument<String>("method")!!
            call.argument<Map<String, String>>("headers").orEmpty().forEach { (k,v) -> conn.setRequestProperty(k,v) }
            val body = call.argument<ByteArray>("body")
            if (body != null && body.isNotEmpty()) {
                conn.doOutput = true
                conn.setFixedLengthStreamingMode(body.size)
                conn.outputStream.use { it.write(body) }
            }
            val status = conn.responseCode
            val stream = if (status >= 400) conn.errorStream else conn.inputStream
            val bytes = java.io.ByteArrayOutputStream()
            stream?.use { input ->
                val buf = ByteArray(32768)
                while (true) {
                    check()
                    val n = input.read(buf)
                    if (n < 0) break
                    require(bytes.size() + n <= 8 * 1024 * 1024) { "资料响应过大" }
                    bytes.write(buf, 0, n)
                }
            }
            return mapOf("status" to status, "body" to bytes.toByteArray(),
                "location" to conn.getHeaderField("Location").orEmpty())
        } finally { sockets.remove(key); conn.disconnect() }
    }

    private fun download(call: MethodCall, dir: File, check: () -> Unit): Map<String, Any> {
        val track = call.argument<String>("track")!!
        require(track == "video" || track == "audio")
        val target = File(dir, track)
        val urls = call.argument<List<String>>("urls").orEmpty()
        var last: Exception? = null
        for (address in urls.distinct()) {
            val host = URL(address).host.lowercase()
            if (listOf("bilivideo.com","bilivideo.cn","bilibili.com","akamaized.net")
                    .none { host == it || host.endsWith(".$it") }) continue
            check()
            target.delete()
            try {
                return receive(address, target, check)
            } catch (e: Exception) { last = e; check() }
        }
        throw last ?: IllegalStateException("没有可读取的媒体地址")
    }

    private fun receive(address: String, file: File, check: () -> Unit): Map<String, Any> {
        val key = "download"
        var offset = 0L
        var total = -1L
        var validator = ""
        var resumed = false
        do {
            val conn = open(address, key, check)
            try {
                conn.setRequestProperty("Referer","https://www.bilibili.com/")
                conn.setRequestProperty("Range", if (offset == 0L) "bytes=0-65535" else "bytes=$offset-")
                if (validator.isNotEmpty()) conn.setRequestProperty("If-Range", validator)
                val status = conn.responseCode
                require(status == 200 || status == 206) { "媒体服务器返回 HTTP $status" }
                val append = offset > 0 && status == 206
                val size = conn.contentLengthLong
                var expected = size
                val tag = conn.getHeaderField("ETag")?.takeUnless { it.startsWith("W/") }
                    ?: conn.getHeaderField("Last-Modified").orEmpty()
                if (status == 206) {
                    val range = Regex("""bytes (\d+)-(\d+)/(\d+)""").matchEntire(conn.getHeaderField("Content-Range").orEmpty())
                        ?: error("媒体断点响应无法核对")
                    val (start, end, length) = range.destructured
                    require(start.toLong() == offset && end.toLong() >= offset && end.toLong() < length.toLong()) { "媒体断点位置不一致" }
                    if (append) require(total == length.toLong() && (validator.isEmpty() || tag.isEmpty() || validator == tag)) { "媒体源已变化" }
                    total = length.toLong()
                    expected = end.toLong() - offset + 1
                    // Without an entity validator, request a single complete representation.
                    if (!append && tag.isEmpty() && end.toLong() + 1 < total) {
                        return receiveWhole(address, file, check)
                    }
                    if (append) resumed = true
                } else { total = size; offset = 0L; resumed = false }
                validator = tag
                require(total < 0 || total - offset + 8 * 1024 * 1024 < file.parentFile!!.usableSpace) { "临时空间不足" }
                val written = copy(conn, file, append, check)
                require(written > 0 && (expected < 0 || written == expected)) { "媒体下载中断" }
                offset += written
            } finally { sockets.remove(key); conn.disconnect() }
        } while (total >= 0 && offset < total)
        return mapOf("resumed" to resumed, "bytes" to offset)
    }

    private fun receiveWhole(address: String, file: File, check: () -> Unit): Map<String, Any> {
        val key = "complete"
        val conn = open(address, key, check)
        try {
            conn.setRequestProperty("Referer","https://www.bilibili.com/")
            require(conn.responseCode == 200) { "无法取得完整媒体文件" }
            val expected = conn.contentLengthLong
            require(expected < 0 || expected + 8 * 1024 * 1024 < file.parentFile!!.usableSpace) { "临时空间不足" }
            val size = copy(conn, file, false, check)
            require(size > 0 && (expected < 0 || size == expected)) { "媒体下载中断" }
            return mapOf("resumed" to false, "bytes" to size)
        } finally { sockets.remove(key); conn.disconnect() }
    }

    private fun copy(conn: HttpURLConnection, file: File, append: Boolean, check: () -> Unit): Long {
        var size = 0L
        conn.inputStream.use { input -> java.io.FileOutputStream(file, append).use { out ->
            val buf = ByteArray(65536)
            while (true) {
                check()
                val n = input.read(buf)
                if (n < 0) break
                out.write(buf, 0, n)
                size += n
            }
        } }
        return size
    }
}
