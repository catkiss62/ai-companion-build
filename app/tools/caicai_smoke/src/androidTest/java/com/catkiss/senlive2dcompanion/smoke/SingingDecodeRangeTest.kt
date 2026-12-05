package com.catkiss.senlive2dcompanion.smoke

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.aicompanion.localfirst.singing.SingingDecode
import com.aicompanion.localfirst.singing.SongPcm
import com.aicompanion.localfirst.singing.SongSegment
import com.aicompanion.localfirst.singing.SongSegmentException
import java.io.File
import java.util.UUID
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class SingingDecodeRangeTest {
    @Test fun androidPlayerRecognizesWavWithPerformanceChunk() {
        val root = File(InstrumentationRegistry.getInstrumentation().targetContext.cacheDir,
            "song-player-" + UUID.randomUUID())
        assertTrue(root.mkdir())
        val player = android.media.MediaPlayer()
        try {
            val output = File(root, "mix.wav")
            val voice = FloatArray(44100) { (kotlin.math.sin(it*.08)*.1).toFloat() }
            val levels = com.aicompanion.localfirst.singing.SongLevels().apply { voice.forEach(::add) }
            SongPcm(File(root,"v.raw"),1).use { pcm ->
                pcm.append(voice)
                com.aicompanion.localfirst.singing.writeSongMix(output,pcm,null,levels,levels) {}
            }
            assertEquals(50,com.aicompanion.localfirst.singing.SingingPerformance.read(output)!!.vocal.size)
            player.setDataSource(output.absolutePath)
            player.prepare()
            assertTrue(player.duration in 990..1010)
        } finally {
            player.release()
            root.deleteRecursively()
        }
    }

    @Test fun androidCodecResamplesTheSamePcmFramesForAClipAndRejectsPastEnd() {
        val device = InstrumentationRegistry.getInstrumentation()
        val root = File(device.targetContext.cacheDir, "song-codec-" + UUID.randomUUID())
        assertTrue(root.mkdir())
        try {
            val source = File(root, "reference.ogg")
            device.context.assets.open("companion_soft.ogg").use { audio ->
                source.outputStream().use { audio.copyTo(it) }
            }
            val full = File(root, "whole.pcm")
            SongPcm(full, 2).use { SingingDecode.extract(source, it) {} }
            val range = SongSegment(33, 241)
            val clip = File(root, "clip.pcm")
            SongPcm(clip, 2).use { pcm ->
                SingingDecode.extract(source, pcm, range) {}
                assertEquals(range.endFrame - range.startFrame, pcm.frames.toLong())
            }
            // A 48 kHz encoded fixture exercises the production 44.1 kHz resampler.
            // Stereo float samples occupy 8 bytes per frame. Check both cut boundaries.
            val reference = full.readBytes().copyOfRange(
                (range.startFrame * 8).toInt(), (range.endFrame * 8).toInt()
            )
            assertTrue(reference.any { it.toInt() != 0 })
            assertArrayEquals(reference, clip.readBytes())

            SongPcm(File(root, "past-end.pcm"), 2).use { pcm ->
                try {
                    SingingDecode.extract(source, pcm, SongSegment(50, 3000)) {}
                    fail("a truncated recording must not be published as the full chorus")
                } catch (_: SongSegmentException) {
                    // The App can offer another interval using the same downloaded recording.
                }
            }
        } finally {
            root.deleteRecursively()
        }
    }
}
