package com.catkiss.senlive2dcompanion.smoke

import android.content.Context
import android.graphics.Bitmap
import android.net.Uri
import android.provider.DocumentsContract
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.filters.SdkSuppress
import com.aicompanion.localfirst.DownloadLibrary
import com.aicompanion.localfirst.GeneratedImageLibrary
import java.io.File
import java.security.MessageDigest
import java.util.Random
import java.util.UUID
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@SdkSuppress(minSdkVersion = 29)
class GeneratedImageLibraryTest {
    private val ctx get() = ApplicationProvider.getApplicationContext<Context>()
    private fun library() = GeneratedImageLibrary(ctx)
    private fun digest(file: File) = MessageDigest.getInstance("SHA-256")
        .digest(file.readBytes()).joinToString("") { "%02x".format(it) }

    private fun temporary() = File(ctx.cacheDir, "generated_library/${UUID.randomUUID()}.png")
    private fun picture(): File {
        val source = temporary()
        source.parentFile!!.mkdirs()
        val random = Random()
        val pixels = IntArray(384 * 384) { random.nextInt() or 0xff000000.toInt() }
        val image = Bitmap.createBitmap(pixels, 384, 384, Bitmap.Config.ARGB_8888)
        try {
            source.outputStream().use { check(image.compress(Bitmap.CompressFormat.PNG, 100, it)) }
            check(source.length() > 256 * 1024)
            val target = File(ctx.filesDir, "media_blobs/originals/${digest(source)}.png")
            target.parentFile!!.mkdirs()
            return source.copyTo(target)
        } finally {
            source.delete()
            image.recycle()
        }
    }

    @Test fun publishedFilesAreVerifiedAndNeverOverwritePrivateTargets() {
        val source = picture()
        val hash = digest(source)
        val copy = temporary()
        val uri = library().ensure(source.path, hash)
        try {
            assertEquals(uri, library().ensure(source.path, hash))
            assertTrue(library().verify(hash, uri))
            assertTrue(library().copyTo(copy.path, hash, null))
            assertEquals(hash, digest(copy))
            copy.writeText("preserve this target")
            assertFalse(library().copyTo(copy.path, hash, uri))
            assertEquals("preserve this target", copy.readText())
            assertFalse(library().remove("content://other/1", hash))
            assertTrue(library().remove(uri, hash))
            assertFalse(library().verify(hash, null))
            assertEquals(hash, digest(source))
        } finally {
            source.delete()
            copy.delete()
            ctx.contentResolver.delete(Uri.parse(uri), null, null)
        }
    }

    @Test fun manualRepairReplacesAnExternalDeletionOnlyOnce() {
        val source = picture()
        val hash = digest(source)
        val uri = library().ensure(source.path, hash)
        val resolver = ctx.contentResolver
        try {
            assertEquals(mapOf("uri" to uri, "created" to false), library().repair(source.path, hash, null))
            // Retain the App's registration while deleting the public file.
            assertEquals(1, resolver.delete(Uri.parse(uri), null, null))
            assertFalse(library().verify(hash, uri))
            val result = library().repair(source.path, hash, uri)
            val replacement = result["uri"] as String
            try {
                assertEquals(true, result["created"])
                assertTrue(library().verify(hash, replacement))
                assertEquals(mapOf("uri" to replacement, "created" to false),
                    library().repair(source.path, hash, uri))
                assertTrue(library().remove(replacement, hash))
                assertFalse(library().verify(hash, null))
            } finally {
                resolver.delete(Uri.parse(replacement), null, null)
            }
        } finally {
            source.delete()
            resolver.delete(Uri.parse(uri), null, null)
        }
    }

    @Test fun repairRequiresForegroundAndNeverPublishesOnLostDirectoryAccess() {
        assertTrue(DownloadLibrary.IMAGES.accepts("repair", true))
        assertFalse(DownloadLibrary.IMAGES.accepts("repair", false))
        assertFalse(DownloadLibrary.SONGS.accepts("repair", true))
        val prefs = ctx.getSharedPreferences(DownloadLibrary.IMAGES.preferences, Context.MODE_PRIVATE)
        val previous = prefs.getString("readOnlyTree", null)
        val tree = DocumentsContract.buildTreeDocumentUri("com.android.externalstorage.documents", "primary:Download/小鲸鱼图片库")
        val source = picture()
        val hash = digest(source)
        try {
            // A previously selected tree exists, but no read grant is held.
            check(prefs.edit().putString("readOnlyTree", tree.toString()).commit())
            assertTrue(runCatching { library().repair(source.path, hash, null) }.isFailure)
            assertFalse(library().verify(hash, null))
        } finally {
            prefs.edit().putString("readOnlyTree", previous).commit()
            source.delete()
        }
    }

    @Test fun editedPublicImageIsNeverDeletedOrImported() {
        val source = picture()
        val other = picture()
        val hash = digest(source)
        val copy = temporary()
        val uri = library().ensure(source.path, hash)
        val resolver = ctx.contentResolver
        val edited = Uri.parse(uri)
        try {
            resolver.openOutputStream(edited, "wt")!!.use { it.write(other.readBytes()) }
            assertFalse(library().verify(hash, uri))
            assertFalse(library().copyTo(copy.path, hash, uri))
            assertFalse(copy.exists())
            assertFalse(library().remove(uri, hash))
            val result = library().repair(source.path, hash, uri)
            val replacement = result["uri"] as String
            try {
                assertEquals(true, result["created"])
                assertTrue(uri != replacement)
                assertEquals(replacement, library().ensure(source.path, hash))
                assertEquals(mapOf("uri" to replacement, "created" to false),
                    library().repair(source.path, hash, uri))
                assertFalse(library().remove(uri, hash))
                assertTrue(resolver.openInputStream(edited)!!.use { it.readBytes() }.contentEquals(other.readBytes()))
                assertTrue(library().remove(replacement, hash))
            } finally {
                resolver.delete(Uri.parse(replacement), null, null)
            }
        } finally {
            source.delete()
            other.delete()
            copy.delete()
            resolver.delete(edited, null, null)
        }
    }

    @Test fun albumGifRetainsOriginalBytesAndRejectsWrongDigest() {
        val file = File(ctx.filesDir, "companion_album/originals/${UUID.randomUUID()}.gif")
        file.parentFile!!.mkdirs()
        val copy = temporary()
        try {
            file.writeBytes(android.util.Base64.decode(
                "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==", android.util.Base64.DEFAULT))
            val hash = digest(file)
            assertTrue(runCatching { library().ensure(file.path, "0".repeat(64)) }.isFailure)
            val uri = library().ensure(file.path, hash)
            try {
                assertEquals(uri, library().ensure(file.path, hash))
                assertTrue(library().copyTo(copy.path, hash, uri))
                assertEquals(hash, digest(copy))
                assertTrue(library().remove(uri, hash))
            } finally {
                ctx.contentResolver.delete(Uri.parse(uri), null, null)
            }
        } finally {
            file.delete()
            copy.delete()
        }
    }

    @Test fun rejectOutOfScopeFilePathsAndTreeGrants() {
        val hash = "a".repeat(64)
        val outside = File(ctx.cacheDir, "$hash.png")
        assertTrue(runCatching { library().ensure(outside.path, hash) }.isFailure)
        assertTrue(runCatching { library().repair(outside.path, hash, null) }.isFailure)
        assertTrue(runCatching { library().copyTo(outside.path, hash, null) }.isFailure)
        assertTrue(runCatching { library().copyTo(temporary().path, "../$hash", null) }.isFailure)
        val authority = "com.android.externalstorage.documents"
        assertFalse(library().allowRead(DocumentsContract.buildTreeDocumentUri(authority, "primary:Download")))
        assertFalse(library().allowRead(DocumentsContract.buildTreeDocumentUri(authority, "primary:Download/other")))
        assertFalse(library().allowRead(DocumentsContract.buildTreeDocumentUri("other", "primary:Download/小鲸鱼图片库")))
    }
}
