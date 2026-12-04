package com.aicompanion.localfirst

import android.content.Context
import android.media.AudioAttributes
import android.media.MediaPlayer
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File

/** Playback is scoped to the open recording dialog, independently of the renderer. */
internal class SingingPlayback(context: Context, messenger: BinaryMessenger) {
    private val folder = File(context.filesDir, "singing/songs").canonicalFile
    private val channel = MethodChannel(messenger, "ai_companion/singing_playback")
    private var player: MediaPlayer? = null
    private var owner: String? = null
    private var ready = false
    private var playWhenReady = false
    private var pendingOpen: MethodChannel.Result? = null

    init {
        channel.setMethodCallHandler { call, result ->
            try {
                val token = call.argument<String>("session").orEmpty()
                require(token.isNotBlank()) { "缺少播放器标识" }
                if (call.method == "open") {
                    val file = File(call.argument<String>("path").orEmpty()).canonicalFile
                    require(file.parentFile == folder && file.extension == "wav" && file.isFile) {
                        "此录音已移除或无法读取"
                    }
                    close()
                    owner = token
                    playWhenReady = CompanionRuntimeState.isAppVisible()
                    val next = MediaPlayer()
                    player = next
                    next.setAudioAttributes(AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
                    next.setOnErrorListener { _, _, _ ->
                        if (player === next) {
                            pendingOpen?.error("playback", "无法播放此录音", null)
                            pendingOpen = null
                            close()
                        }
                        true
                    }
                    next.setOnPreparedListener {
                        if (player === next) {
                            ready = true
                            if (playWhenReady && CompanionRuntimeState.isAppVisible()) next.start()
                            pendingOpen?.success(snapshot())
                            pendingOpen = null
                        }
                    }
                    next.setDataSource(file.path)
                    pendingOpen = result
                    next.prepareAsync()
                } else if (owner != token) {
                    result.success(null)
                } else {
                    val current = player
                    when (call.method) {
                        "play" -> {
                            playWhenReady = CompanionRuntimeState.isAppVisible()
                            if (ready && playWhenReady) current?.start()
                        }
                        "pause" -> pause()
                        "seek" -> if (ready && current != null) {
                            val millis = call.argument<Number>("position")?.toInt() ?: 0
                            current.seekTo(millis.coerceIn(0, current.duration.coerceAtLeast(0)))
                        }
                        "close" -> close()
                        "state" -> Unit
                        else -> { result.notImplemented(); return@setMethodCallHandler }
                    }
                    result.success(snapshot())
                }
            } catch (e: Exception) {
                if (pendingOpen === result) pendingOpen = null
                close()
                result.error("playback", e.localizedMessage ?: "无法播放此录音", null)
            }
        }
    }

    private fun snapshot(): Map<String, Any>? {
        val current = player ?: return null
        if (!ready) return null
        return mapOf("playing" to current.isPlaying, "position" to current.currentPosition,
            "duration" to current.duration)
    }

    fun pause() {
        playWhenReady = false
        val current = player
        if (ready && current != null && current.isPlaying) current.pause()
    }

    private fun close() {
        val current = player
        player = null
        owner = null
        ready = false
        playWhenReady = false
        pendingOpen?.success(null)
        pendingOpen = null
        current?.release()
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        close()
    }
}
