package com.aicompanion.localfirst.qq

import android.app.*
import org.json.JSONArray
import org.json.JSONObject
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import com.aicompanion.localfirst.MainActivity
import com.aicompanion.localfirst.CompanionRuntimeState
import com.aicompanion.localfirst.NativeTtsBridge
import com.aicompanion.localfirst.R
import io.flutter.FlutterInjector
import com.aicompanion.localfirst.memory.MemoryEmbeddingBridge
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel

/** Standalone opt-in host. No overlay/window/screen control; silent TTS export only. */
class QqPrivateService : Service() {
    private var engine: FlutterEngine? = null
    private var channel: MethodChannel? = null
    private var leaseBridge: MethodChannel? = null
    private var voiceBridge: NativeTtsBridge? = null
    private val main = Handler(Looper.getMainLooper())
    private var alive = false
    private var dartReady = false
    private var stoppingForRestore = false
    private var failures = 0
    private var retryPending = false
    private var recoveryGeneration = 0L

    override fun onCreate() {
        super.onCreate()
        if (!enabled(this) || prefs(this).getBoolean("blocked", false)) { stopSelf(); return }
        alive = true
        live = this
        try {
            if (Build.VERSION.SDK_INT >= 26) {
                getSystemService(NotificationManager::class.java).createNotificationChannel(
                    NotificationChannel(CHANNEL, "QQ 陪伴连接", NotificationManager.IMPORTANCE_LOW)
                )
            }
            val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
            val notification = (if (Build.VERSION.SDK_INT >= 26) Notification.Builder(this, CHANNEL)
                else Notification.Builder(this))
                .setSmallIcon(R.drawable.companion_launcher_icon)
                .setContentTitle("Little Whale · QQ 连接")
                .setContentText("独立连接已开启，可在 App 能力中关闭")
                .setContentIntent(open).setOngoing(true).build()
            if (Build.VERSION.SDK_INT >= 34) startForeground(ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
            else startForeground(ID, notification)
            writeStatus("connection", "starting")
            launchRuntime()
            main.postDelayed(watchdog, 60000)
        } catch (_: Throwable) {
            // Foreground permission/notification failure cannot be repaired by restarting Dart.
            prefs(this).edit().putBoolean("enabled", false).apply()
            writeStatus("connection", "startup_failed")
            stopSelf()
        }
    }

    private fun launchRuntime() {
        if (!alive || !enabled(this)) return
        retryPending = false
        dartReady = false
        try {
            val loader = FlutterInjector.instance().flutterLoader()
            loader.startInitialization(applicationContext)
            loader.ensureInitializationComplete(applicationContext, null)
            val created = FlutterEngine(applicationContext)
            engine = created
            // The QQ engine shares media with UI and overlay. Expose only
            // the process epoch and bounded recovery diagnostics here.
            leaseBridge = MethodChannel(created.dartExecutor.binaryMessenger, "ai_companion/system").also { bridge ->
                bridge.setMethodCallHandler { call, result ->
                    when (call.method) {
                        "runtimeProcessEpoch" -> result.success(CompanionRuntimeState.runtimeProcessEpoch)
                        "noteLeaseRecovery" -> {
                            CompanionRuntimeState.noteLeaseRecovery(applicationContext, call.arguments)
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                }
            }
            MemoryEmbeddingBridge(applicationContext, created)
            voiceBridge = NativeTtsBridge(applicationContext, created, exportOnly = true)
            channel = MethodChannel(created.dartExecutor.binaryMessenger, RUNTIME).also { ch ->
                ch.setMethodCallHandler { call, result ->
                    when (call.method) {
                        "status" -> {
                            if (alive && engine === created) dartReady = true
                            val kind = call.argument<String>("kind")
                            val code = call.argument<String>("code").orEmpty()
                            if (alive && engine === created && (kind == "connection" || kind == "task") && code.matches(Regex("[a-z_]{1,48}"))) {
                                writeStatus(kind!!, code)
                                if (kind == "connection" && code == "online") failures = 0
                            }
                            result.success(null)
                        }
                        "wakeOptions" -> { channel?.invokeMethod("optionsChanged",null);result.success(null) }
                        "renderSketch" -> { if (alive && engine === created && enabled(this)) QqSvgRenderer.reply(call.argument<String>("svg"), result) else result.error("stopped", "连接已关闭", null) }
                        "enabled" -> result.success(alive && engine === created && enabled(this))
                        "failed" -> {
                            result.success(null)
                            // Ignore callbacks from an engine already replaced by the watchdog.
                            if (alive && engine === created) failed(call.argument<String>("reason") ?: "startup_failed")
                        }
                        else -> result.notImplemented()
                    }
                }
            }
            created.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint(loader.findAppBundlePath(), "qqPrivateBackgroundMain"))
            main.postDelayed({
                if (alive && engine === created && !dartReady) {
                    failed("startup_failed")
                }
            }, 60000)
        } catch (_: Throwable) {
            failed("startup_failed")
        }
    }

    private fun disposeRuntime() {
        leaseBridge?.setMethodCallHandler(null)
        leaseBridge = null
        channel?.setMethodCallHandler(null)
        channel = null
        voiceBridge?.dispose()
        voiceBridge = null
        engine?.destroy()
        engine = null
        dartReady = false
    }

    private fun failed(reason: String) {
        if (!alive || retryPending) return
        val terminal = reason in setOf("credentials_error", "permission_error", "config_missing")
        writeStatus("connection", if (terminal) reason else "startup_failed")
        if (terminal || !autoReconnect(this) || !enabled(this)) {
            prefs(this).edit().putBoolean("enabled", false).putBoolean("blocked", terminal).apply()
            main.post { stopSelf() }
            return
        }
        retryPending = true
        val generation = recoveryGeneration
        failures = (failures + 1).coerceAtMost(6)
        writeStatus("connection", "recovering")
        main.post {
            if (!alive || generation != recoveryGeneration || !autoReconnect(this)) return@post
            disposeRuntime()
            main.postDelayed({
                if (generation == recoveryGeneration) {
                    retryPending = false
                    if (alive && enabled(this) && autoReconnect(this)) launchRuntime()
                }
            }, QqRecoveryPolicy.retryDelay(failures))
        }
    }

    private val watchdog = object : Runnable {
        override fun run() {
            if (!alive) return
            if (autoReconnect(this@QqPrivateService) && enabled(this@QqPrivateService) && dartReady && !retryPending) {
                val owned = engine
                val generation = recoveryGeneration
                var answered = false
                val timeout = Runnable {
                    if (!answered && alive && engine === owned && !retryPending && generation == recoveryGeneration && autoReconnect(this@QqPrivateService) && enabled(this@QqPrivateService)) failed("runtime_unresponsive")
                }
                // A round trip after wake-up avoids treating Android timer suspension as a dead isolate.
                main.postDelayed(timeout, 10000)
                channel?.invokeMethod("ping", null, object : MethodChannel.Result {
                    override fun success(result: Any?) { answered = result == true; if (answered) main.removeCallbacks(timeout) }
                    override fun error(code: String, message: String?, details: Any?) {}
                    override fun notImplemented() {}
                })
            }
            main.postDelayed(this, 60000)
        }
    }

    private fun writeStatus(kind: String, code: String) {
        prefs(this).edit().putString(kind, code).putLong("updated", System.currentTimeMillis()).apply()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (!enabled(this)) { stopSelf(); return START_NOT_STICKY }
        return START_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        recoveryGeneration++
        alive = false
        if (live === this) live = null
        disposeRuntime()
        main.removeCallbacksAndMessages(null)
        super.onDestroy()
        if (stoppingForRestore) maybeRecover(applicationContext)
    }

    companion object {
        private const val CHANNEL = "qq_private_connection_v1"
        private const val ID = 41030
        const val RUNTIME = "ai_companion/qq_private_runtime"
        @Volatile private var live: QqPrivateService? = null
        private fun prefs(context: Context) = context.getSharedPreferences("qq_private_service_v1", Context.MODE_PRIVATE)
        fun enabled(context: Context) = prefs(context).getBoolean("enabled", false)
        fun autoReconnect(context: Context) = prefs(context).getBoolean("autoReconnect", false)
        @Synchronized private fun recordPreference(context: Context, value: Boolean, reason: String) {
            val p = prefs(context)
            val previous = autoReconnect(context)
            val rows = runCatching { JSONArray(p.getString("autoReconnectHistory", "[]")) }.getOrDefault(JSONArray())
            val next = JSONArray().put(JSONObject().put("at", System.currentTimeMillis())
                .put("before", previous).put("after", value).put("reason", reason))
            for (i in 0 until minOf(rows.length(), 19)) next.put(rows.get(i))
            p.edit().putBoolean("autoReconnect", value).putString("autoReconnectReason", reason)
                .putString("autoReconnectHistory", next.toString()).apply()
        }
        fun setAutoReconnect(context: Context, value: Boolean) {
            recordPreference(context, value, "user_setting")
            if (!value) prefs(context).edit().remove("resumeAfterRestore").apply()
            if (!value) live?.let { service ->
                val wasRecovering = service.retryPending
                service.recoveryGeneration++
                service.retryPending = false
                if (wasRecovering || service.engine == null) {
                    prefs(context).edit().putBoolean("enabled", false).putString("connection", "stopped").apply()
                    service.stopSelf()
                }
            }
            if (value) maybeRecover(context)
        }
        fun maybeRecover(context: Context) {
            if (!autoReconnect(context) || !enabled(context) || live != null || prefs(context).getBoolean("blocked", false)) return
            try { launchService(context) } catch (_: Throwable) { /* Retry on the next visible App entry. */ }
        }
        fun finishRestore(context: Context, workAllowed: Boolean) {
            val p = prefs(context)
            if (!p.getBoolean("restoreInProgress", false) && !p.getBoolean("resumeAfterRestore", false)) return
            val resume = p.getBoolean("resumeAfterRestore", false) &&
                autoReconnect(context) && !p.getBoolean("blocked", false)
            val edit = p.edit().remove("restoreInProgress")
            if (resume && workAllowed) edit.putBoolean("enabled", true)
            if (!resume || workAllowed) edit.remove("resumeAfterRestore")
            edit.apply()
            if (resume && workAllowed) maybeRecover(context)
        }
        fun wakeOptions() {live?.channel?.invokeMethod("optionsChanged",null)}
        fun wakeWork(cid: String) { if (cid.matches(Regex("[a-f0-9]{64}"))) live?.channel?.invokeMethod("maintenance", cid) }
        fun snapshot(context: Context): Map<String, Any> {
            val p = prefs(context)
            return mapOf("enabled" to enabled(context), "autoReconnect" to autoReconnect(context), "autoReconnectReason" to p.getString("autoReconnectReason", "unknown").orEmpty(), "autoReconnectHistory" to p.getString("autoReconnectHistory", "[]").orEmpty(), "running" to (live != null),
                "connection" to (if (enabled(context) && live == null) "not_running" else p.getString("connection", "stopped").orEmpty()),
                "task" to p.getString("task", "idle").orEmpty())
        }
        fun start(context: Context) {
            check(!prefs(context).getBoolean("restoreInProgress", false)) { "snapshot_restore_in_progress" }
            prefs(context).edit().remove("resumeAfterRestore").putBoolean("enabled", true).putBoolean("blocked", false).apply()
            try {
                launchService(context)
            } catch (error: Throwable) {
                if (!autoReconnect(context)) prefs(context).edit().putBoolean("enabled", false).apply()
                throw error
            }
        }
        private fun launchService(context: Context) {
            val intent = Intent(context, QqPrivateService::class.java)
            if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(intent) else context.startService(intent)
        }
        fun stop(context: Context, preservePreference: Boolean = false, reason: String = "explicit_stop", done: () -> Unit) {
            live?.let { it.recoveryGeneration++ }
            // Internal restart cannot rewrite the user's durable preference.
            val restoring = reason == "snapshot_restore"
            if (restoring) live?.stoppingForRestore = true
            if (!preservePreference && !restoring) recordPreference(context, false,
                if (reason in setOf("explicit_stop", "snapshot_restore", "unbind")) reason else "explicit_stop")
            // The pending restart is local consent, never a field in imported archives.
            val p = prefs(context)
            val resume = autoReconnect(context) && !p.getBoolean("blocked", false)
            p.edit().apply {
                if (restoring) {
                    putBoolean("restoreInProgress", true)
                    putBoolean("resumeAfterRestore", resume)
                } else remove("resumeAfterRestore")
                putBoolean("enabled", false)
                putString("connection", "stopped")
            }.apply()
            val active = live
            var finished = false
            val finish = {
                if (!finished) {
                    finished = true
                    context.stopService(Intent(context, QqPrivateService::class.java))
                    done()
                }
            }
            if (active?.channel == null) { finish(); return }
            val watchdog = Handler(Looper.getMainLooper())
            watchdog.postDelayed({ finish() }, 2500)
            active.channel?.invokeMethod("shutdown", null, object : MethodChannel.Result {
                override fun success(result: Any?) { finish() }
                override fun error(code: String, message: String?, details: Any?) { finish() }
                override fun notImplemented() { finish() }
            })
        }
    }
}

class QqPrivateBridge(context: Context, engine: FlutterEngine) {
    init {
        val app = context.applicationContext
        val channel = MethodChannel(engine.dartExecutor.binaryMessenger, "ai_companion/qq_private_control")
        channel.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "renderSketch" -> QqSvgRenderer.reply(call.argument<String>("svg"),result)
                    "wakeOptions" -> { QqPrivateService.wakeOptions();result.success(null) }
                    "wakeWork" -> { QqPrivateService.wakeWork(call.argument<String>("cid").orEmpty()); result.success(null) }
                    "finishSnapshotRestore" -> {
                        QqPrivateService.finishRestore(app, call.argument<Boolean>("workAllowed") == true)
                        result.success(null)
                    }
                    "snapshot" -> result.success(QqPrivateService.snapshot(app))
                    "start" -> { QqPrivateService.start(app); result.success(null) }
                    "setAutoReconnect" -> {
                        val value = call.argument<Boolean>("enabled")
                        if (value == null) result.error("invalid_preference", "缺少连接偏好，原设置保持不变。", null)
                        else { QqPrivateService.setAutoReconnect(app, value); result.success(null) }
                    }
                    "stop" -> QqPrivateService.stop(app, preservePreference = call.argument<Boolean>("preservePreference") == true, reason = call.argument<String>("reason") ?: "explicit_stop") { result.success(null) }
                    else -> result.notImplemented()
                }
            } catch (_: Throwable) { result.error("qq_service_failed", "QQ 后台服务启动失败，请回到设置重试。", null) }
        }
        engine.addEngineLifecycleListener(object : FlutterEngine.EngineLifecycleListener {
            override fun onPreEngineRestart() {}
            override fun onEngineWillDestroy() { channel.setMethodCallHandler(null) }
        })
        QqPrivateService.maybeRecover(app)
    }
}

internal object QqRecoveryPolicy {
    fun retryDelay(failures: Int): Long = (15000L * (1L shl (failures - 1).coerceIn(0, 5))).coerceAtMost(300000L)
}
