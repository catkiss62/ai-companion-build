package com.aicompanion.localfirst.singing

import java.io.Closeable
import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.roundToInt
import kotlin.math.sqrt

internal const val SONG_RATE = 44100

/** Private interleaved float PCM on disk. Only a working window lives on the heap. */
internal class SongPcm(file: File, val channels: Int) : Closeable {
    private val stream = RandomAccessFile(file, "rw")
    private var scratch = ByteBuffer.allocate(0).order(ByteOrder.LITTLE_ENDIAN)
    val frames get() = (stream.length() / (4 * channels)).toInt()

    private fun buffer(count: Int): ByteBuffer {
        val bytes = count * 4 * channels
        if (scratch.capacity() < bytes) scratch = ByteBuffer.allocate(bytes).order(ByteOrder.LITTLE_ENDIAN)
        scratch.clear()
        scratch.limit(bytes)
        return scratch
    }

    fun append(left: FloatArray, right: FloatArray? = null, count: Int = left.size) {
        require(right != null || channels == 1)
        val data = buffer(count)
        for (i in 0 until count) {
            data.putFloat(left[i])
            if (channels == 2) data.putFloat(right!![i])
        }
        stream.seek(stream.length())
        stream.write(data.array(), 0, data.position())
    }

    fun read(start: Int, left: FloatArray, right: FloatArray?, offset: Int, count: Int) {
        if (count == 0) return
        val data = buffer(count)
        stream.seek(start.toLong() * channels * 4)
        stream.readFully(data.array(), 0, data.limit())
        for (i in offset until offset + count) {
            left[i] = data.float
            if (channels == 2) {
                val r = data.float
                if (right != null) right[i] = r
            }
        }
    }

    override fun close() = stream.close()
}

/** Linear sample-rate conversion retaining phase and the last frame across MediaCodec buffers. */
internal class StereoResampler(private val rate: Int, private val emit: (Float, Float) -> Unit) {
    private var inputIndex = -1L
    private var next = 0L
    private var lastL = 0f
    private var lastR = 0f

    fun push(l: Float, r: Float) {
        inputIndex++
        val time = inputIndex * SONG_RATE
        while (next <= time) {
            val q = if (inputIndex == 0L) 1f else 1f - (time - next).toFloat() / SONG_RATE
            emit(lastL + (l - lastL) * q, lastR + (r - lastR) * q)
            next += rate
        }
        lastL = l
        lastR = r
    }

    fun finish() {
        while (next < (inputIndex + 1) * SONG_RATE) {
            emit(lastL, lastR)
            next += rate
        }
    }
}

internal class SongLevels {
    private var energy = 0.0
    private var count = 0L
    var peak = 0f
        private set

    fun add(x: Float) {
        require(x.isFinite()) { "歌声模型输出了无效采样" }
        val a = abs(x)
        peak = max(peak, a)
        if (a > .002f) {
            energy += x.toDouble() * x
            count++
        }
    }

    val rms get() = sqrt(energy / max(1L, count)).toFloat()
}

internal fun writeSongMix(
    file: File, voice: SongPcm, backing: SongPcm?, guideLevels: SongLevels, outputLevels: SongLevels,
    progress: (Float) -> Unit,
) {
    require(outputLevels.peak > .001f) { "换声没有生成可听的人声" }
    val gain = (guideLevels.rms / outputLevels.rms.coerceAtLeast(.001f)).coerceIn(.25f, 4f)
    val frames = voice.frames
    val channels = if (backing == null) 1 else 2
    val bytes = frames.toLong() * channels * 2
    val performance = SingingPerformance.Builder(frames, outputLevels.rms)
    val riffSize = bytes + 36 + SingingPerformance.extra(frames)
    require(riffSize <= 0xffffffffL) { "歌曲超出 WAV 容量" }
    val header = ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN)
    fun tag(text: String) { header.put(text.toByteArray(Charsets.US_ASCII)) }
    tag("RIFF"); header.putInt(riffSize.toInt()); tag("WAVE")
    tag("fmt "); header.putInt(16); header.putShort(1); header.putShort(channels.toShort())
    header.putInt(SONG_RATE); header.putInt(SONG_RATE * channels * 2)
    header.putShort((channels * 2).toShort()); header.putShort(16)
    tag("data"); header.putInt(bytes.toInt())
    val block = 8192
    val v = FloatArray(block)
    val left = FloatArray(block)
    val right = FloatArray(block)
    val pcm = ByteBuffer.allocate(block * channels * 2).order(ByteOrder.LITTLE_ENDIAN)
    // Find one gain for the whole track, preserving dynamics through loud choruses.
    fun sample(x: Float, band: Float) = x * gain + .85f * band
    fun load(offset: Int, n: Int) {
        voice.read(offset, v, null, 0, n)
        if (backing != null) {
            val available = (backing.frames - offset).coerceIn(0, n)
            backing.read(offset, left, right, 0, available)
            left.fill(0f, available, n)
            right.fill(0f, available, n)
        }
    }
    var peak = .01f
    for (offset in 0 until frames step block) {
        val n = minOf(block, frames - offset)
        load(offset, n)
        for (i in 0 until n) peak = maxOf(peak, abs(sample(v[i], left[i])), abs(sample(v[i], right[i])))
        progress(.5f * offset / frames)
    }
    val scale = minOf(1f, .96f / peak) * 32767f
    file.outputStream().buffered().use { out ->
        out.write(header.array())
        for (offset in 0 until frames step block) {
            val n = minOf(block, frames - offset)
            load(offset, n)
            pcm.clear()
            for (i in 0 until n) {
                performance.add(v[i], left[i], right[i])
                pcm.putShort((sample(v[i], left[i]) * scale).roundToInt().toShort())
                if (channels == 2) pcm.putShort((sample(v[i], right[i]) * scale).roundToInt().toShort())
            }
            out.write(pcm.array(), 0, pcm.position())
            progress(.5f + .5f * (offset + n) / frames)
        }
        out.write(performance.finish())
    }
}
