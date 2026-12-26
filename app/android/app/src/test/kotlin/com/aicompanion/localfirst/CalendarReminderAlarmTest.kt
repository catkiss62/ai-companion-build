package com.aicompanion.localfirst

import android.app.AlarmManager
import android.content.Context
import android.content.Intent
import java.util.Calendar
import org.json.JSONArray
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.LooperMode
import org.robolectric.shadows.ShadowAlarmManager

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [31])
@LooperMode(LooperMode.Mode.PAUSED)
class CalendarReminderAlarmTest {
    private fun mirror(title: String = "出发", hour: Int = 9, minute: Int = 30) =
        listOf(mapOf<String, Any?>(
            "id" to "target", "title" to title, "year" to 2026, "month" to 1, "day" to 1,
            "repeat" to "daily", "hour" to hour, "minute" to minute
        ))

    @Test fun grantAndRevokeRearmUnchangedMirror() {
        val context = RuntimeEnvironment.getApplication()
        val alarms = shadowOf(context.getSystemService(AlarmManager::class.java))
        val prefs = context.getSharedPreferences("calendar_reminders_v1", Context.MODE_PRIVATE)
        ShadowAlarmManager.setCanScheduleExactAlarms(false)
        assertTrue(CalendarReminderAlarm.replaceAll(context, mirror(), "r1"))
        assertFalse(prefs.getBoolean("scheduled_exact", true))
        assertEquals(1, alarms.scheduledAlarms.size)

        ShadowAlarmManager.setCanScheduleExactAlarms(true)
        assertTrue(CalendarReminderAlarm.replaceAll(context, mirror(), "r1"))
        assertTrue(prefs.getBoolean("scheduled_exact", false))
        assertEquals(0L, alarms.scheduledAlarms.single().windowLengthMs)

        // Revocation removes exact alarms without a broadcast.
        assertNotNull(alarms.nextScheduledAlarm)
        ShadowAlarmManager.setCanScheduleExactAlarms(false)
        assertTrue(CalendarReminderAlarm.replaceAll(context, mirror(), "r1"))
        assertFalse(prefs.getBoolean("scheduled_exact", true))
        assertEquals(1, alarms.scheduledAlarms.size)

        // An installation with an old mirror has no record of the previous mode.
        assertNotNull(alarms.nextScheduledAlarm)
        assertTrue(prefs.edit().remove("scheduled_exact").commit())
        assertTrue(CalendarReminderAlarm.replaceAll(context, mirror(), "r1"))
        assertEquals(1, alarms.scheduledAlarms.size)
    }

    @Test fun permissionBroadcastRearmsWithoutRestartingRing() {
        val context = RuntimeEnvironment.getApplication()
        val alarms = shadowOf(context.getSystemService(AlarmManager::class.java))
        ShadowAlarmManager.setCanScheduleExactAlarms(false)
        assertTrue(CalendarReminderAlarm.replaceAll(context, mirror(), "r1"))
        assertTrue(CalendarReminderRuntime.start(context, "target", System.currentTimeMillis(), "出发"))
        val original = CalendarReminderRuntime.records(context).single()
        ShadowAlarmManager.setCanScheduleExactAlarms(true)
        val grant = Intent(AlarmManager.ACTION_SCHEDULE_EXACT_ALARM_PERMISSION_STATE_CHANGED)
        CompanionBootReceiver().onReceive(context, grant)
        assertEquals(0L, alarms.scheduledAlarms.single().windowLengthMs)
        val current = CalendarReminderRuntime.records(context).single()
        assertEquals(original.getLong("deadlineAt"), current.getLong("deadlineAt"))
        assertEquals("ringing", current.getString("status"))
        assertEquals("pending", current.getString("delivery"))
    }

    @Test
    @Config(sdk = [24])
    fun longTitleSurvivesMirrorAndRuntime() {
        val context = RuntimeEnvironment.getApplication()
        val title = "准".repeat(79) + "🐳"
        val due = Calendar.getInstance().apply {
            set(Calendar.SECOND, 0)
            set(Calendar.MILLISECOND, 0)
        }
        val entries = mirror(title, due.get(Calendar.HOUR_OF_DAY), due.get(Calendar.MINUTE))
        assertTrue(CalendarReminderAlarm.replaceAll(context, entries, "r1"))
        val prefs = context.getSharedPreferences("calendar_reminders_v1", Context.MODE_PRIVATE)
        assertEquals(title, JSONArray(prefs.getString("entries", "[]")).getJSONObject(0).getString("title"))
        assertTrue(prefs.getBoolean("scheduled_exact", false))
        repeat(2) { CalendarReminderAlarm.fire(context, "target", due.timeInMillis) }
        assertEquals(title, CalendarReminderRuntime.records(context).single().getString("title"))
    }
}
