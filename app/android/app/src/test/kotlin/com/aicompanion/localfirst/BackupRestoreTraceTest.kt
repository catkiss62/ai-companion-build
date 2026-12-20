package com.aicompanion.localfirst

import android.content.Context
import android.os.Looper
import org.json.JSONArray
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.LooperMode
import java.time.Duration

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], manifest = Config.NONE)
@LooperMode(LooperMode.Mode.PAUSED)
class BackupRestoreTraceTest {
    @Test fun leaseDiagnosticsKeepOnlyLatestValidEventPerKindAndClearIndependently() {
        val ctx: Context = RuntimeEnvironment.getApplication()
        val state = CompanionRuntimeState
        fun slots() = state.runtimeInfo(ctx)["leaseRecovery"] as Map<*, *>
        state.clearLeaseRecovery(ctx)
        state.noteLeaseRecovery(ctx, "media_timeout", 30001L, "current")
        state.noteLeaseRecovery(ctx, "transfer_slow", 8000L, "writer")
        state.noteLeaseRecovery(ctx, mapOf("kind" to "media_timeout", "elapsedMs" to 31000,
            "reason" to "legacy", "text" to "private-body"))
        state.noteLeaseRecovery(ctx, "media_timeout", 30002L, "private-token")
        state.noteLeaseRecovery(ctx, "media_success", 1L, "current")
        state.noteLeaseRecovery(ctx, "media_slow", -1L, "current")
        state.noteLeaseRecovery(ctx, mapOf("kind" to "transfer_timeout", "elapsedMs" to "text"))
        val snapshot = slots()
        assertEquals(setOf("media_timeout", "transfer_slow"), snapshot.keys)
        val timeout = snapshot["media_timeout"] as Map<*, *>
        assertEquals(setOf("at", "reason", "elapsedMs"), timeout.keys)
        assertEquals(31000L, timeout["elapsedMs"])
        assertEquals("legacy", timeout["reason"])
        state.clearLeaseRecovery(ctx)
        assertTrue(slots().isEmpty())
    }

    @Test fun separatesLocalSettingsSecureStoreAndIslandBeforeDatabase() {
        val ctx: Context = RuntimeEnvironment.getApplication()
        val stages = listOf("preferences", "secure", "island_binding", "island_store", "island_epoch", "island_inbox", "island_photos", "island_recheck", "island_stage", "island_memories")
        BackupRestoreTrace.mark(ctx, "split", "prepare")
        for (stage in stages) {
            BackupRestoreTrace.mark(ctx, "split", stage)
            val active = JSONArray(BackupRestoreTrace.diagnostic(ctx)).getJSONObject(0)
            assertEquals(stage, active.getString("stage"))
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(25))
        }
        BackupRestoreTrace.mark(ctx, "split", "database")
        BackupRestoreTrace.mark(ctx, "split", "success")
        val complete = JSONArray(BackupRestoreTrace.diagnostic(ctx)).getJSONObject(0)
        assertEquals("success", complete.getString("status"))
        for (stage in stages) assertTrue(complete.getJSONObject("elapsed").getLong(stage) >= 25)
    }

    @Test fun interruptedAttemptRetainsLastStageAndBoundedTiming() {
        val ctx: Context = RuntimeEnvironment.getApplication()
        BackupRestoreTrace.mark(ctx, "attempt", "prepare")
        BackupRestoreTrace.mark(ctx, "attempt", "writers", "chat_turn_lease")
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(31))
        val prefs = ctx.getSharedPreferences("local_restore_timing_v1", Context.MODE_PRIVATE)
        val rows = JSONArray(prefs.getString("recent", "[]"))
        rows.getJSONObject(0).put("process", "previous-process")
        prefs.edit().putString("recent", rows.toString()).commit()
        val old = JSONArray(BackupRestoreTrace.diagnostic(ctx)).getJSONObject(0)
        assertEquals("interrupted", old.getString("status"))
        assertEquals("writers", old.getString("stage"))
        assertEquals("chat_turn_lease", old.getString("lastWriter"))
        assertTrue(old.getLong("atLeastMs") >= 30000)
        assertFalse(old.has("id"))
        assertTrue(old.getLong("availableMiB") >= 0)
        for (i in 1..3) {
            BackupRestoreTrace.mark(ctx, "try$i", "prepare")
            BackupRestoreTrace.mark(ctx, "try$i", "shared_media")
            BackupRestoreTrace.mark(ctx, "try$i", "failed")
        }
        val recent = JSONArray(BackupRestoreTrace.diagnostic(ctx))
        assertEquals(3, recent.length())
        assertEquals("failed", recent.getJSONObject(0).getString("status"))
        assertEquals("shared_media", recent.getJSONObject(0).getString("stage"))
    }
}
