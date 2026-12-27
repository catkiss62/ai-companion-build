package com.aicompanion.localfirst

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/** Background generation shares the serial publisher. It has no picker or
 * deletion capability. No storage access is performed when binding the engine. */
internal class GeneratedImageLibraryBridge(
    context: Context,
    messenger: BinaryMessenger,
    private val activity: Activity? = null,
    private val kind: DownloadLibrary = DownloadLibrary.IMAGES,
) {
    private val songs = kind == DownloadLibrary.SONGS
    private val channel = MethodChannel(messenger, kind.channel)
    private val main = Handler(Looper.getMainLooper())
    private val app = context.applicationContext
    private var picker: MethodChannel.Result? = null
    @Volatile private var disposed = false

    init {
        channel.setMethodCallHandler { call, result ->
            if (call.method == "supported") {
                result.success(Build.VERSION.SDK_INT >= 29)
            } else if (Build.VERSION.SDK_INT < 29) {
                result.error("unsupported", if (songs) "本地歌曲库需要 Android 10 或更高版本" else "本地图片库需要 Android 10 或更高版本", null)
            } else if (call.method == "pickDirectory" && activity != null) {
                if (picker != null) {
                    result.success(false)
                } else {
                    picker = result
                    try {
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
                            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
                        activity.startActivityForResult(intent, kind.picker)
                    } catch (_: Exception) {
                        picker = null
                        result.error("picker_unavailable", "系统无法打开目录选择器", null)
                    }
                }
            } else if (kind.accepts(call.method, activity != null)) {
                val includeTitle = songs
                submit(result) {
                    val hash = call.argument<String>("sha256").orEmpty()
                    val path = call.argument<String>("path").orEmpty()
                    val uri = call.argument<String>("uri")
                    when (call.method) {
                        "ensure" -> ensure(path, hash, if (includeTitle) call.argument<String>("title") else null)
                        "repair" -> repair(path, hash, uri)
                        "verify" -> verify(hash, uri)
                        "copyTo" -> copyTo(path, hash, uri)
                        "remove" -> remove(uri.orEmpty(), hash)
                        else -> error("Invalid operation")
                    }
                }
            } else {
                result.notImplemented()
            }
        }
    }

    private fun submit(result: MethodChannel.Result, action: GeneratedImageLibrary.() -> Any) {
        val worker = if (songs) songSerial else serial
        worker.execute {
            if (disposed) return@execute
            try {
                val value = GeneratedImageLibrary(app, kind).action()
                main.post { if (!disposed) result.success(value) }
            } catch (e: Exception) {
                val imageCode = (e as? GeneratedImageLibrary.RepairProblem)?.code ?: "image_library"
                main.post {
                    if (!disposed) {
                        if (songs) result.error("song_library", "歌曲库操作未完成，请检查空间与目录权限", null)
                        else result.error(imageCode, "图片库操作未完成，请检查空间与目录权限", null)
                    }
                }
            }
        }
    }

    fun onActivityResult(code: Int, resultCode: Int, data: Intent?): Boolean {
        if (code != kind.picker) return false
        val result = picker ?: return true
        picker = null
        val tree = data?.data
        if (resultCode != Activity.RESULT_OK || tree == null) {
            result.success(false)
        } else {
            submit(result) { allowRead(tree) }
        }
        return true
    }

    fun dispose() {
        disposed = true
        picker = null
        channel.setMethodCallHandler(null)
    }

    private companion object {
        val songSerial = Executors.newSingleThreadExecutor()
        val serial = Executors.newSingleThreadExecutor()
    }
}
