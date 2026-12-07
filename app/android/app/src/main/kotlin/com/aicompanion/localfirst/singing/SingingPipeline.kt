package com.aicompanion.localfirst.singing

import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.TensorInfo
import ai.onnxruntime.OrtSession
import java.io.Closeable
import java.io.File
import java.nio.FloatBuffer
import kotlin.math.abs
import kotlin.math.pow
import kotlin.math.cos

private class SingingGraphs(modelDir: File, private val semitones: Int) : Closeable {
    private val pitchRatio = 2.0.pow(semitones / 12.0).toFloat()
    init { require(semitones in -8..8 || semitones == 12) }

    private val env = OrtEnvironment.getEnvironment()
    private val sessions = mutableListOf<OrtSession>()
    private val graphs = try {
        OrtSession.SessionOptions().use { options ->
            options.setIntraOpNumThreads(3)
            options.setInterOpNumThreads(1)
            options.setCPUArenaAllocator(false)
            options.setMemoryPatternOptimization(false)
            listOf("content", "pitch", "condition", "flow", "vocoder").associateWith { name ->
                env.createSession(File(modelDir, "$name.onnx").absolutePath, options).also { sessions.add(it) }
            }
        }
    } catch (error: Throwable) {
        close()
        throw error
    }

    private fun infer(name: String, vararg inputs: Pair<String, OnnxTensor>) =
        graphs.getValue(name).run(mapOf(*inputs))
    private fun OrtSession.Result.tensor(name: String) = get(name).orElseThrow {
        IllegalArgumentException("模型缺少输出 $name")
    } as OnnxTensor

    fun phraseContext(guide: SongPcm): SingingContentWindows? {
        val input = graphs.getValue("content").inputInfo.getValue("wave").info as TensorInfo
        val shape = input.shape
        require(shape.size == 2 && shape[0] == 1L) { "歌声内容模型的输入规格不符" }
        if (shape[1] == SingingContentWindows.SHORT.toLong()) return null
        require(shape[1] == SingingContentWindows.LONG.toLong()) { "歌声内容模型的采样窗口不受支持" }
        return SingingContentWindows(guide.frames, { start, wave, offset, count ->
            guide.read(start, wave, null, offset, count)
        }) { samples ->
            waveTensor(samples).use { wave ->
                infer("content", "wave" to wave).use { result -> result.tensor("units").floatBuffer }
            }
        }
    }

    private fun waveTensor(samples: FloatArray) =
        OnnxTensor.createTensor(env, FloatBuffer.wrap(samples), longArrayOf(1L, samples.size.toLong()))

    fun convert(samples: FloatArray, phrase: FloatBuffer?, check: () -> Unit): FloatArray =
        waveTensor(samples).use { wave ->
            if (phrase == null) {
                infer("content", "wave" to wave).use { content ->
                    synthesize(wave, content.tensor("units"), check)
                }
            } else {
                val shape = longArrayOf(1, SingingContentWindows.SHORT_FRAMES.toLong(), SingingContentWindows.WIDTH.toLong())
                OnnxTensor.createTensor(env, phrase, shape).use { units -> synthesize(wave, units, check) }
            }
        }

    private fun synthesize(wave: OnnxTensor, units: OnnxTensor, check: () -> Unit): FloatArray {
        check()
        infer("pitch", "wave" to wave).use { pitch ->
            val detected = pitch.tensor("f0")
            check()
            if (semitones == 0) return synthesizeAtPitch(wave, units, detected, check)
            // The guide waveform, phonemes and backing stay on their original
            // timeline. Both pitch-conditioned graphs receive the same contour.
            val buffer = detected.floatBuffer
            val lifted = FloatArray(buffer.remaining()) {
                val hz = buffer.get()
                if (hz > 0f) hz * pitchRatio else hz
            }
            return OnnxTensor.createTensor(env, FloatBuffer.wrap(lifted), detected.info.shape).use { octave ->
                synthesizeAtPitch(wave, units, octave, check)
            }
        }
    }

    private fun synthesizeAtPitch(wave: OnnxTensor, units: OnnxTensor, f0: OnnxTensor, check: () -> Unit): FloatArray {
        infer("condition", "wave" to wave, "units" to units, "f0" to f0).use { condition ->
            val cond = condition.tensor("cond")
            var state = condition.tensor("state")
            var previous: OrtSession.Result? = null
            try {
                for (i in 0 until 20) {
                    check()
                    val time = floatArrayOf(.7f + i * .015f)
                    val next = OnnxTensor.createTensor(env, FloatBuffer.wrap(time), longArrayOf(1)).use { t ->
                        infer("flow", "state" to state, "time" to t, "cond" to cond)
                    }
                    previous?.close()
                    previous = next
                    state = next.tensor("next")
                }
                check()
                infer("vocoder", "state" to state, "f0" to f0, "wave" to wave).use { result ->
                    val data = result.tensor("audio").floatBuffer
                    require(data.remaining() == SingingContentWindows.SHORT) { "歌声输出长度与模型包规格不一致" }
                    return FloatArray(SingingContentWindows.SHORT).also { data.get(it) }
                }
            } finally { previous?.close() }
        }
    }

    override fun close() { sessions.asReversed().forEach { it.close() } }
}

internal object SingingPipeline {
    private const val chunkSize = SingingContentWindows.SHORT
    private const val context = SingingContentWindows.CONTEXT
    private const val overlap = SingingContentWindows.OVERLAP
    private const val core = SingingContentWindows.CORE

    fun render(
        modelDir: File, source: SongPcm, stems: SongPcm?, preSeparated: Boolean, aCappella: Boolean,
        work: File, output: File, checkpoints: SingingCheckpoints? = null, semitones: Int = 0,
        progress: (String, Float) -> Unit,
    ) {
        val length = source.frames
        require(length > 0 && (semitones in -8..8 || semitones == 12))
        if (preSeparated && !aCappella) require(stems != null) { "这条音源缺少同步伴奏" }
        val names = if (!aCappella && !preSeparated) listOf("guide.raw", "backing.raw") else listOf("guide.raw")
        fun prepare(paths: List<File>) {
            SongPcm(paths[0], 1).use { guide ->
                val backing = paths.getOrNull(1)?.let { SongPcm(it, 2) }
                try {
                    if (preSeparated) {
                        val left = FloatArray(8192)
                        val right = FloatArray(8192)
                        for (start in 0 until length step left.size) {
                            val n = minOf(length - start, left.size)
                            source.read(start, left, right, 0, n)
                            for (i in 0 until n) left[i] = (left[i] + right[i]) * .5f
                            guide.append(left, count = n)
                            progress("separate", (start + n).toFloat() / length)
                        }
                    } else {
                        var done = 0
                        SingingSeparator.separate(File(modelDir, "separation.onnx"), length, source::read,
                            { start, count, lv, rv ->
                                val left = FloatArray(count)
                                if (backing != null) {
                                    val right = FloatArray(count)
                                    source.read(start, left, right, 0, count)
                                    for (i in 0 until count) {
                                        left[i] -= lv[i]
                                        right[i] -= rv[i]
                                    }
                                    backing.append(left, right)
                                }
                                for (i in 0 until count) left[i] = (lv[i] + rv[i]) * .5f
                                guide.append(left)
                                done += count
                            }, { progress("separate", done.toFloat() / length) })
                    }
                    check(guide.frames == length && (backing == null || backing.frames == length)) { "分轨时间轴未对齐" }
                } finally { backing?.close() }
            }
        }
        val files = checkpoints?.stage("separated", names, { progress("separate", 0f) }, ::prepare)
            ?: names.map { File(work, it) }.also(::prepare)
        progress("separate", 1f)
        SongPcm(files.first(), 1).use { guide ->
            val guideLevels = SongLevels()
            val samples = FloatArray(8192)
            for (start in 0 until length step samples.size) {
                val n = minOf(samples.size, length - start)
                guide.read(start, samples, null, 0, n)
                for (i in 0 until n) guideLevels.add(samples[i])
                progress("separate", 1f)
            }
            require(guideLevels.peak > .002f) { "没有分离出可听的人声，可能是纯伴奏版本" }
            SongPcm(File(work, "voice.raw"), 1).use { converted ->
                val levels = SongLevels()
                var graphs: SingingGraphs? = null
                var phrases: SingingContentWindows? = null
                try {
                    convertWindows(guide, converted, levels, checkpoints, { progress("convert", it) }) { start, wave, check ->
                        val engine = graphs ?: SingingGraphs(modelDir, semitones).also {
                            graphs = it
                            phrases = it.phraseContext(guide)
                        }
                        engine.convert(wave, phrases?.units(start, check), check)
                    }
                } finally { graphs?.close() }
                val backing = files.getOrNull(1)?.let { SongPcm(it, 2) }
                try {
                    val band = if (aCappella) null else if (preSeparated) stems else backing
                    if (band != null && semitones != 0 && semitones != 12) {
                        SongPcm(File(work, "tuned-backing.raw"), 2).use { tuned ->
                            shiftSongBacking(band, tuned, semitones) { progress("mix", it * .4f) }
                            writeSongMix(output, converted, tuned, guideLevels, levels) { progress("mix", .4f + it * .6f) }
                        }
                    } else {
                        writeSongMix(output, converted, band, guideLevels, levels) { progress("mix", it) }
                    }
                } finally { backing?.close() }
            }
        }
    }

    internal fun convertWindows(
        guide: SongPcm, converted: SongPcm, levels: SongLevels, checkpoints: SingingCheckpoints?,
        progress: (Float) -> Unit, estimate: (Int, FloatArray, () -> Unit) -> FloatArray,
    ) {
        val length = guide.frames
        val waveform = FloatArray(chunkSize)
        var tail = FloatArray(overlap)
        var recovering = checkpoints != null
        progress(0f)
        var start = 0
        while (start < length) {
            val n = minOf(core, length - start)
            val last = start + n == length
            val write = if (last) n else n - overlap
            val tailSize = if (last) 0 else overlap
            val cached = if (recovering) checkpoints?.readWindow(start, write, tailSize) else null
            val samples: FloatArray
            if (cached != null) {
                samples = cached.samples
                tail = cached.tail
            } else {
                if (recovering) {
                    // Later windows were blended with this window's old tail.
                    checkpoints?.dropWindows(start)
                    recovering = false
                }
                waveform.fill(0f)
                val a = maxOf(0, start - context)
                val pad = maxOf(0, context - start)
                guide.read(a, waveform, null, pad, minOf(chunkSize - pad, length - a))
                val audio = if (waveform.any { abs(it) > .0005f }) {
                    estimate(start, waveform) { progress(start.toFloat() / length) }
                } else waveform
                samples = FloatArray(write)
                for (i in 0 until write) {
                    val value = audio[context + i]
                    samples[i] = if (start > 0 && i < overlap) {
                        val weight = (.5 - .5 * cos(Math.PI * (i + 1) / (overlap + 1))).toFloat()
                        tail[i] + (value - tail[i]) * weight
                    } else value
                }
                if (!last) audio.copyInto(tail, 0, context + write, context + n)
                checkpoints?.writeWindow(start, samples, if (last) FloatArray(0) else tail)
            }
            for (sample in samples) levels.add(sample)
            converted.append(samples)
            start += write
            progress(start.toFloat() / length)
        }
        check(converted.frames == length) { "换声时间轴未对齐" }
    }
}
