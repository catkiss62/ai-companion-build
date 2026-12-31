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
        if (foreground) {
            if (active) ui = this else if (ui === this) ui = null
        } else {
            if (active) brain = this else if (brain === this) brain = null
        }
        val next = ui ?: brain
        if (next !== owner) {
            service?.disconnect()
            owner = next
        }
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
        var owner: ValleyDecisionChannel? = null
            private set
        var service: ValleyDecisionService? = null
        private var held = false
        private val holder = object : ServiceConnection {
            override fun onServiceConnected(name: ComponentName, service: IBinder) = Unit
            override fun onServiceDisconnected(name: ComponentName) = Unit
        }
    }
}

/** Reverse, asynchronous local IPC. Binder carries metadata and read-only
 * anonymous shared-memory handles, never the model credentials or a file path. */
class ValleyDecisionService : Service() {
    private val handler = Handler(Looper.getMainLooper())
    private val inbox = Messenger(Handler(Looper.getMainLooper()) { msg ->
        runCatching { receive(msg) }.onFailure { disconnect() }
        true
    })
    private var peer: Peer? = null
    private var request: Request? = null
    private class Request(val id: String, val expires: Long, val deadline: Long)

    private inner class Peer(
        val endpoint: ValleyDecisionChannel,
        val callback: Messenger,
        val uid: Int,
        val epoch: String,
    ) : IBinder.DeathRecipient {
        var pulse = SystemClock.elapsedRealtime()
        val seen = mutableSetOf<String>()
        override fun binderDied() {
            handler.post { if (peer === this) disconnect() }
        }
    }

    override fun onCreate() {
        super.onCreate()
        ValleyDecisionChannel.service = this
    }

    override fun onBind(intent: Intent): IBinder? =
        if (Build.VERSION.SDK_INT >= 31) inbox.binder else null

    override fun onDestroy() {
        disconnect()
        if (ValleyDecisionChannel.service === this) ValleyDecisionChannel.service = null
        super.onDestroy()
    }

    @Suppress("DEPRECATION")
    private fun trusted(uid: Int): Boolean {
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

    private fun alive(p: Peer): Boolean =
        peer === p && p.endpoint === ValleyDecisionChannel.owner && p.callback.binder.isBinderAlive &&
            SystemClock.elapsedRealtime() - p.pulse in 0L until LEASE

    internal fun current(endpoint: ValleyDecisionChannel, id: String?): Boolean {
        val p = peer ?: return false
        val r = request ?: return false
        return p.endpoint === endpoint && r.id == id && alive(p) &&
            System.currentTimeMillis() < r.expires && SystemClock.elapsedRealtime() < r.deadline
    }

    private fun cancel() {
        val r = request ?: return
        request = null
        runCatching { peer?.endpoint?.channel?.invokeMethod("cancel", r.id) }
    }

    internal fun disconnect() {
        val p = peer ?: return
        cancel()
        peer = null
        handler.removeCallbacks(watchdog)
        runCatching { p.callback.binder.unlinkToDeath(p, 0) }
        runCatching { send(p, OFFLINE) }
    }

    private val watchdog = object : Runnable {
        override fun run() {
            val p = peer ?: return
            if (!alive(p)) return disconnect()
            if (request != null && !current(p.endpoint, request?.id)) cancel()
            handler.postDelayed(this, 500)
        }
    }

    @Suppress("DEPRECATION")
    private fun receive(msg: Message) {
        if (msg.arg1 != VERSION || ValleyDecisionChannel.service !== this) return
        val callback = msg.replyTo ?: return
        val uid = msg.sendingUid
        if (uid < 0 || !runCatching { trusted(uid) }.getOrDefault(false)) return
        val data = msg.data
        val payload = data.getParcelable<SharedMemory>("body")
        try {
            val epoch = data.getString("epoch") ?: return
            val stamp = data.getLong("stamp", -1)
            if (SystemClock.elapsedRealtime() - stamp !in 0L until LEASE) return
            if (msg.what == HELLO) {
                val owner = ValleyDecisionChannel.owner ?: return
                if (peer != null || UUID.fromString(epoch).toString() != epoch) return
                val p = Peer(owner, callback, uid, epoch)
                peer = p
                callback.binder.linkToDeath(p, 0)
                watchdog.run()
            }
            val p = peer ?: return
            if (p.uid != uid || p.epoch != epoch || callback != p.callback) return
            if (!alive(p)) return disconnect()
            when (msg.what) {
                HELLO, PULSE -> {
                    p.pulse = stamp
                    send(p, READY)
                }
                DECIDE -> {
                    val id = data.getString("id") ?: return disconnect()
                    val expires = data.getLong("expiresAt", -1)
                    val ttl = expires - System.currentTimeMillis()
                    if (request != null || payload == null || payload.size !in 1..MAX_REQUEST ||
                        ttl !in 1L..120000L || UUID.fromString(id).toString() != id || !p.seen.add(id)
                    ) return disconnect()
                    val buffer = payload.mapReadOnly()
                    val bytes = try {
                        ByteArray(buffer.remaining()).also { buffer.get(it) }
                    } finally {
                        SharedMemory.unmap(buffer)
                    }
                    val r = Request(id, expires, SystemClock.elapsedRealtime() + ttl)
                    request = r
                    if (!current(p.endpoint, id)) return disconnect()
                    p.endpoint.channel.invokeMethod("decide", bytes.toString(Charsets.UTF_8),
                        object : MethodChannel.Result {
                            override fun success(result: Any?) {
                                if (request !== r || peer !== p || !current(p.endpoint, id)) return
                                request = null
                                runCatching {
                                    check(trusted(p.uid))
                                    val body = (result as String).toByteArray(Charsets.UTF_8)
                                    require(body.size in 1..MAX_REPLY)
                                    send(p, REPLY, id, body)
                                }.onFailure { disconnect() }
                            }
                            override fun error(code: String, message: String?, details: Any?) = failed()
                            override fun notImplemented() = failed()
                            private fun failed() {
                                if (request === r && peer === p) disconnect()
                            }
                        })
                }
                CANCEL -> if (data.getString("id") == request?.id) cancel()
                CLOSE -> disconnect()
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
        data.putLong("stamp", SystemClock.elapsedRealtime())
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
        const val PERMISSION = "com.aicompanion.localfirst.permission.VALLEY_DECIDE"
        const val VERSION = 1
        const val HELLO = 1
        const val PULSE = 2
        const val DECIDE = 3
        const val CANCEL = 4
        const val CLOSE = 5
        const val READY = 6
        const val REPLY = 7
        const val OFFLINE = 8
        const val LEASE = 4000L
        const val MAX_REQUEST = 512 * 1024
        const val MAX_REPLY = 96 * 1024
    }
}
