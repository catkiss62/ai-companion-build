package com.aicompanion.localfirst.singing

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.Message
import android.os.PowerManager
import android.os.Messenger
import java.io.File
import java.util.UUID
import java.util.concurrent.CancellationException
import java.util.concurrent.Executors

internal object SongIpc {
    const val BEGIN = 1
    const val RENDER = 2
    const val STATUS = 3
    const val CANCEL = 4
    const val END = 5
    fun reply(target: Messenger?, request: Int, data: Bundle = Bundle()) {
        runCatching { target?.send(Message.obtain(null, request).apply { this.data = data }) }
    }
    fun error(message: String, code: String = "singing") = Bundle().apply {
        putString("error", message)
        putString("errorCode", code)
    }
}

/** The ONNX allocator and codec live outside the chat/Live2D process. */
class SingingService : Service() {
    private val ui = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private var active: String? = null
    private var owner: IBinder? = null
    private var ownerDeath: IBinder.DeathRecipient? = null
    private var wake: PowerManager.WakeLock? = null
    @Synchronized private fun acquireCpu() {
        if (stopWork) throw CancellationException()
        val manager = getSystemService(PowerManager::class.java)
        wake = manager.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "AICompanion:Singing").apply {
            setReferenceCounted(false)
            acquire(6 * 60 * 60_000L)
        }
    }
    @Synchronized private fun releaseCpu() {
        wake?.let { if (it.isHeld) it.release() }
        wake = null
    }

    private fun clearOwner() {
        val death = ownerDeath
        if (death != null) runCatching { owner?.unlinkToDeath(death, 0) }
        owner = null
        ownerDeath = null
    }
    private fun watchOwner(binder: IBinder) {
        if (owner == binder) return
        clearOwner()
        val death = IBinder.DeathRecipient {
            ui.post {
                if (owner == binder) {
                    stopWork = true
                    cancelled = true
                    if (!rendering) {
                        active = null
                        releaseForeground()
                    }
                }
            }
        }
        binder.linkToDeath(death, 0)
        owner = binder
        ownerDeath = death
    }
    private var rendering = false
    private var cancelled = false
    @Volatile private var stopWork = false
    @Volatile private var phase = "waiting"
    @Volatile private var fraction = 0f
    private var lastId: String? = null
    private var lastResult = Bundle()
    private val waiters = mutableListOf<Pair<Messenger?,Int>>()
    private val orphan = Runnable {
        if (!rendering) {
            active = null
            releaseForeground()
        }
    }
    private val incoming = Messenger(Handler(Looper.getMainLooper()) { request ->
        val data = request.data
        val id = data.getString("jobId").orEmpty()
        val to = request.replyTo
        val seq = request.arg1
        fun send(bundle: Bundle = Bundle()) = SongIpc.reply(to, seq, bundle)
        try {
            require(id.isNotEmpty() && id.length <= 128) { "歌曲任务编号无效" }
            when (request.what) {
                SongIpc.BEGIN, SongIpc.RENDER -> {
                    check(active == null || active == id) { "已有歌曲正在制作" }
                    check(!rendering) { "这首歌曲正在生成" }
                    check(request.what != SongIpc.RENDER || active != id || !cancelled) { "歌曲任务已取消" }
                    watchOwner(requireNotNull(to).binder)
                    active = id
                    cancelled = false
                    stopWork = false
                    ui.removeCallbacks(orphan)
                    if (request.what == SongIpc.BEGIN) {
                        phase = "waiting"
                        fraction = 0f
                        ui.postDelayed(orphan, 15 * 60_000L)
                        send()
                    } else {
                        rendering = true
                        phase = "decode"
                        fraction = 0f
                        worker.execute {
                            var outcome: Bundle
                            try {
                                acquireCpu()
                                outcome = runJob(data)
                            } catch (t: Throwable) {
                                outcome = SongIpc.error(if (stopWork) "歌曲任务已取消" else
                                    t.localizedMessage?.take(360) ?: "歌声引擎出错，请重新尝试",
                                    if (!stopWork && t is SongSegmentException) "segment_range" else "singing")
                            }
                            finally { releaseCpu() }
                            val result = outcome
                            ui.post {
                                lastResult = Bundle(result).apply {
                                    putString("stage", if (result.containsKey("error")) "failed" else "complete")
                                    putDouble("progress", if (result.containsKey("error")) fraction.toDouble() else 1.0)
                                }
                                lastId = id
                                rendering = false
                                active = null
                                send(result)
                                waiters.forEach { SongIpc.reply(it.first, it.second) }
                                waiters.clear()
                                releaseForeground()
                            }
                        }
                    }
                }
                SongIpc.STATUS -> send(if (active == id) Bundle().apply {
                    putString("stage", phase); putDouble("progress", fraction.toDouble())
                } else if (lastId == id) Bundle(lastResult).apply { remove("error") } else Bundle().apply {
                    putString("stage","idle"); putDouble("progress",0.0)
                })
                SongIpc.CANCEL, SongIpc.END -> {
                    if (active == id && rendering) {
                        if (request.what == SongIpc.CANCEL) { cancelled = true; stopWork = true }
                        waiters.add(to to seq)
                    } else {
                        if (active == id) {
                            cancelled = true
                            active = null
                            ui.removeCallbacks(orphan)
                            releaseForeground()
                        }
                        send()
                    }
                }
            }
        } catch (e: Exception) {
            send(SongIpc.error(e.localizedMessage ?: "唱歌任务失败"))
            if (active == null) releaseForeground()
        }
        true
    })

    private fun runJob(data: Bundle): Bundle {
        val base = applicationInfo.dataDir.let(::File).canonicalFile
        fun local(key: String): File {
            val path = data.getString(key) ?: error("歌曲缺少 $key")
            val file = File(path).canonicalFile
            require(file.path.startsWith(base.path + File.separator)) { "歌曲文件位置无效" }
            return file
        }
        val model = local("modelDir")
        val source = local("inputPath")
        val output = local("outputPath")
        val songRoot = File(filesDir, "singing").canonicalFile
        val inputRoot = File(cacheDir, "singing").canonicalFile
        val legalPart = Regex("[0-9a-f-]{36}\\.[0-9a-f-]{36}\\.part")
        require(output.parentFile == File(songRoot, "songs") && legalPart.matches(output.name) && !output.exists()) {
            "歌曲输出位置无效"
        }
        require(model == File(songRoot, "models/current") && model.isDirectory) { "请先导入歌声模型包" }
        val segment = SongSegment(data.getLong("segmentStartMs"), data.getLong("segmentEndMs"))
        val pitchMode = data.getString("pitchMode") ?: "original"
        val semitones = when (pitchMode) {
            "original" -> 0
            "octave" -> 12
            else -> {
                require(Regex("shift:-?[1-8]").matches(pitchMode)) { "歌声音高档位无效" }
                pitchMode.substringAfter(':').toInt()
            }
        }
        val resumeRoot = File(cacheDir, "singing-resume").canonicalFile
        val checkpointDir = if (data.containsKey("checkpointDir")) local("checkpointDir") else null
        val outer = checkpointDir?.let { SingingCachePaths.outer(resumeRoot, it) }
        val recordId = data.getString("recordId").orEmpty()
        val accompaniment = if (data.containsKey("accompanimentPath")) local("accompanimentPath") else null
        if (outer != null) {
            require(recordId.matches(Regex("[0-9a-f-]{36}")) && output.name.substringBefore('.') == recordId &&
                output.name.substringAfter('.').substringBefore('.') == data.getString("jobId")) { "歌曲任务身份不匹配" }
            require(source == File(outer, "source.audio") && source.isFile &&
                (accompaniment == null || accompaniment == File(outer, "accompaniment.audio") && accompaniment.isFile)) {
                "歌曲音源位置无效"
            }
        } else {
            require(source.path.startsWith(inputRoot.path + File.separator) && source.isFile &&
                (accompaniment == null || accompaniment.path.startsWith(inputRoot.path + File.separator) && accompaniment.isFile)) {
                "歌曲音源位置无效"
            }
        }
        val aCappella = data.getBoolean("aCappella")
        val preSeparated = data.getBoolean("inputIsVocals") || accompaniment != null
        val jobRoot = File(cacheDir, "singing-native").apply { mkdirs() }
        // Only one render worker can own this directory, including after a process restart.
        jobRoot.listFiles()?.forEach { it.deleteRecursively() }
        val work = File(jobRoot, UUID.randomUUID().toString()).apply { check(mkdir()) { "无法创建歌曲临时目录" } }
        var keep = false
        fun update(stage: String, done: Float) {
            if (stopWork || Thread.currentThread().isInterrupted) throw CancellationException()
            phase = stage
            val within = done.coerceIn(0f, 1f)
            fraction = when (stage) {
                "decode" -> within * .04f
                "separate" -> .04f + within * .30f
                "convert" -> .34f + within * .63f
                else -> .97f + within * .03f
            }
        }
        try {
            output.parentFile!!.mkdirs()
            val cache = checkpointDir?.let { dir ->
                val sourceId = SingingCheckpoints.sha(source) { update("decode", 0f) }
                require(sourceId == data.getString("sourceIdentity")) { "下载音源与任务不符，请重新下载" }
                val manifest = File(model, "manifest.json")
                require(manifest.canonicalFile == manifest && manifest.length() in 1..65536) { "歌声模型清单无效" }
                val identity = listOf(recordId, sourceId, accompaniment?.let { SingingCheckpoints.sha(it) { update("decode", 0f) } },
                    SingingCheckpoints.sha(manifest), preSeparated, aCappella, segment.startMs, segment.endMs, semitones)
                SingingCheckpoints(dir, identity.joinToString("\n"))
            }
            val hasBand = accompaniment != null && !aCappella
            val names = if (hasBand) listOf("source.raw", "stems.raw") else listOf("source.raw")
            fun decode(paths: List<File>) {
                SongPcm(paths[0], 2).use { stream ->
                    SingingDecode.extract(source, stream, segment) { update("decode", it * if (hasBand) .5f else 1f) }
                }
                if (hasBand) SongPcm(paths[1], 2).use { stream ->
                    SingingDecode.extract(accompaniment!!, stream, segment) { update("decode", .5f + .5f * it) }
                }
            }
            val tracks = cache?.stage("decoded", names, { update("decode", 0f) }, ::decode)
                ?: names.map { File(work, it) }.also(::decode)
            update("decode", 1f)
            SongPcm(tracks.first(), 2).use { stream ->
                val band = tracks.getOrNull(1)?.let { SongPcm(it, 2) }
                try {
                    val mix = File(work, "mix.wav")
                    SingingPipeline.render(model, stream, band, preSeparated, aCappella, work, mix, cache, semitones, ::update)
                    update("mix", 1f)
                    check(mix.renameTo(output)) { "歌曲制作完成，但无法保存到记录目录" }
                } finally { band?.close() }
                update("mix", 1f)
                keep = true
                return Bundle().apply {
                    putString("path", data.getString("outputPath"))
                    putLong("durationMs", stream.frames * 1000L / SONG_RATE)
                    putInt("pitchSemitones", semitones)
                }
            }
        } finally {
            if (!keep) output.delete()
            work.deleteRecursively()
        }
    }

    override fun onBind(intent: Intent?): IBinder = incoming.binder

    private fun releaseForeground() {
        clearOwner()
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val name = "singing_generation"
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel(name, "唱歌", NotificationManager.IMPORTANCE_LOW))
            Notification.Builder(this, name)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        packageManager.getLaunchIntentForPackage(packageName)?.let {
            builder.setContentIntent(PendingIntent.getActivity(this, 0, it,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT))
        }
        val notification = builder.setSmallIcon(android.R.drawable.ic_media_play)
            .setContentTitle("小鲸鱼正在准备歌曲").setContentText("点开聊天可查看制作进度")
            .setOnlyAlertOnce(true).setOngoing(true).build()
        if (Build.VERSION.SDK_INT >= 29) {
            val type = if (Build.VERSION.SDK_INT >= 35) ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING
                else ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
            startForeground(41285, notification, type)
        } else startForeground(41285, notification)
        if (!rendering && active == null) {
            ui.removeCallbacks(orphan)
            ui.postDelayed(orphan, 60_000L)
        }
        return START_NOT_STICKY
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        stopWork = true
        releaseCpu()
        releaseForeground()
    }

    override fun onDestroy() {
        stopWork = true
        clearOwner()
        releaseCpu()
        worker.shutdownNow()
        ui.removeCallbacks(orphan)
        super.onDestroy()
    }
}
