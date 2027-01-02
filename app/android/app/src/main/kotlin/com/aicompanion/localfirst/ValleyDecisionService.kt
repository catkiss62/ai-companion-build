package com.aicompanion.localfirst

import android.app.Service
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.Message
import android.os.Messenger
import android.os.SharedMemory
import android.os.SystemClock
import android.system.OsConstants
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.security.MessageDigest
import java.util.UUID

/** One owner on the main looper. Attaching an engine is not a readiness signal. */
internal class ValleyDecisionChannel(
    private val app: Context,
    messenger: BinaryMessenger,
    private val foreground: Boolean,
) {
    val channel = MethodChannel(messenger, "ai_companion/valley_decision")
    val role = if (foreground) "foreground" else "background"
    private var ready = false
    private var available = false
    private var disposed = false

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "ready" -> {
                    ready = !disposed && Build.VERSION.SDK_INT >= 31
                    publish()
                    result.success(ready)
                }
                "current" -> result.success(
                    service?.current(this, call.arguments as? String) == true,
                )
                "stage" -> {
                    service?.stage(this, call.arguments)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    fun available(value: Boolean) {
        available = value
        publish()
    }

    fun dispose() {
        disposed = true
        publish()
        channel.setMethodCallHandler(null)
    }

    private fun publish() {
        val active = !disposed && ready && available
        val previous = if (foreground) ui else brain
        if (foreground) {
            if (active) ui = this else if (ui === this) ui = null
        } else {
            if (active) brain = this else if (brain === this) brain = null
        }
        if (previous !== (if (foreground) ui else brain)) {
            service?.endpointsChanged(role, active, disposed)
        }
        val next = ownerFor(null)
        // The local app alone may create this passive binder. No Flutter engine,
        // chat activity, overlay, background wake or game is started by a bind.
        if (next != null && !held) {
            held = runCatching {
                app.bindService(Intent(app, ValleyDecisionService::class.java), holder, Context.BIND_AUTO_CREATE)
            }.getOrDefault(false)
        } else if (next == null && held) {
            held = false
            runCatching { app.unbindService(holder) }
        }
    }

    companion object {
        private var ui: ValleyDecisionChannel? = null
        private var brain: ValleyDecisionChannel? = null
        fun ownerFor(session: ValleyDecisionChannel?): ValleyDecisionChannel? =
            ValleyDecisionPolicy.select(session, brain, ui)
        var service: ValleyDecisionService? = null
        private var held = false
        private val holder = object : ServiceConnection {
            override fun onServiceConnected(name: ComponentName, service: IBinder) = Unit
            override fun onServiceDisconnected(name: ComponentName) = Unit
        }
    }
}

private const val PERMISSION = "com.aicompanion.localfirst.permission.VALLEY_DECIDE"

// Shared only by the two reverse IPC entry points. This checks app identity,
// never a gameplay grant, an active session or permission to call a model.
@Suppress("DEPRECATION")
internal fun Context.trustedValleyCaller(uid: Int): Boolean {
    val pkg = ValleyFishingContract.PACKAGE
    if (uid < 0 || Build.VERSION.SDK_INT < 31 ||
        checkPermission(PERMISSION, -1, uid) != PackageManager.PERMISSION_GRANTED ||
        packageManager.getPackagesForUid(uid)?.singleOrNull() != pkg) return false
    val info = packageManager.getPackageInfo(pkg, PackageManager.GET_SIGNING_CERTIFICATES)
    if (info.applicationInfo?.uid != uid || info.sharedUserId != null) return false
    val signer = info.signingInfo?.apkContentsSigners?.singleOrNull() ?: return false
    return ValleyFishingContract.trustedSigner(
        MessageDigest.getInstance("SHA-256").digest(signer.toByteArray()),
    )
}

/** Reverse, asynchronous local IPC. Binder carries metadata and read-only
 * anonymous shared-memory handles, never the model credentials or a file path. */
class ValleyDecisionService : Service() {
    private val handler = Handler(Looper.getMainLooper())
    private val inbox = Messenger(Handler(Looper.getMainLooper()) { msg ->
        runCatching { receive(msg) }.onFailure { disconnect("ipc_error") }
        true
    })
    private var peer: Peer? = null
    private var request: Request? = null
    private class Request(val id: String, val expires: Long, val deadline: Long, val taskFp: String?) {
        val requestFp = DiagnosticRedaction.fingerprint(id)
    }

    private inner class Peer(
        val endpoint: ValleyDecisionChannel,
        val callback: Messenger,
        val uid: Int,
        val epoch: String,
        val leaseMs: Long,
        var pulse: Long,
    ) : IBinder.DeathRecipient {
        val epochFp = DiagnosticRedaction.fingerprint(epoch)
        val seen = mutableSetOf<String>()
        override fun binderDied() {
            handler.post { if (peer === this) disconnect("binder_died") }
        }
    }

    override fun onCreate() {
        super.onCreate()
        ValleyDecisionChannel.service = this
    }

    override fun onBind(intent: Intent): IBinder? =
        if (Build.VERSION.SDK_INT >= 31) inbox.binder else null

    override fun onUnbind(intent: Intent): Boolean {
        disconnect("service_unbound")
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        disconnect("service_destroyed")
        if (ValleyDecisionChannel.service === this) ValleyDecisionChannel.service = null
        super.onDestroy()
    }

    private fun lossReason(p: Peer): String? = when {
        peer !== p -> "session_changed"
        ValleyDecisionChannel.ownerFor(p.endpoint) !== p.endpoint -> "owner_lost"
        !p.callback.binder.isBinderAlive -> "binder_died"
        !ValleyDecisionPolicy.live(p.pulse, SystemClock.elapsedRealtime(), p.leaseMs) -> "watchdog_timeout"
        else -> null
    }

    internal fun endpointsChanged(role: String, active: Boolean, disposed: Boolean) {
        val p = peer ?: return
        val next = ValleyDecisionChannel.ownerFor(p.endpoint)
        val cause = when {
            next === p.endpoint -> "retained"
            disposed -> "owner_disposed"
            active -> "owner_replaced"
            else -> "owner_unavailable"
        }
        trace(p, "owner", cause, nextOwner = next?.role ?: "none", changedEndpoint = role)
        // A replacement must handshake afresh. It can never inherit a request.
        if (next !== p.endpoint) disconnect(cause)
    }

    internal fun stage(endpoint: ValleyDecisionChannel, args: Any?) {
        val p = peer ?: return
        val r = request ?: return
        val code = ValleyDecisionPolicy.stage(p.endpoint, endpoint, r.id, args) ?: return
        trace(p, "dart", code, r)
    }

    private fun trace(
        p: Peer, phase: String, code: String, r: Request? = request,
        nextOwner: String? = null, changedEndpoint: String? = null,
    ) {
        // Snapshot only redacted primitives on the main looper. A full queue can
        // drop diagnostics, but must never delay a heartbeat or hold the engine.
        runCatching {
            val app = applicationContext
            val now = SystemClock.elapsedRealtime()
            val wall = System.currentTimeMillis()
            val fields = mapOf(
                "owner" to p.endpoint.role, "nextOwner" to nextOwner,
                "changedEndpoint" to changedEndpoint,
                "epochFp" to p.epochFp, "requestFp" to r?.requestFp, "taskFp" to r?.taskFp,
                "observedAtMs" to wall, "leaseMs" to p.leaseMs,
                "pulseAgeMs" to (now - p.pulse).coerceAtLeast(0L),
                "remainingMs" to r?.let { minOf(it.deadline - now, it.expires - wall).coerceAtLeast(0L) },
            )
            RuntimeDiagnosticStore.recordValleyAsync(app, phase, code, fields)
        }
    }

    internal fun current(endpoint: ValleyDecisionChannel, id: String?): Boolean {
        val p = peer ?: return false
        val r = request ?: return false
        return p.endpoint === endpoint && r.id == id && lossReason(p) == null &&
            System.currentTimeMillis() < r.expires && SystemClock.elapsedRealtime() < r.deadline
    }

    private fun cancel(cause: String) {
        val p = peer ?: return
        val r = request ?: return
        request = null
        trace(p, "cancel", cause, r)
        // Invalidate first. The normal stage channel must reject any further
        // events for this request, so take the receipt on this call only.
        runCatching {
            p.endpoint.channel.invokeMethod("cancel", r.id, object : MethodChannel.Result {
                override fun success(result: Any?) {
                    trace(p, "cancel_receipt", ValleyDecisionPolicy.cancelReceipt(result), r)
                }
                override fun error(code: String, message: String?, details: Any?) = notImplemented()
                override fun notImplemented() {
                    trace(p, "cancel_receipt", "cancel_delivery_failed", r)
                }
            })
        }.onFailure { trace(p, "cancel_receipt", "cancel_delivery_failed", r) }
    }

    private fun disconnect(cause: String) {
        val p = peer ?: return
        trace(p, "disconnect", cause)
        cancel(cause)
        peer = null
        handler.removeCallbacks(watchdog)
        runCatching { p.callback.binder.unlinkToDeath(p, 0) }
        runCatching { send(p, OFFLINE) }
    }

    private val watchdog = object : Runnable {
        override fun run() {
            val p = peer ?: return
            lossReason(p)?.let { return disconnect(it) }
            if (request != null && !current(p.endpoint, request?.id)) cancel("request_deadline")
            handler.postDelayed(this, 500)
        }
    }

    @Suppress("DEPRECATION")
    private fun receive(msg: Message) {
        if (msg.arg1 != VERSION || ValleyDecisionChannel.service !== this) return
        val callback = msg.replyTo ?: return
        val uid = msg.sendingUid
        if (uid < 0) return
        if (!runCatching { trustedValleyCaller(uid) }.getOrDefault(false)) {
            val p = peer
            if (p != null && uid == p.uid && callback == p.callback) disconnect("auth_lost")
            return
        }
        val data = msg.data
        val payload = data.getParcelable<SharedMemory>("body")
        try {
            val epoch = data.getString("epoch") ?: return
            val stamp = data.getLong("stamp", -1)
            val now = SystemClock.elapsedRealtime()
            if (msg.what == HELLO) {
                val owner = ValleyDecisionChannel.ownerFor(null) ?: return
                val lease = ValleyDecisionPolicy.lease(data.getLong("leaseMs", 0L))
                if (peer != null || !ValleyDecisionPolicy.live(stamp, now, ValleyDecisionPolicy.handshake(lease)) ||
                    UUID.fromString(epoch).toString() != epoch) return
                val p = Peer(owner, callback, uid, epoch, lease, stamp)
                peer = p
                callback.binder.linkToDeath(p, 0)
                trace(p, "connected", "hello")
                watchdog.run()
            }
            val p = peer ?: return
            if (p.uid != uid || p.epoch != epoch || callback != p.callback) return
            // Check the old lease before accepting a pulse. A late message
            // must never revive an expired session or move its clock backward.
            lossReason(p)?.let { return disconnect(it) }
            if (!ValleyDecisionPolicy.live(stamp, now, p.leaseMs)) return
            when (msg.what) {
                HELLO, PULSE -> {
                    if (!ValleyDecisionPolicy.acceptsPulse(p.pulse, stamp, now, p.leaseMs)) return
                    if (now - p.pulse >= 4_000L) trace(p, "heartbeat", "delayed")
                    p.pulse = stamp
                    send(p, READY)
                }
                DECIDE -> {
                    val id = data.getString("id") ?: return disconnect("invalid_request")
                    val expires = data.getLong("expiresAt", -1)
                    val ttl = expires - System.currentTimeMillis()
                    if (request != null || payload == null || payload.size !in 1..MAX_REQUEST ||
                        ttl !in 1L..120000L || UUID.fromString(id).toString() != id || !p.seen.add(id)
                    ) return disconnect("invalid_request")
                    val taskFp = ValleyDecisionPolicy.field("taskFp", data.getString("taskFp")) as? String
                    val buffer = payload.mapReadOnly()
                    val bytes = try {
                        ByteArray(buffer.remaining()).also { buffer.get(it) }
                    } finally {
                        SharedMemory.unmap(buffer)
                    }
                    val r = Request(id, expires, now + ttl, taskFp)
                    request = r
                    if (!current(p.endpoint, id)) return disconnect(lossReason(p) ?: "request_deadline")
                    trace(p, "dispatch", "decide", r)
                    p.endpoint.channel.invokeMethod("decide", bytes.toString(Charsets.UTF_8),
                        object : MethodChannel.Result {
                            override fun success(result: Any?) {
                                if (request !== r || peer !== p) return trace(p, "reply", "late_callback", r)
                                if (!current(p.endpoint, id)) return disconnect(lossReason(p) ?: "request_deadline")
                                if (!runCatching { trustedValleyCaller(p.uid) }.getOrDefault(false)) return disconnect("auth_lost")
                                runCatching {
                                    val body = (result as String).toByteArray(Charsets.UTF_8)
                                    require(body.size in 1..MAX_REPLY)
                                    if (!current(p.endpoint, id)) return disconnect(lossReason(p) ?: "request_deadline")
                                    send(p, REPLY, id, body)
                                    request = null
                                    trace(p, "reply", "sent", r)
                                }.onFailure { disconnect("reply_failed") }
                            }
                            override fun error(code: String, message: String?, details: Any?) = failed()
                            override fun notImplemented() = failed()
                            private fun failed() {
                                if (request === r && peer === p) disconnect("callback_failed")
                                else trace(p, "reply", "late_error", r)
                            }
                        })
                }
                CANCEL -> if (data.getString("id") == request?.id) cancel("peer_cancel")
                CLOSE -> disconnect("peer_close")
            }
        } finally {
            payload?.close()
        }
    }

    private fun send(p: Peer, what: Int, id: String? = null, body: ByteArray? = null) {
        val msg = Message.obtain(null, what)
        msg.arg1 = VERSION
        val data = Bundle()
        data.putString("epoch", p.epoch)
        // Both processes must age the lease from the original pulse, not
        // from a possibly delayed acknowledgement delivered back to the game.
        data.putLong("stamp", if (what == READY) p.pulse else SystemClock.elapsedRealtime())
        if (what == READY) data.putLong("leaseMs", p.leaseMs)
        data.putString("id", id)
        msg.data = data
        if (body == null) return p.callback.send(msg)
        SharedMemory.create("decision-reply", body.size).use { memory ->
            val buffer = memory.mapReadWrite()
            try { buffer.put(body) } finally { SharedMemory.unmap(buffer) }
            check(memory.setProtect(OsConstants.PROT_READ))
            data.putParcelable("body", memory)
            p.callback.send(msg)
        }
    }

    private companion object {
        const val VERSION = 1
        const val HELLO = 1
        const val PULSE = 2
        const val DECIDE = 3
        const val CANCEL = 4
        const val CLOSE = 5
        const val READY = 6
        const val REPLY = 7
        const val OFFLINE = 8
        const val MAX_REQUEST = 512 * 1024
        const val MAX_REPLY = 96 * 1024
    }
}
