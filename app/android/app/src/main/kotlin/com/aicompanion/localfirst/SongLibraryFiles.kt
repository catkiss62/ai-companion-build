package com.aicompanion.localfirst

import android.content.Context
import android.util.AtomicFile
import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.KeyStore
import java.util.concurrent.ForkJoinPool
import java.util.concurrent.atomic.AtomicBoolean

/** Local upgrade only. Never open the retired credential or contact its issuer. */
internal object RetiredSongUpload {
    private val started = AtomicBoolean()

    fun cleanupOnce(app: Context) {
        if (!started.compareAndSet(false, true)) return
        ForkJoinPool.commonPool().execute {
            runCatching {
                clearLocalSettings(app) { alias ->
                    val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
                    if (store.containsAlias(alias)) store.deleteEntry(alias)
                }
            } // A failed migration can retry at the next cold start.
        }
    }

    internal fun clearLocalSettings(app: Context, removeKey: (String) -> Unit) {
        val marker = File(app.noBackupFilesDir, "retired_song_upload_v1")
        if (marker.exists()) return
        val token = File(app.noBackupFilesDir, "song_backup_token")
        AtomicFile(token).delete()
        app.deleteSharedPreferences("song_backup_policy")
        removeKey("little_whale.song_backup.v1")
        if (!token.exists() && !File("${token.path}.bak").exists() &&
            !File("${token.path}.new").exists()) {
            marker.createNewFile()
        }
    }
}

/** Fixed at bridge registration. The caller never supplies a library or folder. */
internal enum class DownloadLibrary(
    val channel: String,
    val folder: String,
    val preferences: String,
    val picker: Int,
    val maxBytes: Long,
) {
    IMAGES("ai_companion/generated_library", "小鲸鱼图片库", "generated_library_v1", 0xF21B, 64L * 1024 * 1024),
    SONGS("ai_companion/song_library", "小鲸鱼歌曲库", "song_library_v1", 0xF21C, 256L * 1024 * 1024);

    fun accepts(operation: String, foreground: Boolean): Boolean = when (operation) {
        "ensure" -> true
        "verify" -> this == IMAGES || foreground
        "copyTo" -> this == SONGS || foreground
        "repair", "remove" -> this == IMAGES && foreground
        else -> false
    }
}

/** Only complete takes may leave the private directory. A restore is always
 * staged under a fresh name; Dart rechecks the take, duration and restore
 * generation before publishing the private WAV. */
internal object SongLibraryFiles {
    private const val UUID = "[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}"
    private const val TAKE = """$UUID\.$UUID\.wav"""
    private val original = Regex(TAKE)
    private val staging = Regex("""$TAKE\.$UUID\.local""")
    private const val TITLE = """a-zA-Z0-9_\u3400-\u9fff\u3040-\u30ff\uac00-\ud7a3-"""
    private val unsafe = Regex("[^$TITLE]+")

    fun displayName(hash: String, suffix: String, title: String?): String {
        val hint = unsafe.replace(title.orEmpty().take(160), "_").take(36).trim('_', '-')
        return "小鲸鱼-${if (hint.isEmpty()) "" else "$hint-"}$hash-$suffix.wav"
    }

    fun matchesName(name: String, hash: String): Boolean =
        Regex("""小鲸鱼-(?:[$TITLE]{1,36}-)?$hash-[0-9a-f]{12}(?: ?\([0-9]+\))?\.wav""").matches(name)

    fun privateFile(filesDir: File, path: String, temporary: Boolean): File {
        val file = File(path)
        val root = File(filesDir, "singing/songs")
        require(file.parentFile == root)
        require((if (temporary) staging else original).matches(file.name))
        require(file.canonicalFile == File(filesDir.canonicalFile, "singing/songs/${file.name}"))
        if (!temporary) require(validWave(file))
        return file
    }

    // Same 44.1 kHz PCM and optional whl1 envelope as SingingWave.parse.
    // Inspect only the header and the tail marker, never buffer an entire song.
    fun validWave(file: File): Boolean {
        if (!file.isFile || file.length() !in 45L..DownloadLibrary.SONGS.maxBytes) return false
        return RandomAccessFile(file, "r").use { source ->
            val length = source.length()
            val data = ByteArray(44)
            source.readFully(data)
            val header = ByteBuffer.wrap(data).order(ByteOrder.LITTLE_ENDIAN)
            fun tag(offset: Int) = String(data, offset, 4, Charsets.US_ASCII)
            fun word(offset: Int) = header.getShort(offset).toInt()
            val channels = word(22)
            val block = channels * 2
            val bytes = header.getInt(40)
            if (tag(0) != "RIFF" || tag(8) != "WAVE" || tag(12) != "fmt " || tag(36) != "data" ||
                header.getInt(4).toLong() != length - 8 || header.getInt(16) != 16 || word(20) != 1 ||
                channels !in 1..2 || header.getInt(24) != 44100 || header.getInt(28) != 44100 * block ||
                word(32) != block || word(34) != 16 || bytes <= 0 || bytes % block != 0
            ) return@use false
            val end = 44L + bytes
            if (end == length) return@use true
            val windows = (bytes / block + 881) / 882
            if (length != end + 16 + windows + (windows and 1)) return@use false
            source.seek(end)
            source.readFully(data, 0, 8)
            tag(0) == "whl1" && header.getInt(4) == windows + 8
        }
    }
}
