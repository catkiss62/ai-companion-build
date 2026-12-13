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
        private fun digest(value: String): String {
            val bytes = MessageDigest.getInstance("SHA-256").digest(value.toByteArray(Charsets.UTF_8))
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
        val keyHash = digest(item.key)
        val progress = DownloadProgress.active(
            sourcePackage, summary, notification.category, item.isOngoing, messages != null, groupSummary,
            extras.getInt(Notification.EXTRA_PROGRESS, -1),
            extras.getInt(Notification.EXTRA_PROGRESS_MAX, 0),
            extras.getBoolean(Notification.EXTRA_PROGRESS_INDETERMINATE, false),
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) notification.channelId else null,
        )
        // Detach from Android's live objects. Never enqueue an SBN, Bundle,
        // raw message body, unfiltered title or original notification key.
        val metadata = mapOf(
            "notification_id" to item.id,
            "notification_key_hash" to keyHash,
            "category" to (notification.category ?: ""),
            "ongoing" to item.isOngoing,
            "foreground_service" to (notification.flags and Notification.FLAG_FOREGROUND_SERVICE != 0),
            "group_summary" to groupSummary,
            "messaging_style" to (latestMessage != null),
            "message_time" to (latestMessage?.getLong("time", 0L) ?: 0L),
            "message_digest" to digest(latestMessage?.getCharSequence("text")?.toString() ?: summary),
        )
        val context = applicationContext
        events.offer(keyHash, progress, SystemClock.elapsedRealtime()) {
            NativeEventStore.addDeviceEvent(
                context,
                source = "notification",
                eventType = "notification_posted",
                appPackage = sourcePackage,
                summary = summary,
                metadata = metadata,
            )
            // Keep DB ownership checks and the coarse wake on the same worker.
            context.run { OverlayBubbleService.requestSignalBrainWake(this, "notification") }
        }
    }

    override fun onNotificationRemoved(sbn: StatusBarNotification?) {
        val item = sbn ?: return
        if (PrivacyFilter.allowPackage(item.packageName)) events.removed(digest(item.key))
    }

    override fun onDestroy() {
        events.disconnected()
        CompanionRuntimeState.setNotificationListenerConnected(false)
        super.onDestroy()
    }
}
