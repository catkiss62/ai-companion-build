package com.aicompanion.localfirst

import android.content.Intent
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [28])
class OverlayNotificationReplyTest {
    private val scope = "a".repeat(64)
    private val changed = "b".repeat(64)
    private val source = "same-message-id"
    private val reply = "notification-reply:fixture"
    private val text = "隔离测试输入"
    private val target = requireNotNull(NotificationReplyTarget.from(source, scope))

    @Test fun anOpenRemoteInputCannotBeRetargetedByARepostedMessage() {
        val app = RuntimeEnvironment.getApplication()
        val other = requireNotNull(NotificationReplyTarget.from(source, changed))
        val first = CompanionNotification.replyPendingIntent(app, target)
        val second = CompanionNotification.replyPendingIntent(app, other)
        assertNotEquals(first, second)
        val oldIntent = target.inputIntent(app)
        assertFalse(oldIntent.filterEquals(other.inputIntent(app)))
        assertEquals(scope, NotificationReplyTarget.fromInput(oldIntent)?.scope)
        oldIntent.putExtra(NotificationReplyTarget.EXTRA_SCOPE, changed)
        assertNull(NotificationReplyTarget.fromInput(oldIntent))
    }

    @Test fun serviceAndQueuePreserveOriginalIdSourceScopeAndRetryCount() {
        val app = RuntimeEnvironment.getApplication()
        val received = requireNotNull(NotificationReplyTarget.fromInput(target.inputIntent(app)))
        val service = received.serviceIntent(app, reply, text)
        val item = requireNotNull(PendingInlineReply.fromService(service))
        val expected = mapOf("text" to text, "replyId" to reply, "sourceMessageId" to source, "replyScope" to scope)
        for (attempt in 0 until PendingInlineReply.MAX_ATTEMPTS) {
            val encoded = PendingInlineReply.encode(listOf(item.copy(attempts = attempt)))
            val restored = PendingInlineReply.decode(encoded) { fail("valid pending reply was retired") }.single()
            assertEquals(expected, restored.arguments())
            assertEquals(attempt, restored.attempts)
        }
        service.removeExtra(NotificationReplyTarget.EXTRA_SCOPE)
        assertNull(PendingInlineReply.fromService(service))
    }

    @Test fun staleOrIncompleteEntriesCannotBeRebasedOnTheCurrentChat() {
        val app = RuntimeEnvironment.getApplication()
        val old = Intent(app, CompanionReplyReceiver::class.java)
            .putExtra(CompanionNotification.EXTRA_MESSAGE_ID, source)
        assertNull(NotificationReplyTarget.fromInput(old))
        assertNull(NotificationReplyTarget.from("", scope))
        assertNull(NotificationReplyTarget.from(source, "not-a-scope"))
        val valid = PendingInlineReply.encode(listOf(PendingInlineReply(reply, text, target)))
        val queue = JSONArray(valid)
        queue.put(JSONObject().put("id", "notification-reply:legacy").put("source", source)
            .put("text", "old private draft").put("attempts", 0))
        queue.put(JSONObject(queue.getJSONObject(0).toString()).put("attempts", PendingInlineReply.MAX_ATTEMPTS))
        queue.put("malformed")
        var warned = false
        val eligible = PendingInlineReply.decode(queue.toString()) { warned = true }
        assertTrue(warned)
        assertEquals(reply, eligible.single().replyId)
        assertFalse(PendingInlineReply.encode(eligible).contains("old private draft"))
    }

    @Test fun permanentRejectionStopsRetriesAndBusyResponsesRemainRetryable() {
        assertEquals(PendingInlineReply.Delivery.RETRY, PendingInlineReply.delivery(mapOf("accepted" to false)))
        assertEquals(PendingInlineReply.Delivery.RETRY, PendingInlineReply.delivery(null))
        assertEquals(PendingInlineReply.Delivery.RETIRED, PendingInlineReply.delivery(
            mapOf("retired" to true, "accepted" to false)))
        assertEquals(PendingInlineReply.Delivery.ACCEPTED, PendingInlineReply.delivery(
            mapOf("accepted" to true, "duplicate" to true)))
    }
}
