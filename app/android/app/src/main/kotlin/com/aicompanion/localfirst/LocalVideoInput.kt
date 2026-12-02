package com.aicompanion.localfirst

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.media.MediaExtractor
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.provider.OpenableColumns
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executor

/** Only the selected document is readable. Originals are never modified. */
internal class LocalVideoInput(private val context: Context, private val uri: Uri?, private val dir: File) {
    fun open(reader: MediaMetadataRetriever) {
        if (uri == null) reader.setDataSource(File(dir, "video").path) else reader.setDataSource(context, uri)
    }

    fun open(reader: MediaExtractor) {
        if (uri != null) reader.setDataSource(context, uri, null)
        else reader.setDataSource(File(dir, "audio").takeIf { it.exists() }?.path ?: File(dir, "video").path)
    }

    companion object {
        fun uri(value: String): Uri = Uri.parse(value).also { require(it.scheme == "content") }
    }
}

internal class LocalVideoPicker(private val activity: Activity, private val worker: Executor) {
    private var pending: MethodChannel.Result? = null
    private var draft: File? = null
    private val resolver get() = activity.contentResolver
    private val flag = Intent.FLAG_GRANT_READ_URI_PERMISSION

    fun pick(dir: File, result: MethodChannel.Result) {
        if (pending != null) { result.error("picker", "相册已经打开", null); return }
        pending = result
        draft = dir
        val documents = Intent(Intent.ACTION_OPEN_DOCUMENT).setType("video/*")
            .addCategory(Intent.CATEGORY_OPENABLE).addFlags(flag or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
        try {
            if (android.os.Build.VERSION.SDK_INT >= 33) {
                try {
                    activity.startActivityForResult(Intent(android.provider.MediaStore.ACTION_PICK_IMAGES).setType("video/*"),5341)
                    return
                } catch (_: android.content.ActivityNotFoundException) { /* Use the system document picker below. */ }
            }
            activity.startActivityForResult(documents,5341)
        } catch (_: Exception) { pending = null; result.error("picker", "无法打开系统视频选择器", null) }
    }

    fun onResult(code: Int, status: Int, intent: Intent?): Boolean {
        if (code != 5341) return false
        val result = pending ?: return true
        pending = null
        val dir = requireNotNull(draft)
        draft = null
        val uri = intent?.data
        if (status != Activity.RESULT_OK || uri == null) { result.success(null); return true }
        worker.execute {
            try {
                require(uri.scheme == "content")
                var name = ""
                var size: Long? = null
                resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null,null,null)?.use {
                    if (it.moveToFirst()) { name = it.getString(0).orEmpty(); if (!it.isNull(1)) size = it.getLong(1) }
                }
                val duration = runCatching {
                    resolver.openFileDescriptor(uri, "r")!!.use { android.system.Os.lseek(it.fileDescriptor, 0, android.system.OsConstants.SEEK_CUR) }
                    SharedVideoFrames.duration(LocalVideoInput(activity, uri, dir)).also { retain(uri, dir) }
                }.getOrNull()
                val data = mapOf("uri" to uri.toString(), "filename" to name.substringAfterLast('/'), "bytes" to size, "duration" to duration)
                activity.runOnUiThread { result.success(data) }
            } catch (_: Exception) { activity.runOnUiThread { result.error("local", "无法读取所选视频，请重新选择", null) } }
        }
        return true
    }

    fun copy(uri: Uri, dir: File, size: Long?): Long {
        dir.mkdirs()
        if (size != null && size > dir.usableSpace) throw VideoStorageFull()
        val temp = File(dir, "local.part")
        val dest = File(dir, "video")
        try {
            val count = resolver.openInputStream(uri)!!.use { input -> temp.outputStream().use { out -> input.copyTo(out) } }
            check(size == null || size < 0 || count == size) { "原视频读取不完整" }
            check(temp.renameTo(dest)) { "临时视频未能保存" }
            return SharedVideoFrames.duration(LocalVideoInput(activity, null, dir))
        } catch (e: Exception) { dest.delete(); throw e }
        finally { temp.delete() }
    }

    fun retain(uri: Uri, dir: File) {
        if (resolver.persistedUriPermissions.any { it.uri == uri && it.isReadPermission }) {
            // Several drafts may refer to the same photo-picker grant. Only release our own grants.
            if (otherOwner(dir, uri.toString())) {
                dir.mkdirs()
                File(dir,"local-grant").writeText(uri.toString())
            }
            return
        }
        dir.mkdirs()
        val marker = File(dir, "local-grant")
        marker.writeText(uri.toString())
        try { resolver.takePersistableUriPermission(uri, flag) }
        catch (e: SecurityException) { marker.delete(); throw IllegalStateException("视频访问授权已失效，请重新选择原视频",e) }
    }

    private fun otherOwner(dir: File, value: String) = dir.parentFile?.listFiles()?.any { other ->
        other != dir && runCatching { File(other,"local-grant").readText() == value }.getOrDefault(false)
    } == true

    fun clear(dir: File): Boolean {
        val marker = File(dir, "local-grant")
        if (marker.exists()) runCatching {
            val value = marker.readText()
            if (!otherOwner(dir,value)) resolver.releasePersistableUriPermission(LocalVideoInput.uri(value), flag)
        }
        return !dir.exists() || dir.deleteRecursively()
    }
}
