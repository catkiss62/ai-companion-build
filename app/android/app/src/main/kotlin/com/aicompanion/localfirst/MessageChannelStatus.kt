package com.aicompanion.localfirst

import android.app.NotificationManager
import android.os.Build

/** notify() may silently discard messages when just one sound channel is off. */
internal object MessageChannelStatus {
    fun blockedReason(manager: NotificationManager, channelId: String): String? {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N && !manager.areNotificationsEnabled()) {
            return "notifications_disabled"
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return null
        val channel = manager.getNotificationChannel(channelId) ?: return "channel_missing"
        if (channel.importance == NotificationManager.IMPORTANCE_NONE) return "channel_disabled"
        val group = channel.group
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P && group != null &&
            manager.getNotificationChannelGroup(group)?.isBlocked == true) {
            return "channel_group_disabled"
        }
        return null
    }
}
