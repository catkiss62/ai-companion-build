package com.aicompanion.localfirst

import android.content.Context
import android.os.Handler
import android.os.Looper
import com.chaquo.python.Python
import com.chaquo.python.android.AndroidPlatform
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.atomic.AtomicBoolean

internal object ChatMemoryExam {
    private val running = AtomicBoolean(false)

    fun bind(context: Context, messenger: BinaryMessenger) {
        MethodChannel(messenger, "ai_companion/chat_memory_exam").setMethodCallHandler { call, result ->
            if (call.method !in setOf("inputs", "packet", "score", "summary", "bench22")) {
                result.notImplemented()
            } else if (!running.compareAndSet(false, true)) {
                result.error("busy", "原版测试正在运行", null)
            } else {
                val main = Handler(Looper.getMainLooper())
                Thread({
                    try {
                        if (!Python.isStarted()) Python.start(AndroidPlatform(context))
                        val v22 = call.method == "bench22"
                        val folder = if (v22) context.noBackupFilesDir else context.cacheDir
                        val name = if (v22) "chat-memory-bf16944" else "chat-memory-0d8cde3"
                        val archive = File(folder, "$name.zip")
                        if (!archive.exists()) {
                            val temporary = File(folder, "$name.tmp")
                            context.assets.open(if (v22) "chat-memory-v22.zip" else "chat-memory-v1.zip").use { source ->
                                temporary.outputStream().use { source.copyTo(it) }
                            }
                            check(temporary.renameTo(archive))
                        }
                        val payload = call.arguments as? String ?: error("缺少评测参数")
                        val report = Python.getInstance().getModule(if (v22) "chat_exam_v22" else "chat_exam_android")
                            .callAttr("dispatch", archive.path, folder.path, call.method, payload).toString()
                        main.post { result.success(report) }
                    } catch (error: Exception) {
                        main.post { result.error("benchmark_failed", error.message, null) }
                    } finally {
                        running.set(false)
                    }
                }, "chat-memory-exam").start()
            }
        }
    }
}
