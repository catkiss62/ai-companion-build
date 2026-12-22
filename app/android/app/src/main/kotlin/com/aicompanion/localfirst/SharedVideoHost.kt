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

/** Register on the method channel before queuing work. A socket may not exist
 * yet when the Dart client times out and closes just this request. */
internal class SharedVideoRequests {
    private val pending = ConcurrentHashMap<String, Ticket>()

    inner class Ticket(private val key: String) {
        val active get() = pending[key] === this
        fun checkActive() = check(active) { "这次视频请求已取消" }
        fun finish() { pending.remove(key, this) }
    }

    fun register(key: String): Ticket? {
        if (key.isEmpty() || key == "download") return null
        val ticket = Ticket(key)
        return if (pending.putIfAbsent(key, ticket) == null) ticket else null
    }

    fun abort(key: String) = pending.remove(key) != null
    fun clear() = pending.clear()
}

/** All connections, including model uploads, use the permitted network selected
 * for this session. Losing the network never migrates the socket to mobile data. */
class SharedVideoHost(activity: android.app.Activity, messenger: BinaryMessenger) {
    private val context = activity.applicationContext
    private val network = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
    private val cacheFiles = VideoCacheFiles(context)
    private val root = cacheFiles.tasks
    @Volatile private var dir: File? = null
    @Volatile private var cellular = false
    @Volatile private var service = false
    private val serviceIntent = android.content.Intent(context,SharedVideoService::class.java)
    private fun route(net: Network?): VideoNetworkRoute? {
        val cap = net?.let(network::getNetworkCapabilities) ?: return null
        val vpn = cap.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
        // VPNs can expose both their tunnel and their physical transport on
        // the default network. Unmetered alone doesn't prove a Wi-Fi route.
        return VideoNetworkRoute(vpn, cap.hasTransport(NetworkCapabilities.TRANSPORT_WIFI),
            cap.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR))
    }
    private val preferences = context.getSharedPreferences("shared_video_network", Context.MODE_PRIVATE)
    private val traceLock = Any()
    // Fixed labels and HTTP status only. Keep neither address, filename, BV, CID nor session ID.
    private fun trace(event: String, route: VideoNetworkRoute?, mode: String = "", http: Int? = null) {
        synchronized(traceLock) {
            val history = runCatching { org.json.JSONArray(preferences.getString("events", "[]")) }.getOrDefault(org.json.JSONArray())
            while (history.length() >= 32) history.remove(0)
            history.put(org.json.JSONObject().apply {
                put("at", System.currentTimeMillis()); put("event", event)
                put("route", route?.label ?: "offline")
                if (mode.isNotEmpty()) put("format", mode)
                if (http != null) put("http", http)
            })
            preferences.edit().putString("events", history.toString()).apply()
        }
    }
    private val releaseIdleService = Runnable { stopService() }
    private var inNetworkGrace = false
    private fun stopService() {
        main.removeCallbacks(releaseIdleService)
        inNetworkGrace = false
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
    private val picker = LocalVideoPicker(activity, worker, cacheFiles.ownership)
    private val cacheChannel = VideoCacheChannel(context, cacheFiles, main, worker) {
        readManifest()?.let { org.json.JSONObject(it.toString(Charsets.UTF_8)) }
    }
    private fun readManifest() = synchronized(manifest) {
        try { manifest.readFully() } catch (_: java.io.FileNotFoundException) { null }
    }
    fun onPickerResult(code: Int, status: Int, data: android.content.Intent?) = picker.onResult(code,status,data)
    @Volatile private var localUri: android.net.Uri? = null
    private val sockets = ConcurrentHashMap<String, HttpURLConnection>()
    private val requests = SharedVideoRequests()
    @Volatile private var session = ""
    @Volatile private var selected: Network? = null
    @Volatile private var selectedRoute: VideoNetworkRoute? = null
    @Volatile private var invalidated = false
    private var observedNetwork = network.activeNetwork
    private var observedRoute = route(observedNetwork)
    @Volatile private var routeRevision = 0
    private var disposed = false

    // Callbacks may already be queued when a new session starts. Recheck the
    // current system default on the main thread before invalidating its owner.
    private fun observeRoute() {
        if (disposed) return
        val current = network.activeNetwork
        val state = route(current)
        if (observedNetwork == current && observedRoute == state) return
        observedNetwork = current
        observedRoute = state
        routeRevision++
        if (session.isNotEmpty() && (current != selected || state != selectedRoute)) {
            invalidated = true
            trace("network_changed", state)
            sockets.values.forEach { it.disconnect() }
        }
        channel.invokeMethod("networkChanged", routeRevision)
    }
    private val networkCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) { main.post { observeRoute() } }
        override fun onLost(network: Network) { main.post { observeRoute() } }
        override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) { main.post { observeRoute() } }
    }

    private var monitoring = false

    private fun ensureMonitoring() {
        if (!monitoring) {
            monitoring = runCatching { network.registerDefaultNetworkCallback(networkCallback) }.isSuccess
        }
    }

    private fun isConnected() = !invalidated && selected != null &&
        network.activeNetwork == selected && route(selected)?.let { it == selectedRoute && it.allowed(cellular) } == true

    init {
        worker.execute { File(context.cacheDir, "shared_video_preview").deleteRecursively() }
        channel.setMethodCallHandler(::handle)
    }

    private fun stop() {
        session = ""
        requests.clear()
        selected = null
        selectedRoute = null
        invalidated = false
        localUri = null
        sockets.values.forEach { it.disconnect() }
        dir = null
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        disposed = true
        if (monitoring) network.unregisterNetworkCallback(networkCallback)
        cacheChannel.dispose()
        stop()
        stopService()
        worker.shutdown()
        records.shutdown()
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "cacheReviewVideo" &&
            (session.isEmpty() || call.argument<String>("session") != session ||
             dir?.name != call.argument<String>("job") || localUri != null)) {
            result.success(false)
            return
        }
        if (cacheChannel.handle(call, result)) return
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
                cacheChannel.activate(scope)
                records.execute {
                    try {
                        val raw = readManifest()
                        if (raw != null) {
                            val job = org.json.JSONObject(raw.toString(Charsets.UTF_8))
                            if (job.optString("scope") != scope) {
                                val target = jobDir(job.getString("id"))
                                worker.execute { picker.clear(target) }
                                synchronized(manifest) { manifest.delete() }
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
                            val raw = readManifest()?.toString(Charsets.UTF_8).orEmpty()
                            val keep = if (raw.isBlank()) "" else org.json.JSONObject(raw).optString("id")
                            worker.execute { root.listFiles()?.filter { it.name != keep }?.forEach { picker.clear(it) } }
                            raw
                        } else {
                            val bytes = call.argument<String>("value")!!.toByteArray()
                            synchronized(manifest) {
                                val stream = manifest.startWrite()
                                try { stream.write(bytes); manifest.finishWrite(stream) }
                                catch (e: Exception) { manifest.failWrite(stream); throw e }
                            }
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
            "connectedSession" -> { result.success(id == session && isConnected()); return }
            "network" -> {
                ensureMonitoring()
                val state = route(network.activeNetwork)
                val mobile = call.argument<Boolean>("mobile") == true
                val allowed = state?.allowed(mobile) == true
                result.success(if (call.argument<Boolean>("withReason") == true)
                    mapOf("allowed" to allowed, "reason" to state?.waitingReason(mobile)) else allowed)
                return
            }
            "downloadDiagnostics" -> { result.success(preferences.getString("events", "[]")); return }
            "waitForNetwork" -> {
                // Keep the existing foreground slot briefly for a handoff only.
                // Repeated failed probes must not extend the grace period.
                if (service && !SharedVideoService.timedOut) {
                    if (!inNetworkGrace) {
                        inNetworkGrace = true
                        main.postDelayed(releaseIdleService, 20_000L)
                    }
                    SharedVideoService.showWait(call.argument<Boolean>("mobile") == true)
                } else stopService()
                result.success(null)
                return
            }
            "finishJob" -> { stopService(); result.success(null); return }
            "resetChangedTransfer" -> {
                val target = jobDir(requireNotNull(call.argument<String>("job")))
                worker.execute {
                    try {
                        resetIncompleteVideoTrack(target, "video")
                        resetIncompleteVideoTrack(target, "audio")
                        main.post { result.success(null) }
                    } catch (e: Exception) {
                        main.post { result.error("disk", "无法重置媒体下载断点", null) }
                    }
                }
                return
            }
            "clearJob" -> {
                val target = jobDir(call.argument<String>("job")!!)
                worker.execute { val removed = picker.clear(target)
                    main.post { if (removed) result.success(null) else result.error("disk","临时文件未能清理",null) } }
                return
            }
            "begin", "beginReview" -> {
                val review = call.method == "beginReview"
                if (review && session.isNotEmpty()) {
                    result.error("review_busy", "正在处理另一段视频", null)
                    return
                }
                stop()
                ensureMonitoring()
                observeRoute()
                val active = network.activeNetwork
                val chosenRoute = route(active)
                cellular = call.argument<Boolean>("mobile") == true
                val job = call.argument<String>("job")
                if (chosenRoute?.allowed(cellular) != true) {
                    trace("waiting_permission", chosenRoute)
                    result.error("network", if (cellular) "等待可用网络" else "等待 Wi-Fi", chosenRoute?.waitingReason(cellular))
                    return
                }
                if (!review && job != null && service && SharedVideoService.timedOut) stopService()
                if (!review && job != null && !service) {
                    try {
                        SharedVideoService.prepareStart()
                        if (android.os.Build.VERSION.SDK_INT >= 26) context.startForegroundService(serviceIntent)
                        else context.startService(serviceIntent)
                        service = true
                    } catch (_: IllegalStateException) {
                        result.error("foreground","回到聊天后可继续视频任务",null); return
                    } catch (_: SecurityException) {
                        result.error("foreground","系统暂时不允许启动视频服务",null); return
                    }
                } else if (!review && job != null && inNetworkGrace) {
                    main.removeCallbacks(releaseIdleService)
                    inNetworkGrace = false
                    SharedVideoService.showWait(null)
                }
                localUri = call.argument<String>("localUri")?.let(LocalVideoInput::uri)
                session = UUID.randomUUID().toString()
                selected = active
                selectedRoute = chosenRoute
                dir = if (job != null) jobDir(job) else File(context.cacheDir,"shared_video_preview")
                result.success(session)
                return
            }
            "end" -> { if (id == session) stop(); result.success(null); return }
            "abortRequest" -> {
                val key = call.argument<String>("key").orEmpty()
                if (id == session && requests.abort(key)) sockets.remove(key)?.disconnect()
                result.success(null)
                return
            }
        }
        val ticket = if (call.method == "request") {
            if (id.isEmpty() || id != session) {
                result.error("video", "这次阅读已结束", null)
                return
            }
            requests.register(call.argument<String>("key").orEmpty()) ?: run {
                result.error("video", "视频请求标识无效或重复", null)
                return
            }
        } else null
        worker.execute {
            try {
                var lastNetworkCheck = -1000L
                fun check() {
                    check(id.isNotEmpty() && session == id) { "这次阅读已结束" }
                    ticket?.checkActive()
                    check(!invalidated) { "网络已切换" }
                    val now = android.os.SystemClock.elapsedRealtime()
                    if (now - lastNetworkCheck < 500) return
                    lastNetworkCheck = now

                    check(!SharedVideoService.timedOut || !service) { "系统已结束本次后台时段，请继续阅读" }
                    check(isConnected()) { "网络已切换" }
                }
                check()
                val dir = checkNotNull(dir)
                dir.mkdirs()
                val local = localUri
                val source = LocalVideoInput(context,local,dir)
                val data: Any? = when (call.method) {
                    "request" -> request(call, ::check)
                    "downloadPlan" -> {
                        val state = checkNotNull(selectedRoute)
                        val preference = preferences.getString("format_${state.label}", null)
                        mapOf("html5" to state.preferMp4(storedVideoFormat(dir), preference),
                            "complete" to isCompletedVideoTrack(dir, "video"), "revision" to routeRevision,
                            "bytes" to File(dir, "video").length(), "audioComplete" to isCompletedVideoTrack(dir, "audio"),
                            "muxed" to File(dir, "video-muxed").takeIf { it.isFile }?.readText()?.toBooleanStrictOrNull())
                    }
                    "download" -> {
                        val track = call.argument<String>("track")!!
                        val mode = if (call.argument<Boolean>("html5") == true) "mp4" else "dash"
                        val state = selectedRoute
                        if (track == "video") trace("download", state, mode)
                        val downloaded = SharedVideoDownload({ address -> open(address,"download",::check) }, ::check,
                            { conn -> sockets.remove("download",conn); conn.disconnect() },
                            { bytes,total,canPause -> main.post { if (session == id && !disposed)
                                channel.invokeMethod("progress",mapOf("session" to id,"track" to track,
                                    "bytes" to bytes,"total" to total,"canPause" to canPause)) } }
                        ).fetchTrack(dir,track,call.argument<List<String>>("urls").orEmpty(),
                            call.argument<String>("bvid"),call.argument<Int>("page") ?: 1,
                            call.argument<Boolean>("html5") == true)
                        check()
                        if (track == "video") call.argument<Boolean>("muxed")?.let {
                            writeVideoSourceMarker(File(dir, "video-muxed"), it.toString())
                        }
                        if (track == "video" && state != null && downloaded["cached"] != true) {
                            preferences.edit().putString("format_${state.label}", mode).apply()
                            trace(when {
                                downloaded["restarted"] == true -> "restarted_track"
                                downloaded["resumed"] == true -> "verified_range"
                                else -> "complete"
                            }, state, mode)
                        }
                        downloaded
                    }
                    "reviewFrame" -> SharedVideoFrames.reviewFrame(source, requireNotNull(call.argument<Number>("atMs")).toLong())
                    "duration" -> SharedVideoFrames.duration(source)
                    "frames" -> SharedVideoFrames.read(source, call, ::check)
                    "embeddedSubtitles" -> SharedVideoSubtitles.read(source, call.argument<Number>("duration")!!.toLong(), ::check)
                    "subtitleStrip" -> VideoSubtitleStrip.read(source, call.argument<Number>("start")!!.toLong(),
                        call.argument<Number>("end")!!.toLong(), call.argument<Boolean>("requested") == true, ::check)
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
                                "/x/web-interface/view", "/x/player/pagelist" -> "读取分 P 目录"
                                "/x/player/playurl" -> "获取媒体地址"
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
                    id == session && service && SharedVideoService.timedOut -> "foreground"
                    id == session && !isConnected() -> "network"
                    // Only a broken subscription POST on the same live route
                    // is eligible for the image transport's short retry.
                    id == session && ticket?.active == true &&
                        call.argument<Boolean>("subscriptionVision") == true &&
                        e is java.io.IOException && !(SharedVideoService.timedOut && service) -> "vision_io"
                    e is VideoTrackDenied -> "video_track_denied"
                    e is VideoRouteFailure -> "media_unavailable"
                    e is java.io.IOException && call.method == "request" &&
                        runCatching { URL(call.argument<String>("url")).path }.getOrNull() == "/x/player/playurl" -> "media_unavailable"
                    else -> "video"
                }
                val lookup = if (call.method == "request")
                    runCatching { URL(call.argument<String>("url")) }.getOrNull()?.takeIf { it.path == "/x/player/playurl" } else null
                if (id == session && (call.method == "download" || lookup != null)) {
                    val status = Regex("""HTTP (\d{3})""").find(message)?.groupValues?.get(1)?.toIntOrNull()
                    val event = when {
                        code == "network" -> "network_changed"
                        code == "source_changed" -> "source_changed"
                        message.contains("域名解析") -> "dns_failure"
                        message.contains("超时") -> "timeout"
                        message.contains("HTTPS") -> "tls_failure"
                        status != null -> "http_error"
                        code == "no_space" -> "storage_full"
                        else -> "transfer_error"
                    }
                    val html5 = call.argument<Boolean>("html5") == true || lookup?.query?.split('&')?.contains("fnval=0") == true
                    trace(event, selectedRoute, if (html5) "mp4" else "dash", status)
                }
                val detail = if (code == "network") route(network.activeNetwork)?.waitingReason(cellular) else null
                main.post { if (!disposed) result.error(code, message, detail) }
            } finally {
                ticket?.finish()
            }
        }
    }

    private fun open(address: String, key: String, check: () -> Unit): HttpURLConnection {
        check()
        val url = URL(address)
        require(url.protocol == "https") { "视频请求需要 HTTPS" }
        val conn = (checkNotNull(selected).openConnection(url) as HttpURLConnection)
        conn.instanceFollowRedirects = false
        conn.connectTimeout = if (key == "download") 10_000 else 20_000
        conn.readTimeout = if (key == "download") 20_000 else 100_000
        conn.setRequestProperty("Accept-Encoding", "identity")
        sockets[key] = conn
        // A session can be superseded while constructing the connection.
        try {
            check()
        } catch (e: Exception) {
            sockets.remove(key, conn)
            conn.disconnect()
            throw e
        }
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
                check()
                conn.outputStream.use {
                    check()
                    it.write(body)
                }
            }
            check()
            val status = conn.responseCode
            if (conn.url.path == "/x/player/playurl") {
                val mode = if (conn.url.query?.split('&')?.contains("fnval=0") == true) "mp4" else "dash"
                trace(if (status >= 400) "lookup_http_error" else "lookup", selectedRoute, mode, status)
            }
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
                "retryAfter" to conn.getHeaderField("Retry-After").orEmpty(),
                "location" to conn.getHeaderField("Location").orEmpty())
        } finally { sockets.remove(key); conn.disconnect() }
    }

}
