package com.aicompanion.localfirst.singing

import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.sin

/** Fixed mixed-radix transform for the shipped MDX model's 6144-sample windows. */
internal class SingingMdxFft {
    private val radix2Size = 2048
    private val size = 3 * radix2Size
    val real = FloatArray(size)
    val imag = FloatArray(size)
    private val workReal = FloatArray(size)
    private val workImag = FloatArray(size)
    private val cosines = FloatArray(size) { cos(-2 * PI * it / size).toFloat() }
    private val sines = FloatArray(size) { sin(-2 * PI * it / size).toFloat() }
    private val reversed = IntArray(radix2Size) {
        Integer.reverse(it) ushr Integer.numberOfLeadingZeros(radix2Size - 1)
    }

    fun forward() {
        // DFT of each of the three interleaved 2048-sample sequences.
        for (r in 0 until 3) {
            val base = r * radix2Size
            for (i in 0 until radix2Size) {
                val index = 3 * reversed[i] + r
                workReal[base + i] = real[index]
                workImag[base + i] = imag[index]
            }
            var length = 2
            while (length <= radix2Size) {
                val half = length / 2
                val stride = size / length
                var start = base
                while (start < base + radix2Size) {
                    for (i in 0 until half) {
                        val a = start + i
                        val b = a + half
                        val cos = cosines[i * stride]
                        val sin = sines[i * stride]
                        val re = workReal[b] * cos - workImag[b] * sin
                        val im = workReal[b] * sin + workImag[b] * cos
                        workReal[b] = workReal[a] - re
                        workImag[b] = workImag[a] - im
                        workReal[a] += re
                        workImag[a] += im
                    }
                    start += length
                }
                length *= 2
            }
        }
        // Combine the three transforms with the 6144-point twiddle factors.
        for (k in 0 until size) {
            val a = k % radix2Size
            val b = a + radix2Size
            val c = b + radix2Size
            val twice = (2 * k) % size
            real[k] = workReal[a] + workReal[b] * cosines[k] - workImag[b] * sines[k] +
                workReal[c] * cosines[twice] - workImag[c] * sines[twice]
            imag[k] = workImag[a] + workReal[b] * sines[k] + workImag[b] * cosines[k] +
                workReal[c] * sines[twice] + workImag[c] * cosines[twice]
        }
    }
}
