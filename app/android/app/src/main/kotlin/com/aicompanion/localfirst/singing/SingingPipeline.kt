package com.aicompanion.localfirst.singing

import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.TensorInfo
import ai.onnxruntime.OrtSession
import java.io.Closeable
import java.io.File
import java.nio.FloatBuffer
import kotlin.math.abs
import kotlin.math.cos

private class SingingGraphs(modelDir: File) : Closeable {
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
            val f0 = pitch.tensor("f0")
            check()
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
        work: File, output: File, progress: (String, Float) -> Unit,
    ) {
        val length = source.frames
        require(length > 0)
        val guideLevels = SongLevels()
        SongPcm(File(work, "guide.raw"), 1).use { guide ->
            SongPcm(File(work, "backing.raw"), 2).use { backing ->
                if (preSeparated) {
                    if (!aCappella) require(stems != null) { "这条音源缺少同步伴奏" }
                    val left = FloatArray(8192)
                    val right = FloatArray(8192)
                    for (start in 0 until length step left.size) {
                        val n = minOf(length - start, left.size)
                        source.read(start, left, right, 0, n)
                        for (i in 0 until n) {
                            left[i] = (left[i] + right[i]) * .5f
                            guideLevels.add(left[i])
                        }
                        guide.append(left, count = n)
                        progress("separate", (start + n).toFloat() / length)
                    }
                } else {
                    var done = 0
                    SingingSeparator.separate(File(modelDir, "separation.onnx"), length, source::read,
                        { start, count, lv, rv ->
                            val left = FloatArray(count)
                            val right = FloatArray(count)
                            if (!aCappella) {
                                source.read(start, left, right, 0, count)
                                for (i in 0 until count) {
                                    left[i] -= lv[i]
                                    right[i] -= rv[i]
                                }
                                backing.append(left, right)
                            }
                            for (i in 0 until count) {
                                left[i] = (lv[i] + rv[i]) * .5f
                                guideLevels.add(left[i])
                            }
                            guide.append(left)
                            done += count
                        }, { progress("separate", done.toFloat() / length) })
                }
                require(guideLevels.peak > .002f) { "没有分离出可听的人声，可能是纯伴奏版本" }
                SongPcm(File(work, "voice.raw"), 1).use { converted ->
                    val levels = SongLevels()
                    convert(modelDir, guide, converted, levels) { progress("convert", it) }
                    val band = if (aCappella) null else if (preSeparated) stems else backing
                    writeSongMix(output, converted, band, guideLevels, levels) { progress("mix", it) }
                }
            }
        }
    }

    private fun convert(modelDir: File, guide: SongPcm, converted: SongPcm, levels: SongLevels,
                        progress: (Float) -> Unit) {
        val length = guide.frames
        val waveform = FloatArray(chunkSize)
        val tail = FloatArray(overlap)
        progress(0f)
        SingingGraphs(modelDir).use { graphs ->
            val phrases = graphs.phraseContext(guide)
            var start = 0
            while (start < length) {
                val n = minOf(core, length - start)
                waveform.fill(0f)
                val a = maxOf(0, start - context)
                val pad = maxOf(0, context - start)
                guide.read(a, waveform, null, pad, minOf(chunkSize - pad, length - a))
                val estimate = if (waveform.any { abs(it) > .0005f }) {
                    val check = { progress(start.toFloat() / length) }
                    graphs.convert(waveform, phrases?.units(start, check), check)
                } else waveform
                val last = start + n == length
                val write = if (last) n else n - overlap
                val samples = FloatArray(write)
                for (i in 0 until write) {
                    val value = estimate[context + i]
                    samples[i] = if (start > 0 && i < overlap) {
                        val weight = (.5 - .5 * cos(Math.PI * (i + 1) / (overlap + 1))).toFloat()
                        tail[i] + (value - tail[i]) * weight
                    } else value
                    levels.add(samples[i])
                }
                converted.append(samples)
                if (!last) estimate.copyInto(tail, 0, context + write, context + n)
                start += write
                progress(start.toFloat() / length)
            }
        }
        check(converted.frames == length) { "换声时间轴未对齐" }
    }
}
