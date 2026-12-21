package com.aicompanion.localfirst

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.provider.Settings

/** Resolve the route at tap time. The setting or permission may have changed
 * since posting. A notification must enter an Activity directly on Android 12+. */
class NotificationChatActivity : Activity() {
    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        try {
            val opened = canOpenOverlay(this) && runCatching {
                val service = Intent(this, OverlayBubbleService::class.java)
                    .setAction(OverlayBubbleService.ACTION_SHOW_CHAT)
                    .putExtra("reason", "message_notification")
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !OverlayBubbleService.running) {
                    startForegroundService(service)
                } else startService(service)
            }.getOrNull() != null
            if (!opened) startActivity(mainChatIntent(this))
        } finally {
            finish()
        }
    }

    companion object {
        internal fun canOpenOverlay(context: Context): Boolean =
            CompanionRuntimeState.isOverlayUserEnabled(context) && Settings.canDrawOverlays(context)

        internal fun mainChatIntent(context: Context): Intent =
            Intent(context, MainActivity::class.java)
                .putExtra(MainActivity.EXTRA_OPEN_CHAT, true)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP)
    }
}
