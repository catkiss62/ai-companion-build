package com.aicompanion.localfirst.singing

import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.min

/** UVR-MDX-NET-Voc_FT runs on overlapping stereo windows at 44.1 kHz. */
internal object SingingSeparator {
    private const val N_FFT = 6144
    private const val HOP = 1024
    private const val BINS = N_FFT / 2
    private const val FRAMES = 128
    private const val LENGTH = (FRAMES - 1) * HOP
    private const val MARGIN = 22 * HOP
    private const val STEP = LENGTH - 2 * MARGIN

    fun separate(
        model: File,
        frameCount: Int,
        read: (start: Int, left: FloatArray, right: FloatArray, destOffset: Int, count: Int) -> Unit,
        emit: (start: Int, count: Int, leftVoice: FloatArray, rightVoice: FloatArray) -> Unit,
        check: () -> Unit,
    ) {
        require(frameCount > 0) { "歌曲音源为空" }
        check()
        val environment = OrtEnvironment.getEnvironment()
        OrtSession.SessionOptions().use { options ->
            options.setIntraOpNumThreads(min(4, Runtime.getRuntime().availableProcessors()))
            options.setInterOpNumThreads(1)
            options.setCPUArenaAllocator(false)
            options.setMemoryPatternOptimization(false)
            environment.createSession(model.absolutePath, options).use { session ->
                val meta = session.metadata.customMetadata
                require(meta["model_name"] == "UVR-MDX-NET-Voc_FT" &&
                    meta["sample_rate"] == "44100" && meta["dim_t"] == FRAMES.toString() &&
                    meta["dim_f"] == BINS.toString() && meta["n_fft"] == N_FFT.toString() &&
                    meta["hop_length"] == HOP.toString()) { "分轨模型与当前歌声包不匹配" }
                val shape = longArrayOf(1, 4, BINS.toLong(), FRAMES.toLong())
                val input = tensorBuffer()
                val output = tensorBuffer()
                OnnxTensor.createTensor(environment, input, shape).use { source ->
                    OnnxTensor.createTensor(environment, output, shape).use { vocal ->
                        val feeds = mapOf(session.inputNames.single() to source)
                        val outputs = mapOf(session.outputNames.single() to vocal)
                        val workspace = Workspace()
                        for (start in 0 until frameCount step STEP) {
                            check()
                            val sourceStart = maxOf(0, start - MARGIN)
                            val destOffset = maxOf(0, MARGIN - start)
                            val available = min(LENGTH - destOffset, frameCount - sourceStart)
                            for (channel in workspace.audio) channel.fill(0f)
                            read(sourceStart, workspace.audio[0], workspace.audio[1], destOffset, available)
                            workspace.encode(input, check)
                            session.run(feeds, outputs).close()
                            val count = min(STEP, frameCount - start)
                            val availableVoice = min(STEP + HOP, frameCount - start)
                            workspace.decode(output, availableVoice, check)
                            workspace.join(start, count, availableVoice)
                            emit(start, count, workspace.voice[0], workspace.voice[1])
                        }
                    }
                }
            }
        }
    }

    private fun tensorBuffer(): FloatBuffer =
        ByteBuffer.allocateDirect(4 * BINS * FRAMES * 4).order(ByteOrder.nativeOrder()).asFloatBuffer()

    private class Workspace {
        val audio = Array(2) { FloatArray(LENGTH) }
        val voice = Array(2) { FloatArray(STEP + HOP) }
        private val previousTail = Array(2) { FloatArray(HOP) }
        private val joinWeight = FloatArray(HOP) { (0.5 - 0.5 * cos(PI * it / (HOP - 1))).toFloat() }
        private val fft = SingingMdxFft()
        private val window = FloatArray(N_FFT) { (0.5 - 0.5 * cos(2 * PI * it / N_FFT)).toFloat() }
        private val sum = FloatArray(LENGTH + N_FFT)
        private val normalization = FloatArray(HOP) { phase ->
            // The kept (non-margin) region is surrounded by complete STFT frames.
            var weight = 0f
            for (j in phase until N_FFT step HOP) weight += window[j] * window[j]
            weight
        }

        // Use 23 ms of aligned output from both neighboring windows to avoid a click
        // when the two predictions differ slightly. This reuses the existing right margin.
        fun join(start: Int, count: Int, availableVoice: Int) {
            for (channel in voice.indices) {
                val output = voice[channel]
                val tail = previousTail[channel]
                if (start > 0) {
                    for (i in 0 until min(count, HOP)) {
                        output[i] = tail[i] + (output[i] - tail[i]) * joinWeight[i]
                    }
                }
                if (availableVoice > count) output.copyInto(tail, 0, count, availableVoice)
            }
        }

        fun encode(input: FloatBuffer, check: () -> Unit) {
            for (channel in audio.indices) {
                val samples = audio[channel]
                val realBase = channel * 2 * BINS * FRAMES
                val imagBase = realBase + BINS * FRAMES
                for (t in 0 until FRAMES) {
                    if (t % 32 == 0) check()
                    val frameStart = t * HOP - N_FFT / 2
                    for (j in 0 until N_FFT) {
                        val pos = frameStart + j
                        val reflected = when {
                            pos < 0 -> -pos
                            pos >= LENGTH -> 2 * (LENGTH - 1) - pos
                            else -> pos
                        }
                        fft.real[j] = samples[reflected] * window[j]
                        fft.imag[j] = 0f
                    }
                    fft.forward()
                    // The three lowest input bins stay zero throughout the job.
                    for (k in 3 until BINS) {
                        val index = k * FRAMES + t
                        input.put(realBase + index, fft.real[k])
                        input.put(imagBase + index, fft.imag[k])
                    }
                }
            }
        }

        fun decode(output: FloatBuffer, count: Int, check: () -> Unit) {
            for (channel in voice.indices) {
                sum.fill(0f)
                val realBase = channel * 2 * BINS * FRAMES
                val imagBase = realBase + BINS * FRAMES
                for (t in 0 until FRAMES) {
                    if (t % 32 == 0) check()
                    fft.real[0] = output.get(realBase + t)
                    fft.imag[0] = 0f
                    fft.real[BINS] = 0f
                    fft.imag[BINS] = 0f
                    for (k in 1 until BINS) {
                        val index = k * FRAMES + t
                        val re = output.get(realBase + index)
                        val im = output.get(imagBase + index)
                        // Conjugating the real-signal spectrum allows use of the forward FFT.
                        fft.real[k] = re
                        fft.imag[k] = -im
                        fft.real[N_FFT - k] = re
                        fft.imag[N_FFT - k] = im
                    }
                    fft.forward()
                    val offset = t * HOP
                    for (j in 0 until N_FFT) sum[offset + j] += fft.real[j] * window[j]
                }
                for (i in 0 until count) {
                    voice[channel][i] = sum[i + MARGIN + N_FFT / 2] / (normalization[i % HOP] * N_FFT)
                }
            }
        }
    }
}
