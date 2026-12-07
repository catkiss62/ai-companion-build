package com.aicompanion.localfirst.singing

import androidx.media3.common.C
import androidx.media3.common.audio.AudioProcessor
import androidx.media3.common.audio.SonicAudioProcessor
import androidx.media3.common.util.UnstableApi
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs
import kotlin.math.pow
import kotlin.math.roundToInt

/** Stereo backing follows the new vocal key at the original tempo. */
@UnstableApi
internal fun shiftSongBacking(input: SongPcm, output: SongPcm, semitones: Int, progress: (Float) -> Unit) {
    require(input.channels == 2 && output.channels == 2 && output.frames == 0 && semitones in -8..8)
    val frames = input.frames
    val block = 4096
    val left = FloatArray(block)
    val right = FloatArray(block)
    val bytes = ByteBuffer.allocateDirect(block * 4).order(ByteOrder.nativeOrder())
    val sonic = SonicAudioProcessor()
    var produced = 0
    fun drain() {
        val data = sonic.output.order(ByteOrder.nativeOrder())
        require(data.remaining() % 4 == 0)
        while (data.hasRemaining()) {
            val count = minOf(block, data.remaining() / 4)
            for (i in 0 until count) {
                left[i] = data.short / 32768f
                right[i] = data.short / 32768f
            }
            val keep = minOf(count, (frames - produced).coerceAtLeast(0))
            if (keep > 0) output.append(left, right, keep)
            produced += count
        }
    }
    try {
        sonic.setSpeed(1f)
        sonic.setPitch(2.0.pow(semitones / 12.0).toFloat())
        sonic.configure(AudioProcessor.AudioFormat(SONG_RATE, 2, C.ENCODING_PCM_16BIT))
        sonic.flush()
        for (start in 0 until frames step block) {
            val count = minOf(block, frames - start)
            input.read(start, left, right, 0, count)
            bytes.clear()
            for (i in 0 until count) {
                bytes.putShort((left[i].coerceIn(-1f, 1f) * 32767).roundToInt().toShort())
                bytes.putShort((right[i].coerceIn(-1f, 1f) * 32767).roundToInt().toShort())
            }
            bytes.flip()
            while (bytes.hasRemaining()) {
                val before = bytes.position()
                sonic.queueInput(bytes)
                drain()
                check(bytes.position() > before)
            }
            progress((start + count).toFloat() / frames)
        }
        sonic.queueEndOfStream()
        while (!sonic.isEnded) {
            val before = produced
            drain()
            check(sonic.isEnded || produced > before)
        }
        require(produced > 0 && abs(frames - produced) <= SONG_RATE / 10) { "变调伴奏时间轴未对齐" }
        left.fill(0f)
        right.fill(0f)
        while (output.frames < frames) output.append(left, right, minOf(block, frames - output.frames))
    } finally {
        sonic.reset()
    }
}
