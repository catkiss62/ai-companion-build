package com.aicompanion.localfirst

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.content.pm.PackageManager
import android.database.Cursor
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.IBinder
import android.os.Message
import android.os.Messenger
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread

/** Read-only chat queries and a separately permissioned autonomous day endpoint. */
internal class ValleyFishingChannel(private val app: Context, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "cn.littlewhale.companion/valley")
    private val main = Handler(Looper.getMainLooper())
    private val pending = mutableSetOf<ValleyPlayConnection>()
    private var reply: MethodChannel.Result? = null
    private var active: CancellationSignal? = null
    private val timeout = Runnable { abort("timeout") }

    init {
        channel.setMethodCallHandler { call, result ->
            val topic = call.arguments as? String
            val view = ValleyViewContract.endpoint(call.method, call.arguments)
            when {
                call.method == "releaseValleyPlay" && call.arguments == null ->
                    result.success(ValleyPlayConnection.release())
                call.method == "playValley" -> play(call.arguments, result)
                call.method in ValleyViewContract.methods && view == null ->
                    result.error("unsupported_version", null, null)
                view == null && call.method != "latestFishing" && call.method != "savedFacts" -> result.notImplemented()
                call.method == "latestFishing" && call.arguments != null ->
                    result.error("unsupported_version", null, null)
                call.method == "savedFacts" && !ValleyFishingContract.supports(topic) ->
                    result.error("unsupported_version", null, null)
                Build.VERSION.SDK_INT < 31 -> result.error("unsupported_android", null, null)
                active != null || !busy.compareAndSet(false, true) -> result.error("busy", null, null)
                else -> start(result, topic, view)
            }
        }
    }

    private fun play(arguments: Any?, result: MethodChannel.Result) {
        val request = ValleyPlayContract.command(arguments)
        if (request == null) {
            result.success(ValleyPlayContract.closed("unknown", "invalid"))
            return
        }
        if (Build.VERSION.SDK_INT < 31) {
            result.success(ValleyPlayContract.closed("disabled", "unsupported"))
            return
        }
        val connection = ValleyPlayConnection(app.applicationContext, request, result, ::verifyPlay) {
            pending.remove(it)
        }
        pending.add(connection)
        connection.connect()
    }

    @Suppress("DEPRECATION")
    private fun verifyPlay(): Pair<Int, Long> {
        val peer = verifyProvider()
        val service = app.packageManager.getServiceInfo(ValleyPlayContract.component(), 0)
        ValleyPlayContract.checkService(peer.first, service.applicationInfo?.uid, service.packageName,
            service.name, service.permission, service.exported, service.processName)
        if (app.checkSelfPermission(ValleyPlayContract.PERMISSION) != PackageManager.PERMISSION_GRANTED)
            throw ValleyReadFailure("permission_denied")
        return peer
    }

    private fun start(result: MethodChannel.Result, topic: String?, view: String?) {
        val signal = CancellationSignal()
        active = signal
        reply = result
        val deadline = SystemClock.elapsedRealtime() + TIMEOUT_MS
        main.postDelayed(timeout, TIMEOUT_MS)
        // A provider cold start or Binder call may outlive cancellation. Never queue another read behind it.
        thread(name = "valley-fishing-read", isDaemon = true) {
            var error: String? = null
            val data = try {
                read(signal, topic, view)
            } catch (failure: Exception) {
                error = when (failure) {
                    is PackageManager.NameNotFoundException -> "not_installed"
                    is SecurityException -> "permission_denied"
                    is ValleyReadFailure -> failure.code
                    // Old signed Valley releases only serve v1/latest.
                    is IllegalArgumentException -> "unsupported_version"
                    else -> "unavailable"
                }
                null
            } finally {
                busy.set(false)
            }
            main.post {
                if (active !== signal) return@post
                val finished = takeReply()
                when {
                    SystemClock.elapsedRealtime() >= deadline -> finished?.error("timeout", null, null)
                    data == null -> finished?.error(error ?: "unavailable", null, null)
                    else -> finished?.success(data)
                }
            }
        }
    }

    private fun takeReply(): MethodChannel.Result? {
        main.removeCallbacks(timeout)
        active = null
        return reply.also { reply = null }
    }

    private fun abort(code: String) {
        val signal = active ?: return
        takeReply()?.error(code, null, null)
        // CancellationSignal.cancel may call a remote transport synchronously.
        thread(name = "valley-fishing-cancel", isDaemon = true) {
            try {
                signal.cancel()
            } catch (_: RuntimeException) {
                // Already terminal. Neither a late result nor a dead provider can change the reply.
            }
        }
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        abort("unavailable")
        pending.toList().forEach { it.stop() }
    }

    private fun read(signal: CancellationSignal, topic: String?, view: String?): Map<String, Any?> {
        val peer = verifyProvider()
        signal.throwIfCanceled()
        fun query(endpoint: String): Cursor? {
            signal.throwIfCanceled()
            if (endpoint == "v1/latest" && peer != verifyProvider()) throw ValleyReadFailure("untrusted_provider")
            val uri = Uri.parse("content://${ValleyFishingContract.AUTHORITY}/$endpoint")
            return app.contentResolver.query(uri, null, null, null, null, signal)
        }
        // Unsupported visual grants never downgrade to a text or file read.
        val (withOrigin, opened) = if (view != null) false to query(view)
            else ValleyFishingContract.open(topic, ::query)
        val row = opened?.use { cursor ->
            if (!cursor.moveToFirst()) throw ValleyReadFailure("unsupported_version")
            fun field(index: Int): Any? =
                when (cursor.getType(index)) {
                    Cursor.FIELD_TYPE_NULL -> null
                    Cursor.FIELD_TYPE_INTEGER -> cursor.getLong(index)
                    Cursor.FIELD_TYPE_STRING -> cursor.getString(index)
                    Cursor.FIELD_TYPE_BLOB ->
                        if ((view?.startsWith("v4/view/") == true || view?.startsWith("v5/view/") == true) &&
                            cursor.getColumnName(index) == "png")
                            cursor.getBlob(index) else throw ValleyReadFailure("unsupported_version")
                    else -> throw ValleyReadFailure("unsupported_version")
                }
            if (view != null) ValleyViewContract.row(view, cursor.count, cursor.columnNames, ::field)
            else {
                val data = ValleyFishingContract.row(cursor.count, cursor.columnNames, topic, withOrigin, ::field)
                // Older peers keep the same v2 columns and omit these extras.
                if (data["topic"] == "results") {
                    val extras = cursor.extras
                    if (extras.containsKey("resultTimes")) ValleyFishingContract.withResultTimes(
                        data, extras.getLongArray("resultTimes")
                    ) else data
                } else data
            }
        } ?: throw ValleyReadFailure("unavailable")
        signal.throwIfCanceled()
        // Never use an answer across a package update or a change of authority owner.
        if (peer != verifyProvider()) throw ValleyReadFailure("untrusted_provider")
        return row
    }

    @Suppress("DEPRECATION")
    private fun verifyProvider(): Pair<Int, Long> {
        if (Build.VERSION.SDK_INT < 31) throw ValleyReadFailure("unsupported_android")
        val pm = app.packageManager
        val info = pm.getPackageInfo(ValleyFishingContract.PACKAGE, PackageManager.GET_SIGNING_CERTIFICATES)
        val signers = info.signingInfo?.apkContentsSigners
        val current = signers?.singleOrNull() ?: throw ValleyReadFailure("untrusted_provider")
        val digest = MessageDigest.getInstance("SHA-256").digest(current.toByteArray())
        val uid = info.applicationInfo?.uid ?: throw ValleyReadFailure("untrusted_provider")
        val provider = pm.resolveContentProvider(ValleyFishingContract.AUTHORITY, 0)
            ?: throw ValleyReadFailure("unsupported_version")
        ValleyFishingContract.checkPeer(
            digest, uid, provider.packageName, provider.applicationInfo?.uid,
            provider.authority, provider.readPermission, provider.exported, provider.grantUriPermissions,
        )
        if (app.checkSelfPermission(ValleyFishingContract.PERMISSION) != PackageManager.PERMISSION_GRANTED) {
            throw ValleyReadFailure("permission_denied")
        }
        return uid to info.lastUpdateTime
    }

    private companion object {
        const val TIMEOUT_MS = 2500L
        val busy = AtomicBoolean(false)
    }
}

internal class ValleyReadFailure(val code: String) : Exception()

/** Keep the bridge small. Dart additionally checks the binding, event fields and current chat session. */
internal object ValleyFishingContract {
    const val PACKAGE = "cn.littlewhale.valley.game"
    const val AUTHORITY = "$PACKAGE.fishing"
    const val PERMISSION = "$PACKAGE.permission.READ_FISHING"
    private const val CERT = "aebb5cb0b20c1c5dc54842b7f36bcc477331c35a33fff30f76dd10e385409764"
    private val signer = CERT.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
    private val strings = setOf(
        "status", "gameVersion", "saveId", "branch", "residentId", "revision", "outcome", "itemId", "itemName",
    )
    private val columns = strings + setOf(
        "version", "savedAt", "day", "time", "seq", "at", "landed", "sizeCm", "eventSavedAt",
    )
    private val originColumns = columns + setOf("origin", "occurredAt")
    private val origins = setOf("manual", "auto", "takeover")

    private val topics = setOf("schedule", "commitments", "chat", "diary", "results")
    private val factColumns = setOf(
        "version", "status", "gameVersion", "saveId", "branch", "residentId", "revision",
        "savedAt", "day", "time", "topic", "facts",
    )

    fun supports(topic: String?): Boolean = topic != null && topic in topics

    // Older signed providers reject an unknown fixed URI before reading.
    // Never downgrade after a denied, cancelled, empty or malformed read.
    fun <T> open(topic: String?, query: (String) -> T): Pair<Boolean, T> {
        if (topic != null) {
            if (!supports(topic)) throw ValleyReadFailure("unsupported_version")
            return false to query("v2/$topic")
        }
        return try {
            true to query("v3/latest")
        } catch (failure: IllegalArgumentException) {
            if (failure.message != "Fixed query only") throw failure
            false to query("v1/latest")
        }
    }

    fun trustedSigner(digest: ByteArray) = digest.contentEquals(signer)

    fun checkPeer(
        digest: ByteArray, uid: Int, owner: String?, providerUid: Int?, authority: String?,
        permission: String?, exported: Boolean, grants: Boolean,
    ) {
        if (!trustedSigner(digest) || owner != PACKAGE || providerUid != uid ||
            authority != AUTHORITY || permission != PERMISSION || !exported || grants
        ) throw ValleyReadFailure("untrusted_provider")
    }

    fun withResultTimes(data: Map<String, Any?>, times: LongArray?): Map<String, Any?> {
        val savedAt = data["savedAt"] as? Long ?: throw ValleyReadFailure("unsupported_version")
        if (data["topic"] != "results" || times == null || times.size > 5 ||
            times.any { it < 0L || it > savedAt } || (data["status"] == "empty") != times.isEmpty()
        ) throw ValleyReadFailure("unsupported_version")
        // Dart verifies the array length against decoded facts before use.
        return data + ("resultTimes" to times.toList())
    }

    fun row(
        count: Int, names: Array<out String>, topic: String? = null, withOrigin: Boolean = false,
        valueAt: (Int) -> Any?,
    ): Map<String, Any?> {
        fun reject(): Nothing = throw ValleyReadFailure("unsupported_version")
        if (topic != null && (withOrigin || !supports(topic))) reject()
        val expected = if (withOrigin) originColumns else if (topic == null) columns else factColumns
        if (count != 1 || names.size != expected.size || names.toSet() != expected) reject()
        val row = mutableMapOf<String, Any?>()
        for ((index, name) in names.withIndex()) {
            val value = valueAt(index)
            if (value != null) {
                if (name in strings || name == "origin" || name == "topic" || name == "facts") {
                    // Up to five 180-unit records, including JSON escapes. Dart validates entries.
                    val max = if (name == "facts") 5 * 180 * 6 + 16 else 128
                    if (value !is String || value.length > max || value.isBlank() ||
                        value.any { it.isISOControl() }
                    ) reject()
                } else if (value !is Long || value !in 0L..9007199254740991L) reject()
            }
            row[name] = value
        }
        val version = if (withOrigin) 3L else if (topic == null) 1L else 2L
        if (row["version"] != version) reject()
        when (row["status"]) {
            "disabled", "updating", "stale", "unsupported" ->
                if (row.any { (key, value) -> key != "version" && key != "status" && value != null }) reject()
            "empty", "ok" -> if (topic != null) {
                if (row["topic"] != topic || row.values.any { it == null }) reject()
                val json = row["facts"] as? String ?: reject()
                if (!json.startsWith("[") || !json.endsWith("]") ||
                    (row["status"] == "empty") != (json == "[]")
                ) reject()
            }
            else -> reject()
        }
        if (withOrigin) {
            // Expose the existing Dart snapshot and an optional atomic pair.
            val origin = row["origin"]
            val at = row["occurredAt"]
            if (origin == null && at == null) {
                row.remove("origin")
                row.remove("occurredAt")
            } else {
                val firstSave = row["eventSavedAt"] as? Long ?: reject()
                if (row["status"] != "ok" || origin !is String || origin !in origins ||
                    at !is Long || at !in 1L..firstSave
                ) reject()
            }
            row["version"] = 1L
        }
        return row
    }
}

/** Small typed protocol. Never forward a Dart map or a service Bundle verbatim. */
internal object ValleyPlayContract {
    const val PERMISSION = "cn.littlewhale.valley.game.permission.PLAY_DAY"
    const val SERVICE = "org.llmvalley.preview.PlayService"
    private val uuid = Regex("[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}")
    private val commands = setOf("action", "task", "sequence", "saveId", "branch", "residentId")
    private val phases = setOf("ready", "starting", "running", "paused", "completed", "failed", "disabled", "unknown")

    fun component() = ComponentName(ValleyFishingContract.PACKAGE, SERVICE)

    fun checkService(
        uid: Int, serviceUid: Int?, pkg: String?, name: String?, permission: String?,
        exported: Boolean, process: String?,
    ) {
        if (serviceUid != uid || pkg != ValleyFishingContract.PACKAGE || name != SERVICE ||
            !exported || permission != PERMISSION || process != pkg) throw ValleyReadFailure("untrusted_provider")
    }

    fun command(raw: Any?): Map<String, Any>? {
        if (raw !is Map<*, *> || raw.keys != commands) return null
        val action = raw["action"] as? String ?: return null
        val task = raw["task"] as? String ?: return null
        val id = raw["saveId"] as? String ?: return null
        val branch = raw["branch"] as? String ?: return null
        val resident = raw["residentId"] as? String ?: return null
        val sequence = raw["sequence"]
        if (sequence !is Long && sequence !is Int) return null
        val number = (sequence as Number).toLong()
        if (number !in 0L..9007199254740991L ||
            action !in setOf("status", "start", "pause") ||
            !(task.isEmpty() && action == "status" || uuid.matches(task)) ||
            !uuid.matches(id) || !uuid.matches(branch) ||
            resident.isBlank() || resident.length > 128 || resident.any { it.isISOControl() }) return null
        return mapOf("action" to action, "task" to task, "sequence" to number,
            "saveId" to id, "branch" to branch, "residentId" to resident)
    }

    fun closed(phase: String, reason: String) = mapOf<String, Any>(
        "version" to 1L, "enabled" to false, "phase" to phase, "task" to "",
        "sequence" to 0L, "reason" to reason, "blocked" to true,
    )

    fun response(raw: Map<String, Any?>, request: Map<String, Any>): Map<String, Any> {
        fun reject(): Nothing = throw ValleyReadFailure("invalid")
        fun number(key: String, minimum: Long = 0) =
            (raw[key] as? Long)?.takeIf { it in minimum..9007199254740991L } ?: reject()
        val phase = raw["phase"] as? String ?: reject()
        val reason = raw["reason"] as? String ?: reject()
        val task = raw["task"] as? String ?: reject()
        val sequence = number("sequence")
        val enabled = raw["enabled"] as? Boolean ?: reject()
        val blocked = raw["blocked"] as? Boolean ?: reject()
        if (raw["version"] != 1L || phase !in phases || !reason.matches(Regex("[a-zA-Z0-9_-]{0,64}"))) reject()
        if (!enabled) {
            if (phase !in setOf("unknown", "disabled") || !blocked || raw["accepted"] == true) reject()
            return closed(phase, reason)
        }
        if (phase == "disabled" || !(phase == "ready" && task.isEmpty() || uuid.matches(task))) reject()
        val accepted = raw["accepted"] == true
        if (accepted && (request["action"] != "start" || request["task"] != task ||
                request["sequence"] != sequence || phase != "starting")) reject()
        val date = raw["date"] as? String ?: reject()
        if (!date.matches(Regex("[0-9]{4}-[0-9]{2}-[0-9]{2}"))) reject()
        if (reason == "player_saved" &&
            (phase != "failed" || !blocked || raw["progress"] != true || number("minutes") == 0L)
        ) reject()
        return mapOf(
            "version" to 1L, "enabled" to true, "phase" to phase, "task" to task,
            "sequence" to sequence, "reason" to reason, "blocked" to blocked, "accepted" to accepted,
            "date" to date, "used" to number("used"), "limit" to number("limit", -1L),
            "progress" to (raw["progress"] as? Boolean ?: reject()), "day" to number("day"),
            "minutes" to number("minutes"), "calls" to number("calls"),
        )
    }
}

/** Keep just the application's binding while one accepted day is active.
 * A background Flutter engine may finish its work before the game settles.
 * Disconnection is terminal. No background activity or service launches, no retries. */
private class ValleyPlayConnection(
    private val app: Context,
    private val request: Map<String, Any>,
    private var result: MethodChannel.Result?,
    private var verify: (() -> Pair<Int, Long>)?,
    private var finished: ((ValleyPlayConnection) -> Unit)?,
) : ServiceConnection {
    companion object {
        // MethodChannel, binder callbacks and this registry are all on the
        // main looper. All Flutter engines in the app share a single set.
        private val starts = mutableSetOf<ValleyPlayConnection>()

        fun release(): Boolean {
            val active = starts.toList()
            for (client in active) client.stop()
            return active.isNotEmpty()
        }
    }

    private var remote: Messenger? = null
    private val timeout = Runnable { stop() }
    private val main = Handler(Looper.getMainLooper())
    private var bound = false
    private var sent = false
    private var peer: Pair<Int, Long>? = null
    private val deadline = SystemClock.elapsedRealtime() + 5000L
    private val inbox = Messenger(Handler(Looper.getMainLooper()) { message ->
        if (message.sendingUid != peer?.first) return@Handler true
        if (message.what == 3) {
            cancel()
        } else if (message.what == 2 && result != null) {
            try {
                val data = message.data
                @Suppress("DEPRECATION")
                val row = ValleyPlayContract.response(data.keySet().associateWith { data.get(it) }, request)
                authenticate { settle(row, row["accepted"] == true) }
            } catch (_: Exception) {
                cancel()
            }
        }
        true
    })

    private fun authenticate(success: () -> Unit) {
        val check = verify ?: return
        thread(name = "valley-play-auth", isDaemon = true) {
            var missing = false
            val checked = try {
                check()
            } catch (_: PackageManager.NameNotFoundException) {
                missing = true
                null
            } catch (_: Exception) {
                null
            }
            main.post {
                if (result != null) {
                    if (checked == null && missing && !sent) {
                        settle(ValleyPlayContract.closed("disabled", "unsupported"))
                    } else if (checked == null || (peer != null && peer != checked) ||
                        SystemClock.elapsedRealtime() >= deadline) {
                        cancel()
                    } else {
                        peer = checked
                        success()
                    }
                }
            }
        }
    }

    fun connect() {
        if (request["action"] == "start") starts.add(this)
        main.postDelayed(timeout, 5000L)
        authenticate {
            try {
                val intent = Intent().setComponent(ValleyPlayContract.component())
                bound = app.bindService(intent, this, Context.BIND_AUTO_CREATE)
                if (!bound) cancel()
            } catch (_: Exception) {
                cancel()
            }
        }
    }

    override fun onServiceConnected(name: ComponentName, service: IBinder) {
        if (!bound || sent || name != ValleyPlayContract.component()) {
            cancel()
            return
        }
        authenticate {
            try {
                val body = Bundle()
                for ((key, value) in request) {
                    if (value is Long) body.putLong(key, value) else body.putString(key, value as String)
                }
                body.putLong("deadline", deadline)
                val command = Message.obtain(null, 1)
                command.data = body
                command.replyTo = inbox
                sent = true
                remote = Messenger(service)
                remote!!.send(command)
            } catch (_: Exception) {
                cancel()
            }
        }
    }

    override fun onServiceDisconnected(name: ComponentName) = cancel()
    override fun onBindingDied(name: ComponentName) = cancel()
    override fun onNullBinding(name: ComponentName) = cancel()

    // Stop using the exact accepted task, even if the provider happens to
    // be updating a save. Disarm in-flight authentication as well.
    fun stop() {
        val target = remote
        if (target != null && request["action"] == "start") {
            try {
                val data = Bundle()
                for ((key, value) in request) {
                    if (value is Long) data.putLong(key, value) else data.putString(key, value as String)
                }
                data.putString("action", "pause")
                data.putLong("deadline", SystemClock.elapsedRealtime() + 5000L)
                val pause = Message.obtain(null, 1)
                pause.data = data
                pause.replyTo = inbox
                target.send(pause)
            } catch (_: Exception) {
                // Releasing the binding and remote binder death also cancel.
            }
        }
        cancel()
    }

    fun cancel() = settle(ValleyPlayContract.closed("unknown", "interrupted"))

    private fun settle(row: Map<String, Any>, hold: Boolean = false) {
        main.removeCallbacks(timeout)
        if (!hold) {
            starts.remove(this)
            remote = null
        }
        if (!hold && bound) {
            bound = false
            try { app.unbindService(this) } catch (_: IllegalArgumentException) {}
        }
        verify = null
        finished?.invoke(this)
        finished = null
        val callback = result
        result = null
        callback?.success(row)
    }
}
