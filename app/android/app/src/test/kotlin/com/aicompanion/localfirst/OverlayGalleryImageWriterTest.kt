package com.aicompanion.localfirst

import android.Manifest
import android.net.Uri
import android.provider.MediaStore
import java.io.File
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [28])
class OverlayGalleryImageWriterTest {
    @get:Rule val files = TemporaryFolder()

    @Test fun onlyLegacyDevicesNeedAccessToWritePictures() {
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).denyPermissions(Manifest.permission.WRITE_EXTERNAL_STORAGE)
        assertTrue(GalleryImageWriter.needsWritePermission(app))
        shadowOf(app).grantPermissions(Manifest.permission.WRITE_EXTERNAL_STORAGE)
        assertFalse(GalleryImageWriter.needsWritePermission(app))
    }

    @Test @Config(sdk = [35])
    fun scopedStorageDoesNotAskForLegacyAccess() {
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).denyPermissions(Manifest.permission.WRITE_EXTERNAL_STORAGE)
        assertFalse(GalleryImageWriter.needsWritePermission(app))
    }

    @Suppress("DEPRECATION")
    @Test fun duplicateSavesPublishDistinctCompleteOriginals() {
        val pictures = files.newFolder("Pictures")
        val original = files.newFile("original")
        val paths = mutableSetOf<String>()
        for (id in 1..2) {
            val bytes = byteArrayOf(0, 1, 2, id.toByte())
            original.writeBytes(bytes)
            val uri = Uri.parse("content://media/external/images/media/$id")
            val result = GalleryImageWriter.saveLegacy(original, "海", ".png", "image/png", pictures) {
                val file = File(it.getAsString(MediaStore.Images.Media.DATA))
                assertEquals(File(pictures, "AI Companion"), file.parentFile)
                assertEquals(file.name, it.getAsString(MediaStore.Images.Media.DISPLAY_NAME))
                assertEquals("image/png", it.getAsString(MediaStore.Images.Media.MIME_TYPE))
                assertTrue(file.name.endsWith(".png"))
                assertTrue(paths.add(file.path))
                assertArrayEquals(bytes, file.readBytes())
                uri
            }
            assertEquals(uri, result)
        }
        assertEquals(2, paths.size)
        assertArrayEquals(byteArrayOf(0, 1, 2, 1), File(paths.first()).readBytes())
    }

    @Test fun refusedOrFailedPublicationRemovesOnlyTheNewFile() {
        val pictures = files.newFolder("Pictures")
        val original = files.newFile("original").apply { writeText("bytes") }
        val directory = File(pictures, "AI Companion").apply { mkdir() }
        val other = File(directory, "example.png").apply { writeText("other") }
        for (throwOnPublish in listOf(false, true)) {
            var attempted = false
            val result = runCatching {
                GalleryImageWriter.saveLegacy(original, "example", ".png", "image/png", pictures) {
                    attempted = true
                    if (throwOnPublish) throw SecurityException("denied")
                    null
                }
            }
            assertTrue(attempted && result.isFailure)
            assertEquals(listOf(other), directory.listFiles()?.toList())
            assertEquals("other", other.readText())
            assertEquals("bytes", original.readText())
        }
    }
}
