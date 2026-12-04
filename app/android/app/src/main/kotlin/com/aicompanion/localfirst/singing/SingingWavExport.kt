package com.aicompanion.localfirst.singing

import android.app.Activity
import android.content.Intent
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executor

internal class SingingWavExport(private val activity: Activity, private val io: Executor) {
    private data class Pending(val source: File, val reply: MethodChannel.Result)
    private val songs = File(activity.filesDir, "singing/songs").canonicalFile
    private var pending: Pending? = null
    val busy get() = pending != null

    private fun recording(path: String): File {
        val file = File(path).canonicalFile
        require(file.parentFile == songs && file.extension == "wav" && file.isFile && file.length() > 44) {
            "本机找不到这首歌的完整录音"
        }
        return file
    }

    fun start(path: String, title: String, result: MethodChannel.Result) {
        check(!busy) { "已有录音正在保存" }
        val source = recording(path)
        val name = title.replace(Regex("""[\p{Cntrl}/\\:*?"<>|]"""), "_")
            .trim().take(64).trimEnd('.', ' ').ifBlank { "小鲸鱼的歌" }
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "audio/wav"
            putExtra(Intent.EXTRA_TITLE, "$name.wav")
        }
        pending = Pending(source, result)
        try {
            activity.startActivityForResult(intent, SAVE_WAV)
        } catch (e: Exception) {
            pending = null
            result.error("singing_export_picker", "无法打开系统保存位置", null)
        }
    }

    fun handleResult(code: Int, status: Int, data: Intent?): Boolean {
        if (code != SAVE_WAV) return false
        val export = pending ?: return true
        val uri = data?.data
        if (status != Activity.RESULT_OK || uri == null) {
            pending = null
            export.reply.success(false)
            return true
        }
        io.execute {
            val write = runCatching {
                recording(export.source.path).inputStream().use { input ->
                    val length = input.channel.size()
                    activity.contentResolver.openOutputStream(uri, "wt").use { dest ->
                        val copied = input.copyTo(requireNotNull(dest), 64 * 1024)
                        check(copied == length) { "录音保存不完整" }
                    }
                }
            }
            activity.runOnUiThread {
                if (pending === export) {
                    pending = null
                    if (write.isSuccess) export.reply.success(true)
                    else export.reply.error("singing_export", "保存失败，请检查录音和所选位置后重试", null)
                }
            }
        }
        return true
    }

    fun dispose() {
        pending?.reply?.success(false)
        pending = null
    }

    private companion object { const val SAVE_WAV = 37813 }
}
