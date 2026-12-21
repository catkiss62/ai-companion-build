package com.aicompanion.localfirst

import android.app.RemoteInput
import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.os.Looper
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowSettings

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

    @Test fun disabledOrRevokedOverlayUsesMainButTransientHidingKeepsRunningService() {
        val app = RuntimeEnvironment.getApplication()
        CompanionRuntimeState.setOverlayUserEnabled(app, false)
        ShadowSettings.setCanDrawOverlays(true)
        assertFalse(NotificationChatActivity.canOpenOverlay(app))
        assertFalse(CompanionReplyReceiver.canDeliverToOverlay(app, true))
        CompanionRuntimeState.setOverlayUserEnabled(app, true)
        assertTrue(NotificationChatActivity.canOpenOverlay(app))
        assertTrue(CompanionReplyReceiver.canDeliverToOverlay(app, false))
        ShadowSettings.setCanDrawOverlays(false)
        assertFalse(NotificationChatActivity.canOpenOverlay(app))
        assertFalse(CompanionReplyReceiver.canDeliverToOverlay(app, false))
        assertTrue(CompanionReplyReceiver.canDeliverToOverlay(app, true))
        val main = NotificationChatActivity.mainChatIntent(app)
        assertEquals(MainActivity::class.java.name, main.component?.className)
        assertTrue(main.getBooleanExtra(MainActivity.EXTRA_OPEN_CHAT, false))
        assertTrue(CompanionRuntimeState.isOverlayUserEnabled(app))
    }

    @Test fun fifthFailureSurvivesReopeningButDoesNotReenterTheAutomaticQueue() {
        val app = RuntimeEnvironment.getApplication()
        val store = InlineReplyStore(app)
        val original = PendingInlineReply(reply, text, target)
        store.enqueue(original)
        repeat(PendingInlineReply.MAX_ATTEMPTS) { index ->
            val active = requireNotNull(InlineReplyStore(app).nextOverlay())
            assertEquals(index, active.attempts)
            assertEquals(original.arguments(), active.arguments())
            store.updateOverlay(active, active.afterFailure())
        }
        val reopened = InlineReplyStore(app)
        assertNull(reopened.nextOverlay())
        assertTrue(reopened.needsMain())
        assertEquals(original.arguments() + ("manual" to true), reopened.forMain(true).single())
        assertFalse(reopened.finishMain(reply, changed, "accepted", null))
        assertTrue(reopened.finishMain(reply, scope, "manual", "编辑后的回复"))
        val edited = InlineReplyStore(app).forMain(false).single()
        assertEquals(reply, edited["replyId"])
        assertEquals("编辑后的回复", edited["text"])
        assertEquals(true, edited["manual"])
        assertNull(reopened.nextOverlay())
        assertTrue(reopened.finishMain(reply, scope, "accepted", null))
        assertFalse(reopened.finishMain(reply, scope, "accepted", null))
        assertFalse(InlineReplyStore(app).needsMain())
    }

    @Test fun stoppedServiceHandsOffOnceAndAStaleCallbackCannotRecreateTheRow() {
        val app = RuntimeEnvironment.getApplication()
        val store = InlineReplyStore(app)
        val active = PendingInlineReply(reply, text, target)
        store.enqueue(active)
        assertFalse(store.needsMain(true))
        assertTrue(store.needsMain(false))
        assertTrue(store.forMain(true).isEmpty())
        assertFalse(store.finishMain(reply, scope, "retired", null))
        assertEquals(active.arguments() + ("manual" to false), store.forMain(false).single())
        assertNull(InlineReplyStore(app).nextOverlay())
        store.updateOverlay(active, active.afterFailure())
        assertEquals(reply, store.forMain(true).single()["replyId"])
        assertTrue(store.finishMain(reply, scope, "retired", null))
        store.updateOverlay(active, active.afterFailure())
        assertTrue(store.forMain(false).isEmpty())
        assertNull(store.nextOverlay())
    }

    @Test fun completingOneReplyCannotEraseASecondDurableInputOrExposeItsTextToTheOverlay() {
        val app = RuntimeEnvironment.getApplication()
        val store = InlineReplyStore(app)
        val active = PendingInlineReply(reply, text, target)
        val later = active.copy(replyId = reply + "-new", text = "第二条", route = PendingInlineReply.Route.MAIN)
        store.enqueue(active)
        InlineReplyStore(app).enqueue(later)
        store.updateOverlay(active, null)
        assertNull(store.nextOverlay())
        assertEquals(later.arguments() + ("manual" to false), store.forMain(true).single())
        assertFalse(store.finishMain(later.replyId, scope, "unknown", null))
        assertTrue(store.finishMain(later.replyId, scope, "retired", null))
        assertTrue(store.forMain(false).isEmpty())
    }

    @Test fun disabledRemoteInputIsDurableBeforeHandoffAndCannotAcknowledgeANewerBanner() {
        val app = RuntimeEnvironment.getApplication()
        val diagnostic = app.getSharedPreferences("companion_notification_diagnostics", Context.MODE_PRIVATE)
        diagnostic.edit().putString("visible_reply_scope", scope).commit()
        CompanionRuntimeState.setOverlayUserEnabled(app, false)
        ShadowSettings.setCanDrawOverlays(true)
        val intent = target.inputIntent(app)
        val key = CompanionNotification.REMOTE_INPUT_REPLY
        RemoteInput.addResultsToIntent(arrayOf(RemoteInput.Builder(key).build()), intent,
            Bundle().apply { putCharSequence(key, text) })
        CompanionReplyReceiver().onReceive(app, intent)

        // Barrier on the same worker, without relying on a timer or a real service.
        val barrier = CountDownLatch(1)
        InlineReplyStore.run(app, { barrier.countDown() }) {}
        assertTrue(barrier.await(5, TimeUnit.SECONDS))
        shadowOf(Looper.getMainLooper()).idle()
        val store = InlineReplyStore(app)
        val entry = store.forMain(true).single()
        val id = entry["replyId"] as String
        assertTrue(id.startsWith(PendingInlineReply.ID_PREFIX))
        assertEquals(text, entry["text"])
        assertEquals(source, entry["sourceMessageId"])
        assertEquals(scope, entry["replyScope"])
        assertEquals(false, entry["manual"])
        assertNull(store.nextOverlay())
        assertFalse(CompanionRuntimeState.isOverlayUserEnabled(app))
        assertEquals(scope, diagnostic.getString("visible_reply_scope", null))
        diagnostic.edit().putString("visible_reply_scope", changed).commit()
        assertTrue(store.finishMain(id, scope, "accepted", null))
        assertEquals(changed, diagnostic.getString("visible_reply_scope", null))
    }

    @Test fun visibleReceiptSeparatesTheBannerFromANewerUnreadBadge() {
        val app = RuntimeEnvironment.getApplication()
        val notification = app.getSharedPreferences("companion_notification_diagnostics", Context.MODE_PRIVATE)
        val badge = app.getSharedPreferences(OverlayBubbleService.PREFS, Context.MODE_PRIVATE)
        notification.edit().putString("visible_message_id", "banner")
            .putString("visible_reply_scope", scope).commit()
        badge.edit().putString(OverlayBubbleService.KEY_UNREAD_OWNER, "newer")
            .putInt(OverlayBubbleService.KEY_UNREAD, 2).commit()
        assertFalse(CompanionNotification.acknowledgePresented(app, setOf("older"), changed))
        assertEquals(scope, notification.getString("visible_reply_scope", null))
        assertFalse(CompanionNotification.acknowledgePresented(app, setOf("banner"), scope))
        assertNull(notification.getString("visible_reply_scope", null))
        assertEquals(2, badge.getInt(OverlayBubbleService.KEY_UNREAD, 0))
        notification.edit().putString("visible_message_id", "later")
            .putString("visible_reply_scope", changed).commit()
        assertTrue(CompanionNotification.acknowledgePresented(app, setOf("newer"), scope))
        assertEquals(changed, notification.getString("visible_reply_scope", null))
    }

    @Test fun legacyUnreadWithoutOwnerRequiresTheOriginalReplyScope() {
        val app = RuntimeEnvironment.getApplication()
        val notification = app.getSharedPreferences("companion_notification_diagnostics", Context.MODE_PRIVATE)
        val badge = app.getSharedPreferences(OverlayBubbleService.PREFS, Context.MODE_PRIVATE)
        notification.edit().remove("visible_message_id").putString("visible_reply_scope", scope).commit()
        badge.edit().remove(OverlayBubbleService.KEY_UNREAD_OWNER)
            .putInt(OverlayBubbleService.KEY_UNREAD, 1).commit()
        assertFalse(CompanionNotification.acknowledgePresented(app, emptySet(), scope))
        assertFalse(CompanionNotification.acknowledgePresented(app, setOf("older"), changed))
        assertEquals(scope, notification.getString("visible_reply_scope", null))
        assertTrue(CompanionNotification.acknowledgePresented(app, setOf(source), scope))
        assertNull(notification.getString("visible_reply_scope", null))
    }
}
