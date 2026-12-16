package com.aicompanion.localfirst

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

/** Local timing only. Kept outside the restored database, including failed attempts. */
internal object BackupRestoreTrace {
    private val process = UUID.randomUUID().toString()
    private val main = Handler(Looper.getMainLooper())
    private val timerTokens = mutableMapOf<String, Any>()
    private val stages = setOf("prepare", "picker", "copy", "validate", "confirm", "freeze", "writers",
        "lock", "files", "attachments", "album", "shared_media", "portable", "journal",
        "qq", "activate", "preferences", "secure", "island_binding", "island_store", "island_epoch", "island_inbox", "island_photos", "island_recheck", "island_stage", "island_memories",
        "database", "commit", "cleanup", "sync", "release")
    private val ends = setOf("success", "failed", "canceled", "recovery_pending")
    private fun prefs(ctx: Context) = ctx.getSharedPreferences("local_restore_timing_v1",Context.MODE_PRIVATE)
    private fun records(ctx: Context) = JSONArray(prefs(ctx).getString("recent","[]"))
    private fun save(ctx: Context, rows: JSONArray) = prefs(ctx).edit().putString("recent",rows.toString()).apply()

    @Synchronized fun mark(context: Context, id: String?, stage: String, writer: String? = null) {
        if (id == null || stage !in stages && stage !in ends) return
        runCatching {
            val ctx = context.applicationContext
            val rows = records(ctx)
            val now = SystemClock.elapsedRealtime()
            val entry = (0 until rows.length()).map { rows.getJSONObject(it) }.firstOrNull { it.optString("id") == id }
                ?: if (stage == "prepare" && id.length in 1..40) {
                    while (rows.length() >= 3) rows.remove(0)
                    JSONObject().put("id",id).put("process",process).put("startedAt",System.currentTimeMillis())
                        .put("startTick",now).put("status","running").put("elapsed",JSONObject()).also { rows.put(it) }
                } else return
            if (entry.optString("status") != "running" || entry.optString("process") != process) return
            if (stage == "prepare") entry.put("availableMiB", ctx.filesDir.usableSpace / 1048576L)
            val previous = entry.optString("stage")
            if (stage == "writers" && writer != null && writer.matches(Regex("[a-z_]{1,64}"))) {
                if (entry.optString("lastWriter") == writer) return
                val count = entry.optInt("writerChanges")
                if (count < 8) {
                    entry.put("lastWriter",writer).put("writerChanges",count + 1)
                    if (count == 0) entry.put("firstWriter",writer)
                } else return
            } else if (previous == stage) return
            if (previous != stage) {
                timerTokens.remove(id)?.let { main.removeCallbacksAndMessages(it) }
                val ms = entry.getJSONObject("elapsed")
                if (previous.isNotEmpty()) ms.put(previous,ms.optLong(previous) + now - entry.getLong("stageTick"))
                if (stage in ends) {
                    entry.put("status",stage).put("totalMs",now - entry.getLong("startTick"))
                } else {
                    entry.put("stage",stage).put("stageTick",now).put("atLeastMs",0)
                    if (stage != "picker" && stage != "confirm") {
                        val token = Any()
                        timerTokens[id] = token
                        for (delay in listOf(30000L, 90000L)) {
                            main.postAtTime({ slow(ctx,id,stage,now) }, token, SystemClock.uptimeMillis() + delay)
                        }
                    }
                }
            }
            save(ctx,rows)
        }
    }

    @Synchronized private fun slow(ctx: Context,id: String,stage: String,tick: Long) {
        runCatching {
            val rows = records(ctx)
            val e = (0 until rows.length()).map { rows.getJSONObject(it) }.firstOrNull {
                it.optString("id") == id && it.optString("stage") == stage &&
                    it.optString("status") == "running" && it.optLong("stageTick") == tick
            } ?: return
            e.put("atLeastMs",SystemClock.elapsedRealtime() - tick)
            save(ctx,rows)
        }
    }

    @Synchronized fun diagnostic(ctx: Context): String = runCatching {
        val rows = records(ctx)
        for (i in 0 until rows.length()) {
            val row = rows.getJSONObject(i)
            if (row.optString("status") == "running" && row.optString("process") != process)
                row.put("status","interrupted")
            for (key in listOf("process","id","stageTick","startTick")) row.remove(key)
        }
        rows.toString()
    }.getOrDefault("[]")
}
