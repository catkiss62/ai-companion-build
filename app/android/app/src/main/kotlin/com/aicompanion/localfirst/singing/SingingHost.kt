package com.aicompanion.localfirst.singing

import android.app.Activity
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.Message
import android.os.Messenger
import android.os.StatFs
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors

internal class SingingHost(private val activity: Activity, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "com.aicompanion.localfirst/singing")
    private val ui = Handler(Looper.getMainLooper())
    private var nextId = 0
    private val requests = mutableMapOf<Int, (Bundle) -> Unit>()
    private val queued = mutableListOf<Message>()
    private var remote: Messenger? = null
    private var bound = false
    private var heldId: String? = null
    private var picker: MethodChannel.Result? = null
    private val pickerIo = Executors.newSingleThreadExecutor()
    private val wavExport = SingingWavExport(activity, pickerIo)
    private val receiver = Messenger(Handler(Looper.getMainLooper()) { msg ->
        requests.remove(msg.what)?.invoke(msg.data)
        true
    })
    private val connection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, service: IBinder?) {
            if (service == null) { failAll(); return }
            remote = Messenger(service)
            try {
                for (msg in queued) remote!!.send(msg)
                queued.clear()
            } catch (_: Exception) { failAll() }
        }
        override fun onServiceDisconnected(name: ComponentName?) = failAll()
        override fun onBindingDied(name: ComponentName?) = failAll()
        override fun onNullBinding(name: ComponentName?) = failAll()
    }

    private fun unbind() {
        if (bound) runCatching { activity.unbindService(connection) }
        bound = false
        remote = null
    }

    private fun failAll() {
        heldId = null
        unbind()
        queued.clear()
        val callbacks = requests.values.toList()
        requests.clear()
        callbacks.forEach { it(SongIpc.error("歌声进程已中断，可从唱歌记录重试")) }
    }

    init {
        channel.setMethodCallHandler { call, result ->
            try {
                if (call.method == "availableSpace") {
                    result.success(StatFs(activity.cacheDir.absolutePath).availableBytes)
                    return@setMethodCallHandler
                }
                if (call.method == "saveRecording") {
                    check(picker == null) { "正在选择歌声模型包" }
                    wavExport.start(call.argument<String>("path").orEmpty(),
                        call.argument<String>("title").orEmpty(), result)
                    return@setMethodCallHandler
                }
                if (call.method == "pickPack") {
                    check(picker == null && !wavExport.busy) { "请先完成当前文件操作" }
                    picker = result
                    try {
                        activity.startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "*/*"
                        }, PICK_PACK)
                    } catch (e: Exception) { picker = null; throw e }
                    return@setMethodCallHandler
                }
                val op = when (call.method) {
                    "begin" -> SongIpc.BEGIN
                    "render" -> SongIpc.RENDER
                    "status" -> SongIpc.STATUS
                    "cancel" -> SongIpc.CANCEL
                    "end" -> SongIpc.END
                    else -> { result.notImplemented(); return@setMethodCallHandler }
                }
                val job = call.argument<String>("jobId") ?: error("缺少歌曲任务编号")
                val data = Bundle().apply {
                    putString("jobId", job)
                    for (key in listOf("inputPath", "modelDir", "outputPath", "accompanimentPath",
                        "recordId", "checkpointDir", "sourceIdentity", "pitchMode")) {
                        call.argument<String>(key)?.let { putString(key, it) }
                    }
                    for (key in listOf("segmentStartMs", "segmentEndMs")) {
                        val value = call.argument<Number>(key) ?: continue
                        require(value is Int || value is Long) { "歌曲起止时间必须是整数毫秒" }
                        putLong(key, value.toLong())
                    }
                    putBoolean("aCappella", call.argument<Boolean>("aCappella") == true)
                    putBoolean("inputIsVocals", call.argument<Boolean>("inputIsVocals") == true)
                }
                if ((op == SongIpc.BEGIN || op == SongIpc.RENDER) && heldId != job) {
                    if (heldId != null) error("已有歌曲正在制作")
                    val intent = Intent(activity, SingingService::class.java)
                    try {
                        if (Build.VERSION.SDK_INT >= 26) activity.startForegroundService(intent) else activity.startService(intent)
                    } catch (e: IllegalStateException) {
                        throw IllegalStateException("系统暂不允许从后台开始制作歌曲，请回到 App 点重试。", e)
                    }
                    heldId = job
                }
                val seq = ++nextId
                requests[seq] = { reply ->
                    val error = reply.getString("error")
                    if (heldId == job && (op == SongIpc.END || op == SongIpc.CANCEL ||
                            (op == SongIpc.RENDER || op == SongIpc.BEGIN) && error != null)) heldId = null
                    if (error == null) {
                        @Suppress("DEPRECATION")
                        result.success(if (op == SongIpc.RENDER || op == SongIpc.STATUS)
                            reply.keySet().associateWith { reply.get(it) } else null)
                    } else result.error(reply.getString("errorCode") ?: "singing", error, null)
                    if (heldId == null && requests.isEmpty()) unbind()
                }
                val msg = Message.obtain(null, op).apply { arg1 = seq; this.data = data; replyTo = receiver }
                try {
                    if (remote != null) remote!!.send(msg) else {
                        queued.add(msg)
                        if (!bound) {
                            bound = activity.bindService(Intent(activity, SingingService::class.java), connection, Context.BIND_AUTO_CREATE)
                            check(bound)
                        }
                    }
                } catch (_: Exception) { failAll() }
            } catch (e: Exception) { result.error("singing", e.localizedMessage ?: "唱歌操作失败", null) }
        }
    }

    fun handleResult(code: Int, status: Int, intent: Intent?): Boolean {
        if (wavExport.handleResult(code, status, intent)) return true
        if (code != PICK_PACK) return false
        val result = picker ?: return true
        val uri = intent?.data
        if (status != Activity.RESULT_OK || uri == null) {
            picker = null
            result.success(null)
            return true
        }
        pickerIo.execute {
            var file: File? = null
            try {
                val dir = File(activity.cacheDir, "singing-import").apply { mkdirs() }
                // Clean abandoned selections (for example after Android terminated the import screen).
                val cutoff = System.currentTimeMillis() - 24 * 3600_000L
                dir.listFiles()?.filter { it.lastModified() < cutoff }?.forEach { it.delete() }
                val dest = File.createTempFile("song-", ".zip", dir)
                file = dest
                activity.contentResolver.openInputStream(uri)?.use { input ->
                    dest.outputStream().buffered().use { output ->
                        val buffer = ByteArray(128 * 1024)
                        var total = 0L
                        while (true) {
                            if (Thread.currentThread().isInterrupted) error("导入已中断")
                            val n = input.read(buffer)
                            if (n < 0) break
                            total += n
                            require(total <= 1536L * 1024 * 1024) { "模型包超过 1.5 GiB" }
                            output.write(buffer, 0, n)
                        }
                    }
                } ?: error("无法读取选中的模型包")
                ui.post { if (picker === result) { picker = null; result.success(dest.absolutePath) } else dest.delete() }
            } catch (e: Exception) {
                file?.delete()
                ui.post { if (picker === result) { picker = null; result.error("singing", e.localizedMessage, null) } }
            }
        }
        return true
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        picker?.success(null)
        picker = null
        wavExport.dispose()
        pickerIo.shutdownNow()
        // Detaching this engine drops its result callback. Cancel the old attempt
        // before unbinding so the recreated engine can retry the original card.
        heldId?.let { id ->
            runCatching { remote?.send(Message.obtain(null, SongIpc.CANCEL).apply {
                data = Bundle().apply { putString("jobId", id) }
            }) }
        }
        failAll()
    }

    private companion object { const val PICK_PACK = 37812 }
}
