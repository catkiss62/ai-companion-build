package com.aicompanion.localfirst

import android.media.AudioTrack
import android.os.Handler
import android.os.Looper
import com.catkiss.senlive2dcompanion.CaicaiRuntime
import com.catkiss.senlive2dcompanion.DeepseekAudioMouth
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.sqrt

/** Envelope indexed by the actual AudioTrack playback head, including speed changes.
 * No second player, resampling, or changes to the PCM sent to the speaker. */
internal class CaicaiPcmLipSync(private val audition: Int = 0, private val valid: () -> Boolean = { true }) {
    private data class Block(val start: Long, val end: Long, val value: Float,
        val shape: DeepseekAudioMouth.Shape)
    private val mouthAnalysis = DeepseekAudioMouth()
    private val blocks = ArrayDeque<Block>()
    private val handler = Handler(Looper.getMainLooper())
    @Volatile private var stopped = false
    private var target: AudioTrack? = null
    private val tick = object : Runnable {
        override fun run() {
            if (stopped || !valid()) return
            val track = target ?: return
            val playing = runCatching { track.playState == AudioTrack.PLAYSTATE_PLAYING }.getOrDefault(false)
            val head = runCatching { track.playbackHeadPosition.toLong() and 0xffff_ffffL }.getOrDefault(0L)
            val block = synchronized(blocks) {
                while (blocks.isNotEmpty() && blocks.first().end <= head) blocks.removeFirst()
                blocks.firstOrNull()?.takeIf { head >= it.start && playing }
            }
            CaicaiRuntime.speechPlayback(playing, audition)
            val shape = block?.shape ?: DeepseekAudioMouth.NEUTRAL
            CaicaiRuntime.speechAmplitude(block?.value ?: 0f, shape.width, shape.opening)
            handler.postDelayed(this, 40L)
        }
    }
    fun append(bytes: ByteArray, offset: Int, count: Int, sampleRate: Int, channels: Int, bits: Int, format: Int, startFrame: Long) {
        if (stopped) return
        val bytesPerSample = bits / 8
        if (!(format == 1 && bits == 16 || format == 3 && bits == 32)) return
        val frameBytes = channels * bytesPerSample
        val step = (sampleRate / 25).coerceAtLeast(1)
        val frames = count / frameBytes
        val pcm = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
        val pending = ArrayList<Block>()
        var frame = 0
        while (frame < frames) {
            val end = (frame + step).coerceAtMost(frames)
            var sum = 0.0
            var n = 0
            // Sample every fourth PCM frame; envelope analysis is display-only.
            var at = frame
            while (at < end) {
                val index = offset + at * frameBytes
                val value = if (format == 3) pcm.getFloat(index).toDouble() else pcm.getShort(index) / 32768.0
                if (value.isFinite()) { sum += value * value; n++ }
                at += 4
            }
            val rms = if (n == 0) 0f else sqrt(sum / n).toFloat()
            val shape = mouthAnalysis.analyze(bytes, offset + frame * frameBytes, end - frame,
                sampleRate, channels, bits, format)
            pending.add(Block(startFrame + frame, startFrame + end,
                (rms * 6f).coerceIn(0f, 1f), shape))
            frame = end
        }
        synchronized(blocks) { blocks.addAll(pending) }
    }
    fun start(track: AudioTrack) {
        // Playback can begin before the renderer attaches (or while another
        // page owns the screen). Keep the actual track/envelope alive so a
        // later view immediately receives the current mouth ownership.
        if (stopped) return
        target = track
        handler.post(tick)
    }
    fun stop() {
        stopped = true
        handler.removeCallbacks(tick)
        synchronized(blocks) { blocks.clear() }
        handler.post { if (valid()) { CaicaiRuntime.speechPlayback(false); CaicaiRuntime.speechAmplitude(0f) } }
    }
}
