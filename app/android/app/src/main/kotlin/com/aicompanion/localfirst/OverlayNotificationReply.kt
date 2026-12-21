package com.aicompanion.localfirst

import android.content.Context
import android.content.Intent
import org.json.JSONArray
import org.json.JSONObject

/**
 * The database mints the scope for this exact source message at notification
 * time. Never look up a fresh scope for a retry: a restored DB can contain
 * the same message and still belong to a different restore epoch.
 */
internal class NotificationReplyTarget private constructor(
    val messageId: String,
    val scope: String,
) {
    // Intent extras aren't part of PendingIntent identity. Reusing an action
    // with FLAG_UPDATE_CURRENT could rebind an old open keyboard to a new DB.
    private val action get() = "com.aicompanion.localfirst.INLINE_REPLY.$scope"

    fun inputIntent(context: Context): Intent =
        Intent(context, CompanionReplyReceiver::class.java)
            .setAction(action)
            .putExtra(CompanionNotification.EXTRA_MESSAGE_ID, messageId)
            .putExtra(EXTRA_SCOPE, scope)

    fun serviceIntent(context: Context, replyId: String, text: String): Intent =
        Intent(context, OverlayBubbleService::class.java)
            .setAction(OverlayBubbleService.ACTION_NOTIFICATION_REPLY)
            .putExtra(OverlayBubbleService.EXTRA_REPLY_TEXT, text)
            .putExtra(OverlayBubbleService.EXTRA_REPLY_ID, replyId)
            .putExtra(OverlayBubbleService.EXTRA_REPLY_TO_MESSAGE_ID, messageId)
            .putExtra(EXTRA_SCOPE, scope)
            .putExtra("reason", "notification_inline_reply")

    companion object {
        const val EXTRA_SCOPE = "companion_reply_scope"
        private val digest = Regex("[a-f0-9]{64}")

        fun from(messageId: String?, scope: String?): NotificationReplyTarget? {
            if (messageId.isNullOrBlank() || scope == null || !digest.matches(scope)) return null
            return NotificationReplyTarget(messageId, scope)
        }

        fun fromInput(intent: Intent): NotificationReplyTarget? = from(
            intent.getStringExtra(CompanionNotification.EXTRA_MESSAGE_ID),
            intent.getStringExtra(EXTRA_SCOPE),
        )?.takeIf { it.action == intent.action }
    }
}

internal data class PendingInlineReply(
    val replyId: String,
    val text: String,
    val target: NotificationReplyTarget,
    val attempts: Int = 0,
    val route: Route = Route.OVERLAY,
) {
    enum class Route { OVERLAY, MAIN, MANUAL }
    enum class Delivery { ACCEPTED, RETIRED, RETRY }

    fun afterFailure(): PendingInlineReply =
        if (attempts + 1 >= MAX_ATTEMPTS) copy(route = Route.MANUAL)
        else copy(attempts = attempts + 1)

    fun arguments(): Map<String, String> = mapOf(
        "text" to text,
        "replyId" to replyId,
        "sourceMessageId" to target.messageId,
        "replyScope" to target.scope,
    )

    companion object {
        const val ID_PREFIX = "notification-reply:"
        const val MAX_ATTEMPTS = 5

        fun delivery(result: Any?): Delivery {
            val response = result as? Map<*, *>
            return when {
                response?.get("retired") == true -> Delivery.RETIRED
                response?.get("accepted") == true -> Delivery.ACCEPTED
                else -> Delivery.RETRY
            }
        }

        private fun create(id: String?, text: String?, source: String?, scope: String?, attempts: Int,
                           route: Route = Route.OVERLAY): PendingInlineReply? {
            val target = NotificationReplyTarget.from(source, scope) ?: return null
            if (id.isNullOrBlank() || !id.startsWith(ID_PREFIX) || text.isNullOrBlank() ||
                attempts !in 0 until MAX_ATTEMPTS) return null
            return PendingInlineReply(id, text, target, attempts, route)
        }

        fun fromService(intent: Intent): PendingInlineReply? = create(
            intent.getStringExtra(OverlayBubbleService.EXTRA_REPLY_ID),
            intent.getStringExtra(OverlayBubbleService.EXTRA_REPLY_TEXT)?.trim(),
            intent.getStringExtra(OverlayBubbleService.EXTRA_REPLY_TO_MESSAGE_ID),
            intent.getStringExtra(NotificationReplyTarget.EXTRA_SCOPE),
            0,
        )

        fun encode(items: List<PendingInlineReply>): String {
            val rows = JSONArray()
            for (item in items) rows.put(JSONObject()
                .put("id", item.replyId).put("text", item.text)
                .put("source", item.target.messageId).put("scope", item.target.scope)
                .put("attempts", item.attempts).put("route", item.route.name))
            return rows.toString()
        }

        // One unscoped legacy entry must not suppress unrelated, valid replies.
        fun decode(raw: String?, onSkipped: () -> Unit): List<PendingInlineReply> {
            if (raw.isNullOrBlank()) return emptyList()
            val rows = runCatching { JSONArray(raw) }.getOrNull()
            if (rows == null) {
                onSkipped()
                return emptyList()
            }
            val results = mutableListOf<PendingInlineReply>()
            for (i in 0 until rows.length()) {
                val row = rows.optJSONObject(i) ?: continue
                val item = create(
                    row.opt("id") as? String, row.opt("text") as? String,
                    row.opt("source") as? String, row.opt("scope") as? String,
                    row.optInt("attempts", -1),
                    when (row.optString("route", "OVERLAY")) {
                        "OVERLAY" -> Route.OVERLAY // Includes scoped replies saved before routing.
                        "MAIN" -> Route.MAIN
                        "MANUAL" -> Route.MANUAL
                        else -> continue
                    },
                ) ?: continue
                results.add(item)
            }
            if (results.size < rows.length()) onSkipped()
            return results
        }
    }
}
