package com.aicompanion.localfirst

import android.content.Context
import android.content.pm.PackageManager
import android.database.Cursor
import android.net.Uri
import android.os.Build
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread

/** Fixed read for foreground and background chat engines. No simulation, paths or credentials. */
internal class ValleyFishingChannel(private val app: Context, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "cn.littlewhale.companion/valley")
    private val main = Handler(Looper.getMainLooper())
    private var reply: MethodChannel.Result? = null
    private var active: CancellationSignal? = null
    private val timeout = Runnable { abort("timeout") }

    init {
        channel.setMethodCallHandler { call, result ->
            val topic = call.arguments as? String
            when {
                call.method != "latestFishing" && call.method != "savedFacts" -> result.notImplemented()
                call.method == "latestFishing" && call.arguments != null ->
                    result.error("unsupported_version", null, null)
                call.method == "savedFacts" && !ValleyFishingContract.supports(topic) ->
                    result.error("unsupported_version", null, null)
                Build.VERSION.SDK_INT < 31 -> result.error("unsupported_android", null, null)
                active != null || !busy.compareAndSet(false, true) -> result.error("busy", null, null)
                else -> start(result, topic)
            }
        }
    }

    private fun start(result: MethodChannel.Result, topic: String?) {
        val signal = CancellationSignal()
        active = signal
        reply = result
        val deadline = SystemClock.elapsedRealtime() + TIMEOUT_MS
        main.postDelayed(timeout, TIMEOUT_MS)
        // A provider cold start or Binder call may outlive cancellation. Never queue another read behind it.
        thread(name = "valley-fishing-read", isDaemon = true) {
            var error: String? = null
            val data = try {
                read(signal, topic)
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
    }

    private fun read(signal: CancellationSignal, topic: String?): Map<String, Any?> {
        val peer = verifyProvider()
        signal.throwIfCanceled()
        val endpoint = if (topic == null) "v1/latest" else "v2/$topic"
        val uri = Uri.parse("content://${ValleyFishingContract.AUTHORITY}/$endpoint")
        val row = app.contentResolver.query(uri, null, null, null, null, signal)?.use { cursor ->
            if (!cursor.moveToFirst()) throw ValleyReadFailure("unsupported_version")
            ValleyFishingContract.row(cursor.count, cursor.columnNames, topic) { index ->
                when (cursor.getType(index)) {
                    Cursor.FIELD_TYPE_NULL -> null
                    Cursor.FIELD_TYPE_INTEGER -> cursor.getLong(index)
                    Cursor.FIELD_TYPE_STRING -> cursor.getString(index)
                    else -> throw ValleyReadFailure("unsupported_version")
                }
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

    private val topics = setOf("schedule", "commitments", "chat", "diary", "results")
    private val factColumns = setOf(
        "version", "status", "gameVersion", "saveId", "branch", "residentId", "revision",
        "savedAt", "day", "time", "topic", "facts",
    )

    fun supports(topic: String?): Boolean = topic != null && topic in topics

    fun checkPeer(
        digest: ByteArray, uid: Int, owner: String?, providerUid: Int?, authority: String?,
        permission: String?, exported: Boolean, grants: Boolean,
    ) {
        if (!digest.contentEquals(signer) || owner != PACKAGE || providerUid != uid ||
            authority != AUTHORITY || permission != PERMISSION || !exported || grants
        ) throw ValleyReadFailure("untrusted_provider")
    }

    fun row(
        count: Int, names: Array<out String>, topic: String? = null, valueAt: (Int) -> Any?,
    ): Map<String, Any?> {
        fun reject(): Nothing = throw ValleyReadFailure("unsupported_version")
        if (topic != null && !supports(topic)) reject()
        val expected = if (topic == null) columns else factColumns
        if (count != 1 || names.size != expected.size || names.toSet() != expected) reject()
        val row = mutableMapOf<String, Any?>()
        for ((index, name) in names.withIndex()) {
            val value = valueAt(index)
            if (value != null) {
                if (name in strings || name == "topic" || name == "facts") {
                    // Up to five 180-unit records, including JSON escapes. Dart validates entries.
                    val max = if (name == "facts") 5 * 180 * 6 + 16 else 128
                    if (value !is String || value.length > max || value.isBlank() ||
                        value.any { it.isISOControl() }
                    ) reject()
                } else if (value !is Long || value !in 0L..9007199254740991L) reject()
            }
            row[name] = value
        }
        val version = if (topic == null) 1L else 2L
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
        return row
    }
}
