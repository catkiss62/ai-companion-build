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

/** All connections, including model uploads, use the permitted network selected
 * for this session. Losing the network never migrates the socket to mobile data. */
class SharedVideoHost(activity: android.app.Activity, messenger: BinaryMessenger) {
    private val context = activity.applicationContext
    private val network = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
    private val root = File(context.noBackupFilesDir, "shared_video_tasks")
    @Volatile private var dir: File? = null
    @Volatile private var cellular = false
    @Volatile private var service = false
    private val serviceIntent = android.content.Intent(context,SharedVideoService::class.java)
    private fun allowed(net: Network?, mobile: Boolean): Boolean {
        val cap = net?.let(network::getNetworkCapabilities) ?: return false
        return cap.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
            mobile && cap.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)
    }
    private fun stopService() {
        if (service) context.stopService(serviceIntent)
        service = false
    }
    private fun jobDir(id: String): File {
        require(UUID.fromString(id).toString() == id)
        return File(root,id)
    }
    private val channel = MethodChannel(messenger, "ai_companion/shared_video")
    private val main = Handler(Looper.getMainLooper())
    private val records = Executors.newSingleThreadExecutor()
    private val manifest = android.util.AtomicFile(File(context.noBackupFilesDir,"shared_video_job.json"))
    private val worker = Executors.newSingleThreadExecutor()
    private val picker = LocalVideoPicker(activity, worker)
    fun onPickerResult(code: Int, status: Int, data: android.content.Intent?) = picker.onResult(code,status,data)
    @Volatile private var localUri: android.net.Uri? = null
    private val sockets = ConcurrentHashMap<String, HttpURLConnection>()
    @Volatile private var session = ""
    @Volatile private var selected: Network? = null
    private var disposed = false

    init {
        worker.execute { File(context.cacheDir, "shared_video_preview").deleteRecursively() }
        channel.setMethodCallHandler(::handle)
    }

    private fun stop() {
        session = ""
        selected = null
        localUri = null
        sockets.values.forEach { it.disconnect() }
        dir = null
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        disposed = true
        stop()
        stopService()
        worker.shutdown()
        records.shutdown()
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        val id = call.argument<String>("session").orEmpty()
        when (call.method) {
            "pickLocal" -> { picker.pick(jobDir(requireNotNull(call.argument<String>("job"))), result); return }
            "copyLocal" -> {
                val target = jobDir(requireNotNull(call.argument<String>("job")))
                val uri = LocalVideoInput.uri(requireNotNull(call.argument<String>("uri")))
                val size = call.argument<Number>("bytes")?.toLong()
                worker.execute {
                    try {
                        val duration = picker.copy(uri, target, size)
                        main.post { if (!disposed) result.success(duration) }
                    } catch (e: Exception) {
                        main.post { if (!disposed) result.error("local", if (e is VideoStorageFull || isStorageFull(e)) "临时复制所需空间不足" else "无法读取这段本地视频", null) }
                    }
                }
                return
            }
            "discardBeforeScope" -> {
                // Sent before another job can begin. Media cleanup shares the worker queue.
                stop()
                stopService()
                val scope = requireNotNull(call.argument<String>("scope"))
                records.execute {
                    try {
                        val raw = try { manifest.readFully() } catch (_: java.io.FileNotFoundException) { null }
                        if (raw != null) {
                            val job = org.json.JSONObject(raw.toString(Charsets.UTF_8))
                            if (job.optString("scope") != scope) {
                                val target = jobDir(job.getString("id"))
                                worker.execute { picker.clear(target) }
                                manifest.delete()
                            }
                        }
                        main.post { if (!disposed) result.success(null) }
                    } catch (_: Exception) {
                        main.post { if (!disposed) result.error("storage","旧视频任务清理未完成",null) }
                    }
                }
                return
            }
            "loadJob", "saveJob" -> {
                records.execute {
                    try {
                        val value = if (call.method == "loadJob") {
                            val raw = try { manifest.readFully().toString(Charsets.UTF_8) } catch (_: java.io.FileNotFoundException) { "" }
                            val keep = if (raw.isBlank()) "" else org.json.JSONObject(raw).optString("id")
                            worker.execute { root.listFiles()?.filter { it.name != keep }?.forEach { picker.clear(it) } }
                            raw
                        } else {
                            val bytes = call.argument<String>("value")!!.toByteArray()
                            val stream = manifest.startWrite()
                            try { stream.write(bytes); manifest.finishWrite(stream) }
                            catch (e: Exception) { manifest.failWrite(stream); throw e }
                            null
                        }
                        main.post { if (!disposed) result.success(value) }
                    } catch (e: Exception) {
                        val full = isStorageFull(e)
                        main.post { if (!disposed) result.error(if (full) "no_space" else "storage",
                            if (full) "手机存储空间不足，释放空间后可继续" else "无法读取或保存视频任务",null) }
                    }
                }
                return
            }
            "availableSpace" -> { result.success(context.noBackupFilesDir.usableSpace); return }
            "connectedSession" -> { result.success(id == session && selected == network.activeNetwork && allowed(selected,cellular)); return }
            "network" -> { result.success(allowed(network.activeNetwork,call.argument<Boolean>("mobile") == true)); return }
            "finishJob" -> { stopService(); result.success(null); return }
            "clearJob" -> {
                val target = jobDir(call.argument<String>("job")!!)
                worker.execute { val removed = picker.clear(target)
                    main.post { if (removed) result.success(null) else result.error("disk","临时文件未能清理",null) } }
                return
            }
            "begin" -> {
                stop()
                val active = network.activeNetwork
                cellular = call.argument<Boolean>("mobile") == true
                val job = call.argument<String>("job")
                if (!allowed(active,cellular)) {
                    result.error("network", if (cellular) "等待可用网络" else "等待 Wi-Fi", null)
                    return
                }
                if (job != null && !service) {
                    try {
                        SharedVideoService.timedOut = false
                        if (android.os.Build.VERSION.SDK_INT >= 26) context.startForegroundService(serviceIntent)
                        else context.startService(serviceIntent)
                        service = true
                    } catch (_: IllegalStateException) {
                        result.error("foreground","回到聊天后可继续视频任务",null); return
                    }
                }
                localUri = call.argument<String>("localUri")?.let(LocalVideoInput::uri)
                session = UUID.randomUUID().toString()
                selected = active
                dir = if (job != null) jobDir(job) else File(context.cacheDir,"shared_video_preview")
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
                    check(!SharedVideoService.timedOut || !service) { "系统已结束本次后台时段，请继续阅读" }
                    check(network.activeNetwork == net && allowed(net,cellular)) { "网络已切换" }
                }
                check()
                val dir = checkNotNull(dir)
                dir.mkdirs()
                val local = localUri
                val source = LocalVideoInput(context,local,dir)
                val data: Any? = when (call.method) {
                    "request" -> request(call, ::check)
                    "referenceTracks" -> {
                        val transport = BiliPageTransport(
                            { address -> open(address, "extractor", ::check) },
                            { conn -> sockets.remove("extractor", conn); conn.disconnect() }, ::check
                        )
                        val answer = companionPython(context).getModule("bili_video_source")
                            .callAttr("resolve", transport, call.argument<String>("bvid"),
                                call.argument<Int>("page"), call.argument<Number>("cid")?.toLong(),
                                call.argument<Int>("seconds")).toString()
                        val parsed = org.json.JSONObject(answer)
                        if (parsed.has("error")) throw IllegalStateException(parsed.getString("error"))
                        answer
                    }
                    "download" -> {
                        val track = call.argument<String>("track")!!
                        SharedVideoDownload({ address -> open(address,"download",::check) }, ::check,
                            { conn -> sockets.remove("download",conn); conn.disconnect() },
                            { bytes,total,canPause -> main.post { if (session == id && !disposed)
                                channel.invokeMethod("progress",mapOf("session" to id,"track" to track,
                                    "bytes" to bytes,"total" to total,"canPause" to canPause)) } }
                        ).fetch(dir,track,call.argument<List<String>>("urls").orEmpty(),
                            call.argument<String>("bvid"),call.argument<Int>("page") ?: 1)
                    }
                    "duration" -> SharedVideoFrames.duration(source)
                    "frames" -> SharedVideoFrames.read(source, call, ::check)
                    "audio" -> SharedVideoAudio.read(source, call, ::check)
                    else -> error("未知的视频操作")
                }
                check()
                main.post { if (!disposed) result.success(data) }
            } catch (e: Exception) {
                val message = when (e) {
                    is VideoStorageFull -> e.message!!
                    is MediaRequestFailure -> e.message!!
                    is java.io.IOException -> {
                        val endpoint = if (call.method == "request") runCatching { URL(call.argument<String>("url")) }.getOrNull() else null
                        val stage = when (call.method) {
                            "request" -> when (endpoint?.path) {
                                "/x/web-interface/view" -> "读取分 P 目录"
                                "/x/player/v2" -> "获取字幕目录"
                                else -> "读取网络资料"
                            }
                            "download" -> "读写本机下载文件"
                            "duration" -> "读取视频时长"
                            "frames" -> "提取画面"
                            "audio" -> "读取音频"
                            else -> "处理视频"
                        }
                        "${stage}${endpoint?.host?.let { " · $it" }.orEmpty()}：${videoIoReason(e)}"
                    }
                    is IllegalStateException, is IllegalArgumentException -> e.message?.take(160) ?: "视频处理失败"
                    else -> "处理视频失败（${e.javaClass.simpleName}）"
                }
                val code = when {
                    e is VideoStorageFull || isStorageFull(e) -> "no_space"
                    e is VideoSourceChanged -> "source_changed"
                    id == session && (network.activeNetwork != selected || !allowed(selected,cellular)) -> "network"
                    else -> "video"
                }
                main.post { if (!disposed) result.error(code, message, null) }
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

}
