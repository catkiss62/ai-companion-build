package com.aicompanion.localfirst.singing

import org.junit.Assert.assertEquals
import org.junit.Test
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.sin

class SingingMdxFftTest {
    @Test
    fun complexImpulseMatchesEveryFrequencyAcrossAllThreeRadixLanes() {
        val fft = SingingMdxFft()
        val size = fft.real.size
        val sample = 3461
        fft.real[sample] = 0.75f
        fft.imag[sample] = -0.25f
        fft.forward()
        for (bin in 0 until size) {
            val phase = -2 * PI * sample * bin / size
            assertEquals(0.75 * cos(phase) + 0.25 * sin(phase), fft.real[bin].toDouble(), 0.00001)
            assertEquals(0.75 * sin(phase) - 0.25 * cos(phase), fft.imag[bin].toDouble(), 0.00001)
        }
    }
}
