package com.aicompanion.localfirst

import android.app.Notification
import android.content.ComponentName
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import java.security.MessageDigest
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

class NotificationBridgeService : NotificationListenerService() {
    companion object {
        internal val events = NotificationEventQueue(
            ThreadPoolExecutor(
                0, 1, 30L, TimeUnit.SECONDS, ArrayBlockingQueue(1),
                { job -> Thread(job, "notification-event-writer") },
            ),
        )

        private const val HEX = "0123456789abcdef"
        // The listener and its writer run on separate threads. Reuse only
        // the digest engine, never a notification key, text or hash input.
        private val digests = object : ThreadLocal<MessageDigest>() {
            override fun initialValue(): MessageDigest = MessageDigest.getInstance("SHA-256")
        }
        private fun digest(value: String): String {
            val bytes = checkNotNull(digests.get()).digest(value.toByteArray(Charsets.UTF_8))
            return buildString(64) {
                for (b in bytes) {
                    append(HEX[(b.toInt() ushr 4) and 15])
                    append(HEX[b.toInt() and 15])
                }
            }
        }
    }

    private fun recordConnection(type: String, summary: String) {
        val context = applicationContext
        events.offer(null, false, SystemClock.elapsedRealtime()) {
            NativeEventStore.addDeviceEvent(context, "system", type, context.packageName, summary)
        }
    }

    override fun onListenerConnected() {
        super.onListenerConnected()
        CompanionRuntimeState.setNotificationListenerConnected(true)
        recordConnection("notification_listener_connected", "通知感知服务已连接。")
    }

    override fun onListenerDisconnected() {
        CompanionRuntimeState.setNotificationListenerConnected(false)
        events.disconnected()
        recordConnection("notification_listener_disconnected", "通知感知服务与系统断开，已请求重新绑定。")
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            runCatching {
                requestRebind(ComponentName(this, NotificationBridgeService::class.java))
            }
        }
        super.onListenerDisconnected()
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        val item = sbn ?: return
        val sourcePackage = item.packageName
        if (!PrivacyFilter.allowPackage(sourcePackage)) return
        val notification = item.notification
        val extras = notification.extras ?: return
        val title = PrivacyFilter.sanitize(extras.getCharSequence(Notification.EXTRA_TITLE), 120)
        val text = PrivacyFilter.sanitize(extras.getCharSequence(Notification.EXTRA_TEXT), 280)
        val summary = listOf(title, text).filter { it.isNotBlank() }.joinToString(" · ")
        if (summary.isBlank()) return
        @Suppress("DEPRECATION")
        val messages = extras.getParcelableArray(Notification.EXTRA_MESSAGES)
        val latestMessage = messages?.lastOrNull() as? Bundle
        val groupSummary = notification.flags and Notification.FLAG_GROUP_SUMMARY != 0
        val keyHash = item.key?.takeIf { it.isNotBlank() }?.let { digest(it) }.orEmpty()
        val progress = DownloadProgress.active(
            sourcePackage, summary, notification.category, item.isOngoing, messages != null, groupSummary,
            extras.getInt(Notification.EXTRA_PROGRESS, -1),
            extras.getInt(Notification.EXTRA_PROGRESS_MAX, 0),
            extras.getBoolean(Notification.EXTRA_PROGRESS_INDETERMINATE, false),
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) notification.channelId else null,
        )
        // Detach from Android's live objects. Never enqueue an SBN, Bundle,
        // raw message body, unfiltered title or original notification key.
        val notificationId = item.id
        val category = PrivacyFilter.notificationCategory(notification.category.orEmpty())
        val ongoing = item.isOngoing
        val foreground = notification.flags and Notification.FLAG_FOREGROUND_SERVICE != 0
        val messaging = latestMessage != null
        val messageTime = latestMessage?.getLong("time", 0L) ?: 0L
        // Hash before handing off to the worker. Do not capture text in a
        // delayed callback or store content in a device event or its metadata.
        val messageHash = if (PrivacyFilter.needsNotificationDigest(
                sourcePackage, category, messaging, ongoing, foreground, groupSummary,
            )) {
            digest(latestMessage?.getCharSequence("text")?.toString() ?: summary)
        } else null
        val context = applicationContext
        // Ignore the playback clock. Changes in play/pause controls, text,
        // foreground or summary flags start a new state immediately.
        val mediaState = if (category == Notification.CATEGORY_TRANSPORT &&
            keyHash.isNotEmpty() && messages == null && !progress &&
            !extras.containsKey(Notification.EXTRA_PROGRESS) &&
            !extras.getBoolean(Notification.EXTRA_PROGRESS_INDETERMINATE, false)
        ) {
            val controls = notification.actions.orEmpty().map { it.title?.toString().orEmpty() }
            digest(listOf(sourcePackage, keyHash, title, text, category, ongoing, foreground,
                groupSummary, controls).joinToString("\u0000"))
        } else null
        events.offer(keyHash, progress, SystemClock.elapsedRealtime(), mediaState) { intermediate ->
            val metadata = buildMap<String, Any> {
                put("category", category)
                if (ongoing) put("ongoing", true)
                if (foreground) put("foreground_service", true)
                if (groupSummary) put("group_summary", true)
                if (messaging) put("messaging_style", true)
                if (messageHash != null) {
                    if (keyHash.isNotEmpty()) put("notification_key_hash", keyHash)
                    else put("notification_id", notificationId)
                    if (messageTime > 0) put("message_time", messageTime)
                    put("message_digest", messageHash)
                }
            }
            NativeEventStore.addDeviceEvent(
                context,
                source = "notification",
                eventType = "notification_posted",
                appPackage = sourcePackage,
                summary = null,
                metadata = metadata,
            )
            // Intermediate samples should not take the shared wake slot
            // from an incoming message. First, terminal and other events
            // retain the normal coarse wake on the same worker.
            if (!intermediate) {
                context.run { OverlayBubbleService.requestSignalBrainWake(this, "notification") }
            }
        }
    }

    override fun onNotificationRemoved(sbn: StatusBarNotification?) {
        val item = sbn ?: return
        if (PrivacyFilter.allowPackage(item.packageName)) item.key?.let { events.removed(digest(it)) }
    }

    override fun onDestroy() {
        events.disconnected()
        CompanionRuntimeState.setNotificationListenerConnected(false)
        super.onDestroy()
    }
}
