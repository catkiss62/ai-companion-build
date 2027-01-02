package com.aicompanion.localfirst

import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.database.MatrixCursor
import android.database.sqlite.SQLiteDatabase
import android.net.Uri
import android.os.Binder

/** Title-screen preview before a town or a binding exists. No Flutter engine,
 * gameplay session or cached profile is needed. Never expose raw settings. */
class ValleyProfileProvider : ContentProvider() {
    override fun onCreate() = true

    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?,
    ): Cursor? {
        val app = context ?: return null
        if (uri.toString() != "content://com.aicompanion.localfirst.valley.profile/v1/traits" ||
            projection != null || selection != null || selectionArgs != null || sortOrder != null
        ) return null
        val uid = Binder.getCallingUid()
        if (!runCatching { app.trustedValleyCaller(uid) }.getOrDefault(false)) {
            throw SecurityException("Valley only")
        }
        return runCatching {
            val file = app.getDatabasePath("ai_companion.db")
            if (!file.isFile) return null
            SQLiteDatabase.openDatabase(file.absolutePath, null, SQLiteDatabase.OPEN_READONLY).use { db ->
                db.rawQuery(TRAITS, null).use { row ->
                    if (!row.moveToFirst()) return null
                    MatrixCursor(arrayOf("base", "posture"), 1).apply {
                        addRow(arrayOf(row.getString(0), row.getString(1)))
                    }
                }
            }
        }.getOrNull()
    }

    override fun getType(uri: Uri): String? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri = throw UnsupportedOperationException()
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int =
        throw UnsupportedOperationException()
    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?): Int =
        throw UnsupportedOperationException()

    // Keep both adopted options in one SQLite snapshot. Return only catalog
    // literals even for unknown or imported values. The Flutter test runs
    // this exact projection against every PersonalityCatalog combination.
    private companion object {
        const val TRAITS = """
            SELECT CASE b.value
                WHEN 'outgoing' THEN '元气外放 · 反应鲜明，愿意先说出喜欢与不喜欢。'
                WHEN 'reserved' THEN '清冷内敛 · 话少而有分量，情绪藏在细节和选择里。'
                WHEN 'gentle' THEN '温柔沉静 · 稳定、细腻，柔软里保留判断与主动。'
                WHEN 'playful' THEN '慵懒调皮 · 松弛、会逗弄，偶尔一本正经地跑远。'
                WHEN 'forthright' THEN '直爽泼辣 · 直来直去，有自然说脏话的习惯，粗鲁里也保留真实关心。'
                ELSE '自然 · 你有自己的主见和好恶，可以好奇、开玩笑，也会有只想安静待着的时候。'
            END AS base, CASE p.value
                WHEN 'equal' THEN '平等恋人 · 彼此靠近，也彼此保留主见。'
                WHEN 'younger' THEN '妹系亲近 · 妹系相处姿态，黏近、直率、会撒赖。'
                WHEN 'older' THEN '姐系引导 · 从容、会带节奏，也允许自己被看穿。'
                WHEN 'impish' THEN '小恶魔主动 · 喜欢挑逗和试探，享受来回拉扯。'
                ELSE '未额外指定 · 玩家是与你长期相伴的用户。'
            END AS posture
            FROM settings b, settings p
            WHERE b.key = 'personality_base_key' AND p.key = 'personality_posture_key'
                AND EXISTS (SELECT 1 FROM settings WHERE key = 'active_brain' AND value = '1')
                AND NOT EXISTS (SELECT 1 FROM settings WHERE
                    (key = 'transfer_lock' AND value = '1') OR
                    (key = 'snapshot_recovery_pending_v1' AND value <> ''))
        """
    }
}
