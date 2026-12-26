package com.aicompanion.localfirst

import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [35])
class OverlayMessageChannelTest {
    @Test fun checksTheSelectedChannelWithoutTreatingQuietAsBlocked() {
        val manager = RuntimeEnvironment.getApplication()
            .getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        shadowOf(manager).setNotificationsEnabled(true)
        manager.createNotificationChannel(
            NotificationChannel("quiet", "Quiet", NotificationManager.IMPORTANCE_LOW))
        manager.createNotificationChannel(
            NotificationChannel("blocked", "Blocked", NotificationManager.IMPORTANCE_NONE))
        assertNull(MessageChannelStatus.blockedReason(manager, "quiet"))
        assertEquals("channel_disabled", MessageChannelStatus.blockedReason(manager, "blocked"))
        assertEquals("channel_missing", MessageChannelStatus.blockedReason(manager, "absent"))
        shadowOf(manager).setNotificationsEnabled(false)
        assertEquals("notifications_disabled", MessageChannelStatus.blockedReason(manager, "quiet"))
    }
}
