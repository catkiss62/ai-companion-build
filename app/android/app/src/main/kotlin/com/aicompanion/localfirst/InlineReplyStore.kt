package com.aicompanion.localfirst

import android.content.Context
import android.os.Handler
import android.os.Looper
import java.util.concurrent.Executors

/**
 * The receiver, overlay and full app share one queue. Serialize reads and
 * commits on one worker so a stale service snapshot cannot erase a new reply.
 * Only a scoped row can change owner. A service intent is just a wake-up.
 */
internal class InlineReplyStore(context: Context) {
    private val prefs = context.getSharedPreferences("overlay_pending_submission_v1", Context.MODE_PRIVATE)
    private val key = "notification_replies"

    private fun read(skipped: () -> Unit = {}): List<PendingInlineReply> =
        PendingInlineReply.decode(prefs.getString(key, "[]"), skipped).distinctBy { it.replyId }

    private fun write(rows: List<PendingInlineReply>) {
        check(prefs.edit().putString(key, PendingInlineReply.encode(rows)).commit())
    }

    fun cleanLegacy(): Boolean {
        var skipped = false
        val valid = read { skipped = true }
        if (skipped) write(valid)
        return skipped
    }

    fun enqueue(item: PendingInlineReply) {
        val rows = read()
        check(rows.none { it.replyId == item.replyId })
        write(rows + item)
    }

    fun nextOverlay() = read().firstOrNull { it.route == PendingInlineReply.Route.OVERLAY }

    private fun canDrainOverlay() = OverlayBubbleService.running &&
        OverlayBubbleService.backgroundBrainReady && CompanionRuntimeState.isOverlayUserEnabled(app)

    fun needsMain(overlayReady: Boolean = canDrainOverlay()) =
        read().any { !overlayReady || it.route != PendingInlineReply.Route.OVERLAY }

    // A stopped or unready service cannot drain its queue. Commit the transfer *before*
    // returning any text to Flutter, even if the overlay starts again later.
    fun forMain(overlayReady: Boolean = canDrainOverlay()): List<Map<String, Any>> {
        val rows = read()
        val owned = if (overlayReady) rows.filter { it.route != PendingInlineReply.Route.OVERLAY }
        else rows.map {
            if (it.route == PendingInlineReply.Route.OVERLAY) it.copy(route = PendingInlineReply.Route.MAIN) else it
        }.also { if (it != rows) write(it) }
        return owned.map { it.arguments() + ("manual" to (it.route == PendingInlineReply.Route.MANUAL)) }
    }

    fun updateOverlay(item: PendingInlineReply, next: PendingInlineReply?) {
        val rows = read().toMutableList()
        val index = rows.indexOfFirst { it.replyId == item.replyId && it.target.scope == item.target.scope &&
            it.route == PendingInlineReply.Route.OVERLAY && it.attempts == item.attempts }
        if (index < 0) return // A later owner already handled this id.
        if (next == null) rows.removeAt(index) else rows[index] = next
        write(rows)
    }

    fun finishMain(id: String, scope: String, status: String, text: String?): Boolean {
        val rows = read().toMutableList()
        val index = rows.indexOfFirst { it.replyId == id && it.target.scope == scope &&
            it.route != PendingInlineReply.Route.OVERLAY }
        if (index < 0) return false
        val item = rows[index]
        when (status) {
            "accepted", "retired" -> rows.removeAt(index)
            "manual" -> rows[index] = item.copy(route = PendingInlineReply.Route.MANUAL,
                text = text?.trim()?.takeIf { it.isNotEmpty() } ?: item.text)
            else -> return false
        }
        write(rows)
        if (status == "accepted") runCatching { CompanionNotification.acknowledgeReply(app, item.target) }
        return true
    }

    private val app = context.applicationContext

    companion object {
        private val worker = Executors.newSingleThreadExecutor()
        private val main = Handler(Looper.getMainLooper())
        val listeners = mutableSetOf<() -> Unit>()
        fun changed() = listeners.toList().forEach { it() }

        fun <T> run(context: Context, operation: InlineReplyStore.() -> T, done: (Result<T>) -> Unit) {
            val app = context.applicationContext
            worker.execute {
                val result = runCatching { InlineReplyStore(app).operation() }
                main.post { done(result) }
            }
        }
    }
}
