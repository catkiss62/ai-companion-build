package com.aicompanion.localfirst.singing

import android.content.ContentProvider
import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.content.pm.ProviderInfo
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.provider.MediaStore.MediaColumns as Col
import com.aicompanion.localfirst.DownloadLibrary
import com.aicompanion.localfirst.GeneratedImageLibrary
import com.aicompanion.localfirst.RetiredSongUpload
import com.aicompanion.localfirst.SongLibraryFiles
import java.io.File
import java.io.FileNotFoundException
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest
import java.util.UUID
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowContentResolver

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [35])
class R21SongLibraryTest {
    private lateinit var context: Context
    private lateinit var songs: GeneratedImageLibrary
    private lateinit var images: GeneratedImageLibrary
    private lateinit var store: Downloads
    private lateinit var file: File
    private val suffix = "0123456789ab"
    private fun staging() = File("${file.path}.${UUID.randomUUID()}.local")

    // An isolated local provider. Real ContentResolver streams are exercised,
    // but no external storage, network or production application is involved.
    class Downloads : ContentProvider() {
        data class Row(val values: ContentValues, val file: File)
        val rows = mutableMapOf<Uri, Row>()
        val readErrors = mutableMapOf<Uri, Exception>()
        var failWrite = false
        private var id = 1L
        override fun onCreate() = true
        override fun getType(uri: Uri): String? = null

        override fun insert(uri: Uri, values: ContentValues?): Uri {
            val key = ContentUris.withAppendedId(uri, id++)
            val directory = requireNotNull(context).cacheDir
            rows[key] = Row(ContentValues(requireNotNull(values)), File.createTempFile("row", ".tmp", directory))
            return key
        }

        override fun query(uri: Uri, projection: Array<out String>?, selection: String?,
            selectionArgs: Array<out String>?, sortOrder: String?): Cursor {
            val cursor = MatrixCursor(arrayOf(Col._ID, Col.DISPLAY_NAME))
            val args = requireNotNull(selectionArgs)
            check(args[1] == requireNotNull(context).packageName)
            for ((key, row) in rows) {
                if (row.values.getAsInteger(Col.IS_PENDING) == 0 &&
                    row.values.getAsString(Col.RELATIVE_PATH) == args[0]) {
                    cursor.addRow(arrayOf<Any>(ContentUris.parseId(key), row.values.getAsString(Col.DISPLAY_NAME)))
                }
            }
            return cursor
        }

        override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
            if (mode != "r" && failWrite) throw IOException("Write interrupted")
            if (mode == "r") {
                readErrors[uri]?.let { throw it }
                // Deleting bytes outside MediaStore may leave a queryable row.
                if (!rows.getValue(uri).file.exists()) {
                    throw FileNotFoundException("open failed: ENOENT (No such file or directory)")
                }
            }
            val flags = if (mode == "r") ParcelFileDescriptor.MODE_READ_ONLY
                else ParcelFileDescriptor.MODE_WRITE_ONLY or ParcelFileDescriptor.MODE_TRUNCATE
            return ParcelFileDescriptor.open(rows.getValue(uri).file, flags)
        }

        override fun update(uri: Uri, values: ContentValues?, selection: String?,
            selectionArgs: Array<out String>?): Int {
            rows.getValue(uri).values.putAll(requireNotNull(values))
            return 1
        }

        override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int {
            // Rollback uses an unpublished item URI. Explicit image removal
            // uses the collection with a guarded selection, like MediaStore.
            val key = if (selection == null) {
                if (rows[uri]?.values?.getAsInteger(Col.IS_PENDING) != 1) return 0
                uri
            } else {
                val args = requireNotNull(selectionArgs)
                val target = ContentUris.withAppendedId(uri, args[0].toLong())
                val values = rows[target]?.values ?: return 0
                if (selection != "${Col._ID}=? AND ${Col.OWNER_PACKAGE_NAME}=? AND " +
                    "${Col.RELATIVE_PATH}=? AND ${Col.DISPLAY_NAME}=? AND ${Col.IS_PENDING}=0" ||
                    args[1] != requireNotNull(context).packageName ||
                    values.getAsString(Col.RELATIVE_PATH) != args[2] ||
                    values.getAsString(Col.DISPLAY_NAME) != args[3] ||
                    values.getAsInteger(Col.IS_PENDING) != 0) return 0
                target
            }
            return if (rows.remove(key)?.file?.delete() == true) 1 else 0
        }
    }

    @Before fun setup() {
        context = RuntimeEnvironment.getApplication()
        store = Downloads()
        store.attachInfo(context, ProviderInfo().apply { authority = "media" })
        ShadowContentResolver.registerProviderInternal("media", store)
        images = GeneratedImageLibrary(context)
        songs = GeneratedImageLibrary(context, DownloadLibrary.SONGS)
        val root = File(context.filesDir, "singing/songs").apply { mkdirs() }
        file = File(root, "${UUID.randomUUID()}.${UUID.randomUUID()}.wav")
    }

    private fun bytes(envelope: Boolean = false): ByteArray {
        val buffer = ByteBuffer.allocate(44 + 1764 + if (envelope) 18 else 0).order(ByteOrder.LITTLE_ENDIAN)
        fun tag(text: String) { buffer.put(text.toByteArray(Charsets.US_ASCII)) }
        tag("RIFF")
        buffer.putInt(buffer.capacity() - 8)
        tag("WAVEfmt ")
        buffer.putInt(16).putShort(1).putShort(1).putInt(44100).putInt(88200).putShort(2).putShort(16)
        tag("data")
        buffer.putInt(1764)
        if (envelope) {
            buffer.position(44 + 1764)
            tag("whl1")
            buffer.putInt(9)
        }
        return buffer.array()
    }

    private fun sha(bytes: ByteArray) =
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

    @Test fun publishOnceAndRestoreOnlyFromVerifiedCopies() {
        val data = bytes(envelope = true)
        val hash = sha(data)
        file.writeBytes(data)
        assertFalse(songs.verify(hash, null))
        val uri = songs.ensure(file.path, hash, "../歌名\r\n/*?:第二版")
        assertTrue(songs.verify(hash, null))
        assertEquals(uri, songs.ensure(file.path, hash, "另一个标题"))
        val row = store.rows.values.single()
        assertArrayEquals(data, row.file.readBytes())
        assertEquals("Download/小鲸鱼歌曲库/", row.values.getAsString(Col.RELATIVE_PATH))
        assertEquals("audio/wav", row.values.getAsString(Col.MIME_TYPE))
        val name = row.values.getAsString(Col.DISPLAY_NAME)
        assertTrue(name.contains("歌名"))
        assertTrue(SongLibraryFiles.matchesName(name, hash))
        assertFalse(songs.remove(uri, hash))
        assertFalse(images.remove(uri, hash))
        assertFalse(images.verify(hash, uri))
        assertTrue(file.delete())
        val recovered = staging()
        assertTrue(songs.copyTo(recovered.path, hash, "content://untrusted/wrong"))
        assertArrayEquals(data, recovered.readBytes())
        assertFalse(file.exists())
        assertFalse(songs.copyTo(recovered.path, hash, uri))
        assertArrayEquals(data, recovered.readBytes())
        row.file.writeBytes(data.also { it[99] = 1 })
        assertFalse(songs.verify(hash, uri))
        val bad = staging()
        assertFalse(songs.copyTo(bad.path, hash, uri))
        assertFalse(bad.exists())
        file.writeBytes(bytes(envelope = true))
        assertNotEquals(uri, songs.ensure(file.path, hash))
        assertTrue(songs.copyTo(bad.path, hash, uri))
        assertArrayEquals(file.readBytes(), bad.readBytes())
        assertEquals(2, store.rows.size)
    }

    @Test fun invalidFilesAndScopeNeverPublishOrOverwrite() {
        val wave = bytes()
        val hash = sha(wave)
        file.writeBytes(wave)
        assertThrows(IllegalArgumentException::class.java) { images.ensure(file.path, hash) }
        assertThrows(IllegalArgumentException::class.java) { songs.copyTo(file.path, hash, null) }
        assertThrows(IllegalArgumentException::class.java) {
            songs.copyTo(File(context.cacheDir, staging().name).path, hash, null)
        }
        assertThrows(IllegalStateException::class.java) { songs.ensure(file.path, "0".repeat(64)) }
        assertTrue(store.rows.isEmpty())
        assertArrayEquals(wave, file.readBytes())
        for (invalid in listOf(wave.copyOf(43), wave.copyOf(100), bytes(true).also { it[1808] = 0 })) {
            file.writeBytes(invalid)
            assertThrows(IllegalArgumentException::class.java) { songs.ensure(file.path, sha(invalid)) }
        }
        assertTrue(store.rows.isEmpty())
        assertFalse(songs.allowRead(Uri.parse("content://com.android.externalstorage.documents/tree/primary%3ADownload")))
        assertFalse(songs.allowRead(Uri.parse("content://com.android.externalstorage.documents/tree/primary%3ADownload%2F小鲸鱼图片库")))
    }

    private fun imageOriginal(): File {
        val png = byteArrayOf(-119, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0)
        val root = File(context.filesDir, "media_blobs/originals").apply { mkdirs() }
        return File(root, "${sha(png)}.png").apply { writeBytes(png) }
    }

    @Test fun defaultImagePublisherKeepsItsOwnDirectoryAndDeletionAuthority() {
        val original = imageOriginal()
        val png = original.readBytes()
        val hash = sha(png)
        val uri = images.ensure(original.path, hash)
        assertTrue(images.verify(hash, uri))
        assertFalse(songs.copyTo(staging().path, hash, uri))
        assertFalse(songs.remove(uri, hash))
        assertThrows(IllegalArgumentException::class.java) { songs.ensure(original.path, hash) }
        val image = store.rows.values.single()
        assertEquals("Download/小鲸鱼图片库/", image.values.getAsString(Col.RELATIVE_PATH))
        image.file.writeBytes(png + byteArrayOf(1))
        assertFalse(images.remove(uri, hash))
        assertTrue(image.file.exists())
        image.file.writeBytes(png)
        assertTrue(images.remove(uri, hash))
        assertTrue(store.rows.isEmpty())
        assertArrayEquals(png, original.readBytes())
    }

    @Test fun manualImageRepairRestoresExternalDeletionAndPreservesEdits() {
        val original = imageOriginal()
        val hash = original.nameWithoutExtension
        val old = images.ensure(original.path, hash)
        assertTrue(store.rows.remove(Uri.parse(old))?.file?.delete() == true)
        val restored = images.repair(original.path, hash, old)
        val uri = restored.getValue("uri") as String
        assertEquals(true, restored["created"])
        assertNotEquals(old, uri)
        assertArrayEquals(original.readBytes(), store.rows.values.single().file.readBytes())
        val edited = store.rows.values.single().file
        val custom = original.readBytes() + byteArrayOf(1)
        edited.writeBytes(custom)
        val replacement = images.repair(original.path, hash, uri)
        val fresh = replacement.getValue("uri") as String
        assertEquals(true, replacement["created"])
        assertNotEquals(uri, fresh)
        assertEquals(mapOf("uri" to fresh, "created" to false), images.repair(original.path, hash, uri))
        assertEquals(2, store.rows.size)
        assertTrue(images.remove(fresh, hash))
        assertArrayEquals(custom, edited.readBytes())
    }

    @Test fun staleMediaStoreRowAfterExternalDeletionIsRepairedOnlyOnce() {
        val original = imageOriginal()
        val hash = original.nameWithoutExtension
        val old = images.ensure(original.path, hash)
        val missing = store.rows.getValue(Uri.parse(old)).file
        assertTrue(missing.delete())
        assertFalse(images.verify(hash, old))
        val restored = images.repair(original.path, hash, old)
        val fresh = restored.getValue("uri") as String
        assertEquals(true, restored["created"])
        assertNotEquals(old, fresh)
        assertArrayEquals(original.readBytes(), store.rows.getValue(Uri.parse(fresh)).file.readBytes())
        // Even a retry with pre-repair metadata must reuse the verified copy.
        assertTrue(images.verify(hash, old))
        for (preferred in listOf(old, fresh, null)) {
            assertEquals(mapOf("uri" to fresh, "created" to false), images.repair(original.path, hash, preferred))
        }
        assertFalse(missing.exists())
        assertEquals(1, store.rows.values.count { it.file.exists() })
    }

    @Test fun unreadableImageIsNotTreatedAsMissing() {
        val original = imageOriginal()
        val hash = original.nameWithoutExtension
        val uri = images.ensure(original.path, hash)
        for ((error, code) in listOf(
            SecurityException("Read permission revoked") to "image_library_access",
            FileNotFoundException("open failed: EACCES (Permission denied)") to "image_library_access",
            FileNotFoundException() to "image_library_unreadable",
            IOException("Temporary provider failure") to "image_library_unreadable",
        )) {
            store.readErrors[Uri.parse(uri)] = error
            val problem = assertThrows(GeneratedImageLibrary.RepairProblem::class.java) {
                images.repair(original.path, hash, uri)
            }
            assertEquals(code, problem.code)
            assertEquals(1, store.rows.size)
        }
        store.readErrors.clear()
        assertEquals(mapOf("uri" to uri, "created" to false), images.repair(original.path, hash, uri))
    }

    @Test fun failedRepairRollsBackPendingRowsAndCanRetryFromOriginal() {
        val original = imageOriginal()
        val bytes = original.readBytes()
        val hash = original.nameWithoutExtension
        fun expectFailure(code: String) {
            val problem = assertThrows(GeneratedImageLibrary.RepairProblem::class.java) {
                images.repair(original.path, hash, null)
            }
            assertEquals(code, problem.code)
            assertTrue(store.rows.isEmpty())
        }
        original.appendBytes(byteArrayOf(1))
        expectFailure("image_library_source")
        original.writeBytes(bytes)
        store.failWrite = true
        expectFailure("image_library_write")
        store.failWrite = false
        assertArrayEquals(bytes, original.readBytes())
        assertEquals(true, images.repair(original.path, hash, null)["created"])
        assertArrayEquals(bytes, store.rows.values.single().file.readBytes())
    }

    @Test fun missingRowCannotHideAnUnreadableOrVerifiedSibling() {
        val original = imageOriginal()
        val hash = original.nameWithoutExtension
        val old = images.ensure(original.path, hash)
        val first = store.rows.getValue(Uri.parse(old)).file
        first.appendBytes(byteArrayOf(1))
        val other = images.repair(original.path, hash, old).getValue("uri") as String
        assertNotEquals(old, other)
        assertTrue(first.delete())
        store.readErrors[Uri.parse(other)] = SecurityException("Read permission revoked")
        assertThrows(IllegalStateException::class.java) { images.repair(original.path, hash, old) }
        store.readErrors.clear()
        assertEquals(mapOf("uri" to other, "created" to false), images.repair(original.path, hash, old))
        assertEquals(1, store.rows.values.count { it.file.exists() })
    }

    @Test fun songBridgeHasNoDeleteOperationEvenOnTheForegroundEngine() {
        for (foreground in listOf(false, true)) {
            assertFalse(DownloadLibrary.SONGS.accepts("remove", foreground))
            assertEquals(foreground, DownloadLibrary.SONGS.accepts("verify", foreground))
            assertFalse(DownloadLibrary.SONGS.accepts("repair", foreground))
            assertTrue(DownloadLibrary.SONGS.accepts("copyTo", foreground))
            assertTrue(DownloadLibrary.SONGS.accepts("ensure", foreground))
            assertEquals(foreground, DownloadLibrary.IMAGES.accepts("remove", foreground))
            assertEquals(foreground, DownloadLibrary.IMAGES.accepts("repair", foreground))
            assertEquals(foreground, DownloadLibrary.IMAGES.accepts("copyTo", foreground))
            assertTrue(DownloadLibrary.IMAGES.accepts("verify", foreground))
        }
        assertNotEquals(DownloadLibrary.IMAGES.picker, DownloadLibrary.SONGS.picker)
        assertNotEquals(DownloadLibrary.IMAGES.preferences, DownloadLibrary.SONGS.preferences)
    }

    @Test fun retiredUploadCleanupIsLocalAndLeavesOtherSettingsAndRecordingsAlone() {
        val token = File(context.noBackupFilesDir, "song_backup_token")
        token.writeBytes(byteArrayOf(1, 2, 3))
        val library = context.getSharedPreferences("song_library_v1", Context.MODE_PRIVATE)
        library.edit().putString("readOnlyTree", "test-directory").commit()
        context.getSharedPreferences("song_backup_policy", Context.MODE_PRIVATE)
            .edit().putBoolean("auto", true).commit()
        val wave = bytes(envelope = false)
        file.writeBytes(wave)
        val removed = mutableListOf<String>()
        repeat(2) { RetiredSongUpload.clearLocalSettings(context) { removed.add(it) } }
        assertEquals(listOf("little_whale.song_backup.v1"), removed)
        assertFalse(token.exists())
        assertFalse(context.getSharedPreferences("song_backup_policy", Context.MODE_PRIVATE)
            .contains("auto"))
        assertEquals("test-directory", library.getString("readOnlyTree", null))
        assertArrayEquals(wave, file.readBytes())
    }

    @Test fun deterministicMatchingRequiresAnExactHashAndOneSafeFilename() {
        val hash = "a".repeat(64)
        for (title in listOf(null, "../../", "内涵 / 歌名", "鲸".repeat(300), "b".repeat(200))) {
            val name = SongLibraryFiles.displayName(hash, suffix, title)
            assertTrue(SongLibraryFiles.matchesName(name, hash))
            assertTrue(SongLibraryFiles.matchesName(name.removeSuffix(".wav") + " (1).wav", hash))
            assertFalse(SongLibraryFiles.matchesName(name, "b".repeat(64)))
            assertFalse(SongLibraryFiles.matchesName("../$name", hash))
            assertTrue(name.toByteArray().size < 255)
        }
    }
}
