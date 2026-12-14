package com.aicompanion.localfirst

import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import java.util.concurrent.Executor

/**
 * Only observe the chat window's UI thread. No process-wide handler, View,
 * Service, notification id, editor contents, exception message or file name.
 * A fatal error still goes to the original Android error handler exactly once.
 */
internal class OverlayChatDiagnostics private constructor(
    private val app: Context,
    private val thread: Thread,
    private val previous: Thread.UncaughtExceptionHandler,
    private val entry: String,
) : Thread.UncaughtExceptionHandler {
    private val opened = SystemClock.elapsedRealtime()
    private var inputAt: Long? = null
    private var stoppedAt: Long? = null
    private var phase = "open"
    private var state = "reading"

    fun stage(name: String, input: Boolean) {
        if (stoppedAt != null) return
        phase = name
        state = if (input) "input" else "reading"
        if (input && inputAt == null) inputAt = SystemClock.elapsedRealtime()
        if (!input) inputAt = null
    }

    fun stopping(reason: String, typing: Boolean, writer: Executor) {
        stoppedAt = SystemClock.elapsedRealtime()
        state = if (typing) "stopped_input" else "stopped_reading"
        if (typing) {
            val code = when (reason) {
                "service_destroyed", "user_disabled", "overlay_permission_lost",
                "start_command_precondition_failed" -> reason
                else -> "other_stop"
            }
            val snapshot = contextFields()
            runCatching {
                writer.execute {
                    RuntimeDiagnosticStore.record(app, category = "overlay", phase = "stopping_in_input",
                        code = code, metadata = snapshot)
                }
            }
        }
        // Android can deliver a service-related exception after onDestroy.
        // Use a separate handler as the Service cancels its own callbacks.
        Handler(Looper.getMainLooper()).postDelayed({ detach() }, GRACE_MS)
    }

    fun detach() {
        if (thread.uncaughtExceptionHandler === this) thread.uncaughtExceptionHandler = previous
    }

    private fun contextFields(): Map<String, Any> {
        val now = SystemClock.elapsedRealtime()
        return mapOf(
            "operation" to entry, "state" to state, "stage" to phase, "sdk" to Build.VERSION.SDK_INT,
            "windowAgeMs" to (now - opened), "inputAgeMs" to (inputAt?.let { now - it } ?: -1L),
            "afterStopMs" to (stoppedAt?.let { now - it } ?: -1L),
        )
    }

    override fun uncaughtException(t: Thread, error: Throwable) {
        try {
            runCatching {
                if (t !== thread || (stoppedAt?.let { SystemClock.elapsedRealtime() - it > GRACE_MS } == true)) {
                    return@runCatching
                }
                var root = error
                repeat(5) { root = root.cause ?: root }
                val stack = root.stackTrace.take(48)
                val appFrame = stack.firstOrNull { it.className.startsWith(APP) }
                val top = stack.mapNotNull(::frame).take(4).joinToString(" ")
                RuntimeDiagnosticStore.record(app, category = "overlay", phase = "ui_uncaught",
                    severity = "error", code = error.javaClass.name.substringAfterLast('.'),
                    detail = top, durable = true,
                    metadata = contextFields() + mapOf(
                        "failureType" to root.javaClass.name.substringAfterLast('.'),
                        "failureTarget" to (appFrame?.let(::frame) ?: "none"),
                        "stackFp" to DiagnosticRedaction.fingerprint(top),
                    ))
            }
        } finally {
            previous.uncaughtException(t, error)
        }
    }

    companion object {
        private const val GRACE_MS = 15_000L
        private const val APP = "com.aicompanion.localfirst."
        private fun frame(row: StackTraceElement): String? {
            val owner = row.className
            if (!owner.startsWith(APP) && !owner.startsWith("android.") &&
                !owner.startsWith("java.") && !owner.startsWith("io.flutter.") &&
                !owner.startsWith("androidx.") && !owner.startsWith("com.android.")) return null
            val symbol = owner.substringAfterLast('.').substringBefore('/') + "." + row.methodName
            return DiagnosticRedaction.safeToken(symbol, 68) + ":" + row.lineNumber
        }

        fun install(context: Context, reason: String, thread: Thread = Thread.currentThread()): OverlayChatDiagnostics? {
            val entry = when {
                reason.startsWith("message_notification:") -> "message_notification"
                reason == "foreground_notification" -> "foreground_notification"
                reason == "pet_double_tap_menu" -> "pet"
                reason == "bubble_tap" || reason == "bubble_double_tap_menu" -> "bubble"
                reason == "unlock_pending" || reason == "detached_recovery" -> reason
                else -> "other"
            }
            return runCatching {
                val prior = thread.uncaughtExceptionHandler ?: return null
                // A replacement service may open during the previous grace period.
                val original = (prior as? OverlayChatDiagnostics)?.previous ?: prior
                OverlayChatDiagnostics(context.applicationContext, thread, original, entry).also {
                    thread.uncaughtExceptionHandler = it
                }
            }.getOrNull()
        }
    }
}
