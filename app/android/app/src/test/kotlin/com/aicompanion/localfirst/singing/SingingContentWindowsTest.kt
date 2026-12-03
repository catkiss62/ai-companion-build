package com.aicompanion.localfirst.singing

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.FloatBuffer
import java.util.concurrent.CancellationException

class SingingContentWindowsTest {
    private val step = SingingContentWindows.STRIDE
    private val hop = SingingContentWindows.HOP
    private val width = SingingContentWindows.WIDTH
    private val maxFloats = SingingContentWindows.LONG_FRAMES * width

    @Test fun centralBlocksReuseAlignedUnitsOnBothSidesOfBoundaries() {
        var reads = 0
        var encodes = 0
        val length = 20 * step
        var origin = 0
        val window = SingingContentWindows(length, { start, wave, offset, count ->
            reads++
            assertEquals(SingingContentWindows.LONG, wave.size)
            origin = start - offset
            for (i in 0 until count) wave[offset + i] = start + i + 1f
        }) { wave ->
            encodes++
            val data = FloatArray(maxFloats)
            for (i in 0 until SingingContentWindows.LONG_FRAMES) {
                data[i * width] = (origin / hop + i).toFloat()
            }
            if (origin < 0) {
                assertEquals(0f, wave[-origin - 1], 0f)
                assertEquals(1f, wave[-origin], 0f)
            }
            FloatBuffer.wrap(data)
        }
        for (i in 0 until 20) {
            val start = i * step
            val slice = window.units(start) {}
            assertEquals(257 * width, slice.remaining())
            val firstFrame = (start - SingingContentWindows.CONTEXT) / hop
            assertEquals(firstFrame.toFloat(), slice.get(0), 0f)
            assertEquals(firstFrame + 256f, slice.get(256 * width), 0f)
        }
        assertEquals(5, encodes)
        assertEquals(encodes, reads)
    }

    @Test fun truncatedLastWordAndVeryShortRecordingsUseZeroPadding() {
        for (length in listOf(1, 43011, step, 3 * step + 1, 13 * step + 24013)) {
            var reads = 0
            val cache = SingingContentWindows(length, { start, wave, dest, count ->
                assertTrue(start >= 0 && start + count <= length)
                assertTrue(dest >= 0 && dest + count <= wave.size)
                reads++
                wave.fill(.25f, dest, dest + count)
            }) { wave ->
                if (length < SingingContentWindows.LONG / 2) assertTrue(wave.last() == 0f)
                FloatBuffer.allocate(maxFloats)
            }
            var start = 0
            while (true) {
                assertEquals(257 * width, cache.units(start) {}.remaining())
                if (start + SingingContentWindows.CORE >= length) break
                start += step
            }
            assertTrue(reads <= start / (4 * step) + 1)
        }
    }

    @Test fun cancelledOrInvalidEncodingCannotPopulateTheCache() {
        var encodes = 0
        val cache = SingingContentWindows(8 * step, { _, _, _, _ -> }) {
            encodes++
            FloatBuffer.allocate(if (encodes == 2) 1 else maxFloats)
        }
        var checks = 0
        kotlin.runCatching { cache.units(0) { if (++checks == 3) throw CancellationException() } }
            .onSuccess { throw AssertionError("cancel was ignored") }
        kotlin.runCatching { cache.units(0) {} }
            .onSuccess { throw AssertionError("invalid feature layout was accepted") }
        assertEquals(257 * width, cache.units(0) {}.remaining())
        assertEquals(3, encodes)
    }
}
