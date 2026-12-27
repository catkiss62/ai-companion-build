package com.aicompanion.localfirst

import android.Manifest
import android.content.ContentValues
import android.content.Context
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import java.io.File

internal object GalleryImageWriter {
    fun needsWritePermission(context: Context): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.Q &&
            context.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) !=
                PackageManager.PERMISSION_GRANTED

    /** Pre-Q MediaStore does not support RELATIVE_PATH or IS_PENDING. Publish
     * only after copying the entire original into a new, exclusively owned file. */
    @Suppress("DEPRECATION")
    fun saveLegacy(
        source: File,
        stem: String,
        extension: String,
        mimeType: String,
        pictures: File,
        publish: (ContentValues) -> Uri?,
    ): Uri {
        val size = source.length()
        require(size > 0 && source.isFile) { "image_source_missing" }
        val directory = File(pictures, "AI Companion")
        check(directory.mkdirs() || directory.isDirectory) { "pictures_unavailable" }
        val prefix = stem.trimStart('.', ' ').take(64).ifBlank { "Image" }.padEnd(3, '_')
        val target = File.createTempFile("${prefix}_", extension, directory)
        try {
            source.inputStream().use { input ->
                target.outputStream().use { output ->
                    check(input.copyTo(output) == size) { "image_copy_incomplete" }
                }
            }
            val values = ContentValues().apply {
                put(MediaStore.Images.Media.DISPLAY_NAME, target.name)
                put(MediaStore.Images.Media.MIME_TYPE, mimeType)
                put(MediaStore.Images.Media.DATA, target.absolutePath)
                put(MediaStore.Images.Media.SIZE, size)
            }
            return requireNotNull(publish(values)) { "mediastore_insert_failed" }
        } catch (error: Throwable) {
            target.delete()
            throw error
        }
    }
}
