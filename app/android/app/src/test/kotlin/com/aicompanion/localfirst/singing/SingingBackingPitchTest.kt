package com.aicompanion.localfirst.singing

import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.pow
import kotlin.math.sin
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

@RunWith(RobolectricTestRunner::class)
class SingingBackingPitchTest {
    @get:Rule val dir = TemporaryFolder()

    @Test fun stereoPitchFollowsSemitonesAtConstantTempoAndLength() {
        val n = SONG_RATE * 2
        val left = FloatArray(n) { (.3 * sin(2 * PI * 220 * it / SONG_RATE)).toFloat() }
        val right = FloatArray(n) { (.2 * sin(2 * PI * 440 * it / SONG_RATE)).toFloat() }
        fun frequency(samples: FloatArray): Int {
            val start = SONG_RATE / 2
            return (start until start + SONG_RATE).count { samples[it] <= 0 && samples[it+1] > 0 }
        }
        SongPcm(dir.newFile(), 2).use { input ->
            input.append(left, right)
            for (shift in listOf(-8, 4, 8)) {
                SongPcm(dir.newFile(), 2).use { output ->
                    shiftSongBacking(input, output, shift) {}
                    assertEquals(n, output.frames)
                    output.read(0, left, right, 0, n)
                    val ratio = 2.0.pow(shift / 12.0)
                    assertTrue(abs(frequency(left) - 220 * ratio) < 9)
                    assertTrue(abs(frequency(right) - 440 * ratio) < 14)
                }
            }
        }
    }
}
