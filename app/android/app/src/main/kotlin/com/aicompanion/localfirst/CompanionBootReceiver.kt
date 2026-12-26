package com.aicompanion.localfirst

import android.app.AlarmManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.provider.Settings

/** Restores the explicitly user-enabled persistent companion after reboot/update. */
class CompanionBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        val action = intent?.action ?: return
        if (action == AlarmManager.ACTION_SCHEDULE_EXACT_ALARM_PERMISSION_STATE_CHANGED) {
            // The grant may already have been revoked. restore checks the current
            // permission again and only re-arms future alarms, never a past ring.
            runCatching { CalendarReminderAlarm.restore(context) }
            return
        }
        if (action != Intent.ACTION_BOOT_COMPLETED &&
            action != Intent.ACTION_MY_PACKAGE_REPLACED &&
            action != Intent.ACTION_TIMEZONE_CHANGED &&
            action != Intent.ACTION_TIME_CHANGED) {
            return
        }
        // The diagnostic alarm is independent from the overlay preference and
        // survives an update/reboot through its persisted due time.
        runCatching { DelayedProactiveTestReceiver.restoreIfScheduled(context) }
        if (action == Intent.ACTION_BOOT_COMPLETED ||
            action == Intent.ACTION_MY_PACKAGE_REPLACED) {
            runCatching { CalendarReminderAlarm.recoverInterruptedRing(context) }
        }
        runCatching { CalendarReminderAlarm.restore(context) }
        if (action == Intent.ACTION_TIMEZONE_CHANGED || action == Intent.ACTION_TIME_CHANGED) return
        if (!CompanionRuntimeState.isOverlayUserEnabled(context)) return
        if (!Settings.canDrawOverlays(context)) {
            NativeEventStore.addDeviceEvent(
                context,
                source = "system",
                eventType = "overlay_restore_skipped_permission",
                appPackage = context.packageName,
                summary = "悬浮陪伴曾开启，但系统当前未授予悬浮窗权限。",
            )
            return
        }
        OverlayBubbleService.startPersistent(context, "${action.substringAfterLast('.')}:restore")
    }
}
