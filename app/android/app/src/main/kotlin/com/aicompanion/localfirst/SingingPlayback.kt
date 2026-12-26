package com.aicompanion.localfirst

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaDataSource
import android.os.Handler
import android.os.Looper
import com.aicompanion.localfirst.singing.SingingPerformance
import com.catkiss.senlive2dcompanion.DeepseekNewDance
import android.media.MediaPlayer
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File

/** Playback is scoped to the open recording dialog, independently of the renderer. */
internal class SingingPlayback(context: Context, messenger: BinaryMessenger) {
    private val appContext = context.applicationContext
    private val folder = File(context.filesDir, "singing/songs").canonicalFile
    private val channel = MethodChannel(messenger, "ai_companion/singing_playback")
    private var player: MediaPlayer? = null
    private var owner: String? = null
    private var ready = false
    private var playWhenReady = false
    private var pendingOpen: MethodChannel.Result? = null

    // Album music is ephemeral. Never turn an album URL or a caller-supplied
    // path into a MediaPlayer data source, or mix it into local recordings.
    private class AlbumAudio(private val bytes: ByteArray) : MediaDataSource() {
        override fun getSize() = bytes.size.toLong()
        override fun close() = Unit
        override fun readAt(position: Long, buffer: ByteArray, offset: Int, size: Int): Int {
            if (size == 0) return 0
            if (position < 0 || position >= bytes.size) return -1
            val start = position.toInt()
            val count = minOf(size, bytes.size - start)
            bytes.copyInto(buffer, offset, start, start + count)
            return count
        }
    }

    private val handler = Handler(Looper.getMainLooper())
    private val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private var album = false
    private var focused = false
    private val focusListener = AudioManager.OnAudioFocusChangeListener { change ->
        if (change < 0 && album && focused) pause()
    }

    @Suppress("DEPRECATION")
    private fun startAudible(current: MediaPlayer) {
        if (album && !focused) {
            focused = audio.requestAudioFocus(focusListener, AudioManager.STREAM_MUSIC,
                AudioManager.AUDIOFOCUS_GAIN_TRANSIENT) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
            if (!focused) return
        }
        if (!album) {
            // Only yield an active reading, never a QQ export or a newer lease.
            PlaybackSessionRegistry.activeSpeech()?.let {
                NativeTtsEngine.shared(appContext).stopPlayback(it)
            }
        }
        current.start()
    }

    @Suppress("DEPRECATION")
    private fun releaseFocus() {
        if (!focused) return
        focused = false
        audio.abandonAudioFocus(focusListener)
    }

    private var track: SingingPerformance? = null
    private var seeking = false
    private val pulse = Runnable { syncDance() }

    // MediaPlayer only on its owner thread. The renderer interpolates between anchors.
    private fun syncDance() {
        handler.removeCallbacks(pulse)
        if (album) return
        val current = player ?: return
        try {
            if (!ready || seeking || !current.isPlaying || !CompanionRuntimeState.isAppVisible()) {
                DeepseekNewDance.release(current)
                return
            }
            DeepseekNewDance.sync(current, current.currentPosition, current.duration,
                track?.period ?: 0, track?.phase ?: 0, track?.vocal)
            handler.postDelayed(pulse, 80L)
        } catch (_: IllegalStateException) { DeepseekNewDance.release(current) }
    }

    init {
        channel.setMethodCallHandler { call, result ->
            try {
                val token = call.argument<String>("session").orEmpty()
                require(token.isNotBlank()) { "缺少播放器标识" }
                val island = call.method == "openIslandSong"
                if (call.method == "open" || island) {
                    if (island && player != null) {
                        result.error("busy", "正在播放另一首歌", null)
                        return@setMethodCallHandler
                    }
                    val bytes = if (island) call.argument<ByteArray>("bytes") else null
                    val file = if (island) {
                        require(bytes != null && bytes.size in 4..(16 * 1024 * 1024))
                        null
                    } else {
                        val local = File(call.argument<String>("path").orEmpty()).canonicalFile
                        require(local.parentFile == folder && local.extension == "wav" && local.isFile) {
                            "此录音已移除或无法读取"
                        }
                        local
                    }
                    close()
                    album = island
                    owner = token
                    playWhenReady = CompanionRuntimeState.isAppVisible()
                    val next = MediaPlayer()
                    player = next
                    if (file != null) Thread {
                        val parsed = SingingPerformance.read(file)
                        handler.post { if (player === next) track = parsed }
                    }.start()
                    next.setOnSeekCompleteListener {
                        if (player === next) { seeking = false; syncDance() }
                    }
                    next.setOnCompletionListener {
                        if (player === next) {
                            releaseFocus()
                            handler.removeCallbacks(pulse)
                            if (!album) DeepseekNewDance.release(next)
                        }
                    }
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
                            if (playWhenReady && CompanionRuntimeState.isAppVisible()) startAudible(next)
                            syncDance()
                            pendingOpen?.success(snapshot())
                            pendingOpen = null
                        }
                    }
                    if (file != null) next.setDataSource(file.path)
                    else next.setDataSource(AlbumAudio(requireNotNull(bytes)))
                    pendingOpen = result
                    next.prepareAsync()
                } else if (owner != token) {
                    result.success(null)
                } else {
                    val current = player
                    when (call.method) {
                        "play" -> {
                            playWhenReady = CompanionRuntimeState.isAppVisible()
                            if (ready && playWhenReady && current != null) startAudible(current)
                            syncDance()
                        }
                        "pause" -> pause()
                        "seek" -> if (ready && current != null) {
                            val millis = call.argument<Number>("position")?.toInt() ?: 0
                            seeking = true
                            syncDance()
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
        releaseFocus()
        syncDance()
    }

    private fun close() {
        val current = player
        handler.removeCallbacks(pulse)
        if (current != null && !album) DeepseekNewDance.release(current)
        releaseFocus()
        album = false
        track = null
        seeking = false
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
