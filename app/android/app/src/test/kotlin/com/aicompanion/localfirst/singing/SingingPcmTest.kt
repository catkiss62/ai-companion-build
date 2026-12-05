package com.aicompanion.localfirst.singing

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder

class SingingPcmTest {
    @Test fun accompanimentDoesNotOpenMouthDuringInterlude() {
        val window = SingingPerformance.WINDOW
        val builder = SingingPerformance.Builder(2 * window + 1, .08f)
        repeat(window) { builder.add(.16f, .1f, .2f) }
        repeat(window) { builder.add(0f, .85f, .9f) }
        builder.add(.16f, 0f, 0f)
        val chunk = builder.finish()
        assertEquals(20, chunk.size)
        org.junit.Assert.assertTrue((chunk[16].toInt() and 255)>100)
        assertEquals(0, chunk[17].toInt())
        assertEquals(chunk[16], chunk[18])
        assertEquals(0, chunk[19].toInt())
    }

    @get:Rule val directory = TemporaryFolder()

    @Test fun resampleStereoSurvivesBufferEdges() {
        for (rate in listOf(16000, 44100, 48000)) {
            val left = mutableListOf<Float>()
            val right = mutableListOf<Float>()
            val converter = StereoResampler(rate) { l, r -> left.add(l); right.add(r) }
            val frames = rate / 2
            for (i in 0 until frames) {
                val sample = i.toFloat() / frames
                converter.push(sample, -sample)
            }
            converter.finish()
            assertEquals(22050, left.size)
            for (i in listOf(0, 1, 8191, 8192, 8193, 22049)) {
                assertEquals((i.toFloat()/left.size).coerceAtMost((frames - 1f) / frames), left[i], .000001f)
                assertEquals(-left[i], right[i], 0f)
            }
        }
    }

    @Test fun dryAndMixedExportsUseTheSameVoiceTimeline() {
        val root = directory.root
        val voice = FloatArray(9800) { if (it % 2 == 0) .3f else -.3f }
        val levels = SongLevels().apply { voice.forEach(::add) }
        SongPcm(File(root,"v.raw"), 1).use { v ->
            v.append(voice)
            SongPcm(File(root,"b.raw"), 2).use { band ->
                band.append(FloatArray(9000){ .05f }, FloatArray(9000){ -.1f })
                for (withBand in listOf(true, false)) {
                    val target = File(root, if (withBand) "mix.wav" else "dry.wav")
                    writeSongMix(target, v, if (withBand) band else null, levels, levels) {}
                    val bytes = target.readBytes()
                    val channels = if (withBand) 2 else 1
                    assertEquals(44 + voice.size * channels * 2 + SingingPerformance.extra(voice.size), bytes.size)
                    assertEquals(SingingPerformance.count(voice.size), SingingPerformance.read(target)!!.vocal.size)
                    assertArrayEquals("RIFF".toByteArray(), bytes.copyOfRange(0,4))
                    val pcm = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
                    assertEquals(channels, pcm.getShort(22).toInt())
                    for (i in listOf(0,1,8191,8192,8999,9000,9799)) {
                        val l = pcm.getShort(44 + 2 * channels * i).toInt() / 32767f
                        assertEquals(voice[i] + if (withBand && i < 9000) .85f * .05f else 0f, l, .00004f)
                        if (withBand) {
                            val r = pcm.getShort(46 + 2 * channels * i).toInt() / 32767f
                            assertEquals(voice[i] - if (i < 9000) .85f * .1f else 0f, r, .00004f)
                        }
                    }
                }
            }
        }
    }
}
