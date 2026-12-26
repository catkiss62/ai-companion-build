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
) {
    private val channel = MethodChannel(messenger, "ai_companion/generated_library")
    private val main = Handler(Looper.getMainLooper())
    private val app = context.applicationContext
    private var picker: MethodChannel.Result? = null
    @Volatile private var disposed = false

    init {
        channel.setMethodCallHandler { call, result ->
            if (call.method == "supported") {
                result.success(Build.VERSION.SDK_INT >= 29)
            } else if (Build.VERSION.SDK_INT < 29) {
                result.error("unsupported", "本地图片库需要 Android 10 或更高版本", null)
            } else if (call.method == "pickDirectory" && activity != null) {
                if (picker != null) {
                    result.success(false)
                } else {
                    picker = result
                    try {
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
                            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
                        activity.startActivityForResult(intent, PICK_TREE)
                    } catch (_: Exception) {
                        picker = null
                        result.error("picker_unavailable", "系统无法打开目录选择器", null)
                    }
                }
            } else if (call.method == "ensure" || call.method == "verify" ||
                (activity != null && (call.method == "copyTo" || call.method == "remove"))
            ) {
                submit(result) {
                    val hash = call.argument<String>("sha256").orEmpty()
                    val path = call.argument<String>("path").orEmpty()
                    val uri = call.argument<String>("uri")
                    when (call.method) {
                        "ensure" -> ensure(path, hash)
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
        serial.execute {
            if (disposed) return@execute
            try {
                val value = GeneratedImageLibrary(app).action()
                main.post { if (!disposed) result.success(value) }
            } catch (_: Exception) {
                main.post {
                    if (!disposed) result.error("image_library", "图片库操作未完成，请检查空间与目录权限", null)
                }
            }
        }
    }

    fun onActivityResult(code: Int, resultCode: Int, data: Intent?): Boolean {
        if (code != PICK_TREE) return false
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
        const val PICK_TREE = 0xF21B
        val serial = Executors.newSingleThreadExecutor()
    }
}
