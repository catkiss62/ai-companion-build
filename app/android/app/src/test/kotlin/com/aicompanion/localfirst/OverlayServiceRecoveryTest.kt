package com.aicompanion.localfirst

import android.app.Activity
import android.os.Looper
import android.os.Handler
import android.widget.FrameLayout
import android.widget.ListView
import android.widget.Button
import android.view.WindowManager
import java.lang.reflect.Proxy
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.nio.ByteBuffer
import java.time.Duration
import java.util.concurrent.ExecutorService
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.LooperMode

/** Real Service handlers and Android main-loop timers, with only Dart transport
 * withheld. No Flutter engine, LLM, overlay permission or cosmetic renderer. */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [28])
@LooperMode(LooperMode.Mode.PAUSED)
class OverlayServiceRecoveryTest {
    @Test fun slowMediaWaitAndRecoveryDoNotImplyReadinessOrDestroyAnActiveWriter() {
        val timer = shadowOf(Looper.getMainLooper())
        val events = mutableListOf<Pair<String, Boolean>>()
        val startup = OverlayStartupWatchdog(Handler(Looper.getMainLooper())) { phase, held ->
            events.add(phase to held)
        }
        assertTrue(startup.advance("waiting_media"))
        timer.idleFor(Duration.ofSeconds(29))
        assertFalse(startup.ready())
        assertTrue(startup.advance("recovering"))
        timer.idleFor(Duration.ofSeconds(80))
        assertTrue(events.isEmpty())
        assertFalse(startup.advance("recovering"))
        assertFalse(startup.advance("waiting_media"))
        timer.idleFor(Duration.ofSeconds(41))
        assertEquals(listOf("recovering" to true), events)
        assertTrue(startup.advance("services"))
        assertTrue(startup.ready())
        assertFalse(startup.advance("waiting_media"))
        timer.idleFor(Duration.ofMinutes(4))
        assertEquals(1, events.size)
    }

    @Test fun missingHandshakeAndFailedRecoveryAllowBoundedRestartButSlowLockDoesNot() {
        val timer = shadowOf(Looper.getMainLooper())
        val events = mutableListOf<Pair<String, Boolean>>()
        fun launch() = OverlayStartupWatchdog(Handler(Looper.getMainLooper())) { stage, held ->
            events.add(stage to held)
        }
        launch()
        timer.idleFor(Duration.ofSeconds(13))
        assertEquals(listOf("launch" to false), events)
        val waiting = launch()
        assertTrue(waiting.advance("waiting_media"))
        timer.idleFor(Duration.ofSeconds(46))
        assertEquals("waiting_media" to true, events.last())
        assertTrue(waiting.advance("recovery_failed"))
        timer.idleFor(Duration.ofSeconds(1))
        assertEquals("recovery_failed" to false, events.last())
        val stalled = launch()
        assertTrue(stalled.advance("waiting_media"))
        assertTrue(stalled.advance("recovering"))
        assertTrue(stalled.advance("services"))
        timer.idleFor(Duration.ofSeconds(46))
        assertEquals("services" to false, events.last())
        assertEquals(4, events.size)
    }

    private class Channel(var throwOnInvoke: Boolean = false) : MethodChannel(object : BinaryMessenger {
        override fun send(channel: String, message: ByteBuffer?) {}
        override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) {}
        override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {}
    }, "fixture") {
        val calls = mutableListOf<Pair<String, MethodChannel.Result>>()
        override fun invokeMethod(method: String, arguments: Any?, callback: MethodChannel.Result?) {
            if (throwOnInvoke) throw IllegalStateException("private transport detail")
            if (callback != null) calls.add(method to callback)
        }
    }
    private fun field(name: String) = OverlayBubbleService::class.java.getDeclaredField(name).apply { isAccessible = true }
    private fun set(service: OverlayBubbleService, name: String, value: Any?) = field(name).set(service, value)
    private fun get(service: OverlayBubbleService, name: String): Any? = field(name).get(service)
    private fun invoke(service: OverlayBubbleService, name: String, vararg args: Any?) =
        OverlayBubbleService::class.java.declaredMethods.single { it.name == name }.apply { isAccessible = true }.invoke(service, *args)
    private fun cleanup(service: OverlayBubbleService) {
        (get(service, "lifetime") as OverlayWindowSession).destroy()
        (get(service, "thumbnailExecutor") as ExecutorService).shutdownNow()
        (get(service, "submissionIo") as ExecutorService).shutdownNow()
        (get(service, "submissionLogExecutor") as ExecutorService).shutdownNow()
        shadowOf(Looper.getMainLooper()).idle()
    }
    private fun service(channel: Channel): OverlayBubbleService {
        // Overlay permission is deliberately unavailable: onCreate attaches the
        // context and returns before starting a foreground engine/window.
        val service = Robolectric.buildService(OverlayBubbleService::class.java).create().get()
        set(service, "backgroundCommands", channel)
        set(service, "backgroundBrainReady", true)
        set(service, "chatExpanded", true)
        set(service, "chatSending", true)
        return service
    }
    @Test fun windowRegisteredBeforeFirstTraversalStillHasToBeRemoved() {
        val service = service(Channel())
        try {
            val parent = FrameLayout(service)
            val pending = FrameLayout(service)
            parent.addView(pending)
            assertFalse(pending.isAttachedToWindow)
            var removed = 0
            val manager = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(WindowManager::class.java)) { _, method, args ->
                if (method.name == "removeViewImmediate" && args?.firstOrNull() === pending) {
                    removed++
                    parent.removeView(pending)
                }
                null
            }
            set(service, "windowManager", manager)
            set(service, "chatRoot", pending)
            assertEquals(true, invoke(service, "removeChatWindow"))
            assertEquals(1, removed)
            assertNull(pending.parent)
            assertNull(get(service, "chatRoot"))
        } finally { cleanup(service) }
    }

    @Test fun lostWakeReplyRetriesFreshAndOldSuccessCannotAcknowledgeTheNewRequest() {
        val channel = Channel(); val service = service(channel)
        try {
            set(service, "pendingBrainWakeReason", "test_wake")
            invoke(service, "signalBackgroundBrainWake")
            val old = channel.calls.single().second
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(6_600))
            assertEquals(2, channel.calls.size)
            old.success(mapOf("ok" to true))
            assertEquals("test_wake", get(service, "pendingBrainWakeReason"))
            assertEquals(true, get(service, "brainWakeInFlight"))
            channel.calls.last().second.success(mapOf("ok" to true))
            assertNull(get(service, "pendingBrainWakeReason"))
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(20))
            assertEquals(2, channel.calls.size)
        } finally { cleanup(service) }
    }
    @Test fun rapidWakeSignalsCoalesceAndTheLatestReasonStillGetsDelivered() {
        val channel = Channel(); val service = service(channel)
        try {
            set(service, "pendingBrainWakeReason", "first"); invoke(service, "signalBackgroundBrainWake")
            repeat(100) { set(service, "pendingBrainWakeReason", "latest"); invoke(service, "signalBackgroundBrainWake") }
            assertEquals(1, channel.calls.size)
            channel.calls.first().second.success(mapOf("ok" to true))
            shadowOf(Looper.getMainLooper()).idle()
            assertEquals(2, channel.calls.size)
            assertEquals("latest", get(service, "pendingBrainWakeReason"))
            channel.calls.last().second.success(mapOf("ok" to true))
            assertNull(get(service, "pendingBrainWakeReason"))
        } finally { cleanup(service) }
    }
    @Test fun aSilentChannelHasAFiniteRetryBudgetAndKeepsTheWakeForRecovery() {
        val channel = Channel(); val service = service(channel)
        try {
            set(service, "pendingBrainWakeReason", "silent"); invoke(service, "signalBackgroundBrainWake")
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(80))
            assertEquals(5, channel.calls.size)
            assertEquals("silent", get(service, "pendingBrainWakeReason"))
            assertEquals(false, get(service, "brainWakeInFlight"))
            assertEquals(false, get(service, "brainWakeRetryScheduled"))
        } finally { cleanup(service) }
    }
    @Test fun anOldEngineCallbackCannotClearTheNewEnginesPendingWake() {
        val old = Channel(); val fresh = Channel(); val service = service(old)
        try {
            set(service, "pendingBrainWakeReason", "old"); invoke(service, "signalBackgroundBrainWake")
            invoke(service, "invalidateBrainWakeRequest"); set(service, "backgroundCommands", fresh)
            set(service, "pendingBrainWakeReason", "new"); invoke(service, "signalBackgroundBrainWake")
            old.calls.single().second.success(mapOf("ok" to true))
            assertEquals("new", get(service, "pendingBrainWakeReason"))
            fresh.calls.single().second.success(mapOf("ok" to true))
            assertNull(get(service, "pendingBrainWakeReason"))
        } finally { cleanup(service) }
    }
    @Test fun openingWithoutALocalSendDiscoversAndTracksTheForegroundJob() {
        val channel = Channel(); val service = service(channel)
        val timer = shadowOf(Looper.getMainLooper())
        try {
            set(service, "chatSending", false)
            set(service, "chatExpanded", false)
            set(service, "appGenerationActive", true)
            invoke(service, "beginGenerationPolling")
            assertTrue(channel.calls.isEmpty())
            set(service, "chatExpanded", true)
            invoke(service, "beginGenerationPolling")
            assertEquals("generationSnapshot", channel.calls.single().first)
            channel.calls.single().second.success(mapOf(
                "sending" to true, "generation_job_id" to "foreground",
                "assistant_message_id" to "answer", "phase" to "thinking",
            ))
            timer.idle()
            assertEquals("foreground", get(service, "streamingGenerationJobId"))
            assertEquals(true, get(service, "chatSending"))
            set(service, "appGenerationActive", false)
            timer.idleFor(Duration.ofMillis(200))
            assertEquals(2, channel.calls.size)
            channel.calls.last().second.success(mapOf("sending" to false))
            timer.idleFor(Duration.ofSeconds(1))
            assertEquals(2, channel.calls.size)
            assertEquals(false, get(service, "chatSending"))
            assertEquals("", get(service, "streamingGenerationJobId"))
        } finally { cleanup(service) }
    }

    @Test fun uncertainSubmissionOrReconnectProbesOnceWithoutResending() {
        val channel = Channel(); val service = service(channel)
        try {
            val state = get(service, "submissions") as OverlaySubmissionState
            val request = state.begin("unconfirmed")
            state.finish(request, false)
            set(service, "chatSending", false)
            invoke(service, "beginGenerationPolling")
            assertEquals("generationSnapshot", channel.calls.single().first)
            val replacement = Channel()
            set(service, "backgroundCommands", replacement)
            channel.calls.single().second.success(mapOf("sending" to true, "generation_job_id" to "obsolete"))
            shadowOf(Looper.getMainLooper()).idle()
            assertEquals(false, get(service, "chatSending"))
            invoke(service, "beginGenerationPolling")
            replacement.calls.single().second.success(mapOf("sending" to false,
                "generation_job_id" to "confirm", "phase" to "awaiting_confirmation"))
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(1))
            assertEquals("generationSnapshot", replacement.calls.single().first)
            assertEquals("confirm", get(service, "streamingGenerationJobId"))
            assertEquals("unconfirmed", state.retryText)
            assertEquals(request.requestId, state.begin("unconfirmed").requestId)
        } finally { cleanup(service) }
    }

    @Test fun readyChannelWithoutSnapshotReplyReleasesUnknownUiAndIgnoresLateReply() {
        val channel = Channel(); val service = service(channel)
        try {
            invoke(service, "beginGenerationPolling")
            assertEquals("generationSnapshot", channel.calls.single().first)
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(7))
            assertEquals(false, get(service, "chatSending"))
            channel.calls.single().second.success(mapOf("sending" to true, "content" to "late"))
            shadowOf(Looper.getMainLooper()).idle()
            assertEquals(false, get(service, "chatSending"))
        } finally { cleanup(service) }
    }
    @Test fun pendingAcceptanceKeepsPollingAfterALostSnapshotInsteadOfStoppingTheChain() {
        val channel = Channel(); val service = service(channel)
        try {
            set(service, "overlaySubmitCommandPending", true)
            invoke(service, "beginGenerationPolling")
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(6300))
            assertTrue(channel.calls.count { it.first == "generationSnapshot" } >= 2)
            assertEquals(true, get(service, "chatSending"))
        } finally { cleanup(service) }
    }
    @Test fun actualHistoryHandlerCannotReplaceNewOptimisticInputWithAnOlderList() {
        val channel = Channel(); val service = service(channel)
        val activity = Robolectric.buildActivity(Activity::class.java).setup()
        try {
            val root = FrameLayout(activity.get()); activity.get().setContentView(root)
            set(service, "chatRoot", root)
            val oldRows = listOf(mapOf("id" to "old", "role" to "assistant", "content" to "old body"))
            val freshRows = oldRows + mapOf("id" to "new", "role" to "user", "content" to "new input")
            set(service, "loadedMessages", (invoke(service, "parseMessageList", oldRows) as List<*>).toMutableList())
            invoke(service, "refreshOverlayMessages", false, 0)
            assertEquals(1, channel.calls.size)
            val history = get(service, "historyRefresh") as OverlayHistoryRefreshState
            history.messagesChanged()
            set(service, "loadedMessages", (invoke(service, "parseMessageList", freshRows) as List<*>).toMutableList())
            channel.calls.first().second.success(oldRows)
            shadowOf(Looper.getMainLooper()).idle()
            assertEquals(2, (get(service, "loadedMessages") as List<*>).size)
            assertEquals(2, channel.calls.size)
        } finally { cleanup(service); activity.pause().stop().destroy() }
    }
    private fun withHistory(block: (OverlayBubbleService, Channel, Button) -> Unit) {
        val channel = Channel(); val service = service(channel)
        val activity = Robolectric.buildActivity(Activity::class.java).setup()
        try {
            val root = FrameLayout(activity.get()); activity.get().setContentView(root)
            set(service, "chatRoot", root)
            val button = Button(activity.get()); set(service, "chatLoadOlder", button)
            val rows = listOf(mapOf("id" to "current", "role" to "user", "content" to "body"))
            set(service, "loadedMessages", (invoke(service, "parseMessageList", rows) as List<*>).toMutableList())
            block(service, channel, button)
        } finally { cleanup(service); activity.pause().stop().destroy() }
    }
    private fun rows(range: IntRange): List<Map<String, Any>> = range.map { n ->
        val attachments: List<Map<String, String>> = if (n == 2) {
            listOf(mapOf("id" to "image", "kind" to "image", "thumbnail_path" to "photo.png"))
        } else emptyList()
        mapOf<String, Any>(
            "id" to "m$n", "role" to "assistant", "content" to "text $n",
            "created_at" to n + 100L, "attachments" to attachments,
        )
    }

    @Test fun olderPageSurvivesStreamingAndCompletionUntilExplicitFollow() = withHistory { service, channel, _ ->
        val root = get(service, "chatRoot") as FrameLayout
        val timer = shadowOf(Looper.getMainLooper())
        val forcedRows = mutableListOf<Int>()
        val anchors = mutableListOf<Pair<Int, Int>>()
        val list = object : ListView(root.context) {
            override fun setSelection(position: Int) { forcedRows.add(position) }
            override fun setSelectionFromTop(position: Int, y: Int) { anchors.add(position to y) }
        }
        root.addView(list)
        set(service, "chatList", list)
        fun messages() = get(service, "loadedMessages") as List<*>
        set(service, "loadedMessages", (invoke(service, "parseMessageList", rows(24..31)) as List<*>).toMutableList())
        invoke(service, "scrollChatToBottom") // pending post must defer to a subsequent user gesture
        invoke(service, "loadOlderMessages")
        channel.calls.single().second.success(rows(0..23))
        timer.idle()
        assertEquals(32, messages().size)
        assertEquals(false, get(service, "followChatTail"))
        repeat(10) { i ->
            val snapshot = mapOf("sending" to true, "generation_job_id" to "job", "reasoning" to "step $i")
            invoke(service, "applyGenerationSnapshot", snapshot)
            invoke(service, "applyGenerationSnapshot", snapshot)
            timer.idle()
            assertEquals(33, messages().size)
        }
        invoke(service, "applyGenerationSnapshot", mapOf("sending" to false))
        assertEquals("loadRecentMessages", channel.calls.last().first)
        channel.calls.last().second.success(rows(25..32))
        timer.idle()
        assertEquals(33, messages().size)
        assertTrue(messages()[2].toString().contains("photo.png"))
        assertTrue(messages().last().toString().contains("text 32"))
        assertTrue(forcedRows.isEmpty())
        invoke(service, "presentMessages", "m2" to -11)
        assertEquals(2 to -11, anchors.last())
        invoke(service, "followLatestMessages")
        timer.idle()
        assertEquals(32, forcedRows.last())
        assertEquals(true, get(service, "followChatTail"))
    }

    @Test fun aSlowOpeningPageCannotEraseTheConfirmationSnapshot() = withHistory { service, channel, _ ->
        val label = android.widget.TextView(service)
        set(service, "chatStatus", label)
        set(service, "chatSending", false)
        invoke(service, "refreshOverlayMessages", true, 0)
        invoke(service, "beginGenerationPolling")
        channel.calls.single { it.first == "generationSnapshot" }.second.success(mapOf(
            "sending" to false, "generation_job_id" to "unresolved",
            "phase" to "awaiting_confirmation", "status_text" to "等待确认",
        ))
        shadowOf(Looper.getMainLooper()).idle()
        channel.calls.single { it.first == "overlayOpened" }.second.success(rows(24..31))
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals("等待确认", label.text.toString())
        assertEquals("unresolved", get(service, "streamingGenerationJobId"))
        assertEquals(2, channel.calls.size)
    }

    @Test fun shortOrDisjointTailMustNotInheritPriorConversation() = withHistory { service, _, _ ->
        for (fresh in listOf(rows(29..31), rows(50..57))) {
            val old = (invoke(service, "parseMessageList", rows(0..31)) as List<*>).toMutableList()
            set(service, "loadedMessages", old)
            set(service, "historyExtended", true)
            val replacement = invoke(service, "parseMessageList", fresh)
            invoke(service, "applyRecentPage", replacement)
            assertEquals(replacement, get(service, "loadedMessages"))
        }
    }

    private fun seedUnread(service: OverlayBubbleService, bannerId: String, badgeId: String = bannerId) {
        service.getSharedPreferences(OverlayBubbleService.PREFS, android.content.Context.MODE_PRIVATE).edit()
            .putInt(OverlayBubbleService.KEY_UNREAD, 1)
            .putString(OverlayBubbleService.KEY_UNREAD_OWNER, badgeId).commit()
        service.getSharedPreferences("companion_notification_diagnostics", android.content.Context.MODE_PRIVATE).edit()
            .putString("visible_message_id", bannerId)
            .putString("visible_reply_scope", "a".repeat(64)).commit()
    }

    private fun banner(service: OverlayBubbleService) =
        service.getSharedPreferences("companion_notification_diagnostics", android.content.Context.MODE_PRIVATE)
            .getString("visible_message_id", null)

    @Test fun openingOrFailedHistoryCannotConsumeAnUnreadMessage() = withHistory { service, channel, _ ->
        seedUnread(service, "m7")
        invoke(service, "setUnread", 1)
        assertEquals(1, invoke(service, "readUnread"))
        invoke(service, "refreshOverlayMessages", true, 8)
        channel.calls.single().second.error("error", "offline", null)
        shadowOf(Looper.getMainLooper()).idle()
        invoke(service, "acknowledgeOverlayTail")
        assertEquals(1, invoke(service, "readUnread"))
        assertEquals("m7", banner(service))
        assertEquals(false, get(service, "pendingReadReceipt"))
    }

    @Test fun returningToTheVisibleTailAcknowledgesOnlyItsMessage() = withHistory { service, _, _ ->
        val root = get(service, "chatRoot") as FrameLayout
        // This activity is a host, not a system overlay. Drive the window's
        // visibility explicitly and lay out a non-empty bound row without
        // depending on Robolectric's text metrics or a frame callback.
        val list = object : ListView(root.context) {
            var windowShown = true
            override fun getWindowVisibility(): Int =
                if (windowShown) android.view.View.VISIBLE else android.view.View.INVISIBLE
        }
        root.addView(list, FrameLayout.LayoutParams(300, 200))
        set(service, "chatList", list)
        val page = invoke(service, "parseMessageList", rows(7..7)) as List<*>
        val item = requireNotNull(page.single())
        list.adapter = object : android.widget.BaseAdapter() {
            override fun getCount() = 1
            override fun getItem(position: Int): Any = item
            override fun getItemId(position: Int) = position.toLong()
            override fun getView(position: Int, recycled: android.view.View?, parent: android.view.ViewGroup?) =
                android.view.View(root.context).apply {
                    layoutParams = android.widget.AbsListView.LayoutParams(300, 64)
                    tag = listOf(item)
                }
        }
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(50))
        fun exact(size: Int) = android.view.View.MeasureSpec.makeMeasureSpec(size, android.view.View.MeasureSpec.EXACTLY)
        list.measure(exact(300), exact(200))
        list.layout(0, 0, 300, 200)
        assertTrue(root.isAttachedToWindow)
        assertTrue(list.isShown)
        assertEquals(1, list.childCount)
        assertEquals(0, list.lastVisiblePosition)
        val row = list.getChildAt(0)
        assertTrue(row.bottom > list.paddingTop && row.top < list.height - list.paddingBottom)
        assertEquals(item, (row.tag as List<*>).first())
        seedUnread(service, "m7")
        set(service, "loadedMessages", page.toMutableList())
        invoke(service, "acknowledgeOverlayTail") // stale cache before first successful read
        assertEquals(1, invoke(service, "readUnread"))
        invoke(service, "setTailFollowing", false)
        invoke(service, "applyRecentPage", page)
        invoke(service, "acknowledgeOverlayTail") // looking at history
        assertEquals("m7", banner(service))
        assertEquals(1, invoke(service, "readUnread"))
        list.windowShown = false
        invoke(service, "followLatestMessages")
        assertEquals("m7", banner(service))
        assertEquals(1, invoke(service, "readUnread"))
        assertEquals(true, get(service, "pendingReadReceipt"))
        list.windowShown = true
        invoke(service, "followLatestMessages")
        assertNull(banner(service))
        assertEquals(0, invoke(service, "readUnread"))
        seedUnread(service, "m7", "m8")
        invoke(service, "applyRecentPage", page)
        invoke(service, "acknowledgeOverlayTail")
        assertNull(banner(service))
        assertEquals(1, invoke(service, "readUnread"))
    }

    @Test fun acceptingAnOlderInlineReplyLeavesTheNewBadge() = withHistory { service, _, _ ->
        val target = requireNotNull(NotificationReplyTarget.from("m7", "a".repeat(64)))
        seedUnread(service, "m7", "m8")
        invoke(service, "acknowledgeInlineReply", target)
        assertNull(banner(service))
        assertEquals(1, invoke(service, "readUnread"))
        seedUnread(service, "m7")
        invoke(service, "acknowledgeInlineReply", target)
        assertNull(banner(service))
        assertEquals(0, invoke(service, "readUnread"))
    }

    @Test fun olderHistoryTransportExceptionDoesNotEscapeTheUiHandler() = withHistory { service, channel, button ->
        channel.throwOnInvoke = true
        invoke(service, "loadOlderMessages")
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue(button.isEnabled)
        assertEquals(1, (get(service, "loadedMessages") as List<*>).size)
    }
    @Test fun olderHistoryTimeoutRestoresButtonAndLateReplyCannotAppendRows() = withHistory { service, channel, button ->
        invoke(service, "loadOlderMessages")
        assertFalse(button.isEnabled)
        val old = channel.calls.single().second
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(9))
        assertTrue(button.isEnabled)
        invoke(service, "loadOlderMessages")
        old.success(listOf(mapOf("id" to "late", "role" to "user")))
        shadowOf(Looper.getMainLooper()).idle()
        assertFalse(button.isEnabled) // An old reply must not finish the new read.
        assertEquals(1, (get(service, "loadedMessages") as List<*>).size)
        channel.calls.last().second.success(listOf(mapOf("id" to "fresh", "role" to "user")))
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue(button.isEnabled)
        assertEquals(2, (get(service, "loadedMessages") as List<*>).size)
    }
    @Test fun replacingHistoryWhileOlderPageIsInFlightDoesNotResurrectOldRows() = withHistory { service, channel, button ->
        invoke(service, "loadOlderMessages")
        set(service, "loadedMessages", mutableListOf<Any>())
        channel.calls.single().second.success(listOf(mapOf("id" to "old", "role" to "user")))
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue(button.isEnabled)
        assertTrue((get(service, "loadedMessages") as List<*>).isEmpty())
    }
    @Test fun replacedChannelRejectsOldHistoryAndRestoresReadControl() = withHistory { service, channel, button ->
        invoke(service, "loadOlderMessages")
        set(service, "backgroundCommands", Channel())
        channel.calls.single().second.success(listOf(mapOf("id" to "old", "role" to "user")))
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue(button.isEnabled)
        assertEquals(1, (get(service, "loadedMessages") as List<*>).size)
    }
    @Test fun destroyedServiceIgnoresReadTimeoutAndReply() = withHistory { service, channel, button ->
        invoke(service, "loadOlderMessages")
        (get(service, "lifetime") as OverlayWindowSession).destroy()
        channel.calls.single().second.success(listOf(mapOf("id" to "late", "role" to "user")))
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(9))
        assertEquals(1, (get(service, "loadedMessages") as List<*>).size)
        assertFalse(button.isEnabled) // Obsolete UI receives no writes.
    }
    @Test fun initialNativeIdleStopsCrossEngineTtsPolling() {
        val channel = Channel(); val service = service(channel)
        try {
            invoke(service, "beginTtsPolling")
            channel.calls.single().second.success(mapOf("phase" to "idle", "version" to 0L))
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(3))
            assertEquals(1, channel.calls.count { it.first == "ttsSnapshot" })
        } finally { cleanup(service) }
    }
    @Test fun oldSpeechButtonAndOldErrorCannotClearTheNextPreparation() {
        val channel = Channel(); val service = service(channel)
        try {
            invoke(service, "speakMessage", "one")
            val first = get(service, "preparingSpeech") as String
            invoke(service, "speakMessage", "two")
            invoke(service, "speakMessage", "one")
            val latest = get(service, "preparingSpeech") as String
            assertNotEquals(first, latest)
            invoke(service, "stopSpeech", "one", null, first)
            channel.calls.first().second.error("offline", null, null)
            shadowOf(Looper.getMainLooper()).idle()
            assertEquals(latest, get(service, "preparingSpeech"))
            invoke(service, "stopSpeech", "one", null, latest)
            assertNull(get(service, "preparingSpeech"))
            assertEquals("idle", get(service, "overlayTtsPhase"))
        } finally { cleanup(service) }
    }
    @Test fun ttsSnapshotTimeoutContinuesPollingAndIgnoresLatePlayingState() {
        val channel = Channel(); val service = service(channel)
        try {
            invoke(service, "beginTtsPolling")
            val old = channel.calls.single().second
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
            assertTrue(channel.calls.count { it.first == "ttsSnapshot" } >= 2)
            old.success(mapOf("phase" to "playing", "message_id" to "late"))
            shadowOf(Looper.getMainLooper()).idle()
            assertNotEquals("late", get(service, "overlayTtsMessageId"))
        } finally { cleanup(service) }
    }
    @Test fun duplicateHistoryRepliesHaveOnlyOneTerminalEffect() = withHistory { service, channel, button ->
        invoke(service, "loadOlderMessages")
        val reply = channel.calls.single().second
        reply.success(listOf(mapOf("id" to "first", "role" to "user")))
        reply.success(listOf(mapOf("id" to "second", "role" to "user")))
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue(button.isEnabled)
        assertEquals(2, (get(service, "loadedMessages") as List<*>).size)
    }

    @Test fun channelReplacementBetweenTransportAndUiApplyCannotInsertOldRows() = withHistory { service, channel, button ->
        invoke(service, "loadOlderMessages")
        channel.calls.single().second.success(listOf(mapOf("id" to "old", "role" to "user")))
        // Transport completion queues UI application. Replace the engine in
        // that gap to verify the check at the actual state mutation boundary.
        Handler(Looper.getMainLooper()).post { set(service, "backgroundCommands", Channel()) }
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue(button.isEnabled)
        assertEquals(1, (get(service, "loadedMessages") as List<*>).size)
    }

}
