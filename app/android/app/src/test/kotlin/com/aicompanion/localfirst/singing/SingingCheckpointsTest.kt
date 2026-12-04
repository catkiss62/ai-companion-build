package com.aicompanion.localfirst.singing

import java.io.File
import java.io.RandomAccessFile
import java.nio.file.Files
import kotlin.math.sin
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class SingingCheckpointsTest {
    @get:Rule val temp = TemporaryFolder()
    private fun path(name: String) = File(temp.root.canonicalFile, name)
    private fun cache(key: String = "job/pack/restore/source/segment/pitch") = SingingCheckpoints(path("cache"), key)
    private fun window(start: Int) = File(path("cache"), "window-$start.pcm")

    @Test fun resumeAfterInterruptionRestoresTailAndNeverRepeatsSamples() {
        val stride = SingingContentWindows.STRIDE
        val frames = stride * 4 + 777
        val guideFile = path("guide.raw")
        val expected = path("clean.raw")
        fun convert(out: File, cp: SingingCheckpoints?, stopAfter: Int = Int.MAX_VALUE): List<Int> {
            val calls = mutableListOf<Int>()
            SongPcm(guideFile, 1).use { guide ->
                SongPcm(out, 1).use { destination ->
                    SingingPipeline.convertWindows(guide, destination, SongLevels(), cp, {
                        if (destination.frames >= stopAfter) throw InterruptedException()
                    }) { start, input, _ ->
                        calls.add(start)
                        // Neighboring estimates differ at the seam. Reusing only the core would fail.
                        FloatArray(input.size) { i -> input[i] * .7f + .03f * (start / stride) }
                    }
                }
            }
            return calls
        }
        SongPcm(guideFile, 1).use { it.append(FloatArray(frames) { i -> (.2 * sin(i * .019)).toFloat() }) }
        val all = convert(expected, null)
        assertEquals(listOf(0, stride, stride * 2, stride * 3), all)
        assertThrows(InterruptedException::class.java) { convert(path("interrupted.raw"), cache(), stride * 2) }
        assertTrue(window(stride).isFile)
        assertFalse(window(stride * 2).exists())
        File(path("cache"), "window.part").writeText("interrupted publication")
        assertEquals(all.drop(2), convert(path("resumed.raw"), cache()))
        assertEquals(SingingCheckpoints.sha(expected), SingingCheckpoints.sha(path("resumed.raw")))
        assertEquals(frames * 4L, path("resumed.raw").length())
        assertTrue(convert(path("from-cache.raw"), cache()).isEmpty())
        // Same-length damage to the overlap tail invalidates it and every later blend.
        RandomAccessFile(window(stride), "rw").use { it.seek((stride + 15L) * 4); it.writeInt(0x7fc00000) }
        assertEquals(all.drop(1), convert(path("repaired.raw"), cache()))
        assertEquals(SingingCheckpoints.sha(expected), SingingCheckpoints.sha(path("repaired.raw")))
        // Complete, equal-sized chunks from a different offset must also be rejected.
        window(0).copyTo(window(stride), overwrite = true)
        assertEquals(all.drop(1), convert(path("misplaced.raw"), cache()))
        assertEquals(SingingCheckpoints.sha(expected), SingingCheckpoints.sha(path("misplaced.raw")))
    }

    @Test fun incompleteOrDamagedStagesInvalidateTheirDependents() {
        fun build(stage: String, names: List<String>, fail: Boolean = false): Int {
            var count = 0
            cache().stage(stage, names, {}) { files ->
                count++
                files.forEach { it.writeBytes(ByteArray(64) { n -> n.toByte() }) }
                if (fail) throw InterruptedException()
            }
            return count
        }
        val decoded = listOf("source.raw")
        val separated = listOf("guide.raw", "backing.raw")
        assertThrows(InterruptedException::class.java) { build("decoded", decoded, true) }
        assertEquals(1, build("decoded", decoded))
        assertEquals(1, build("separated", separated))
        cache().writeWindow(0, floatArrayOf(.5f), floatArrayOf(.1f))
        assertEquals(0, build("decoded", decoded))
        assertEquals(0, build("separated", separated))
        File(path("cache"), "source.raw").writeBytes(ByteArray(64) { 1 })
        assertEquals(1, build("decoded", decoded))
        assertNull(cache().readWindow(0, 1, 1))
        assertEquals(1, build("separated", separated))
    }

    @Test fun changedIdentityExpiredStateAndUntrustedDirectoryAreRejected() {
        cache().writeWindow(0, floatArrayOf(.11f), floatArrayOf())
        assertNull(cache("other pack or pitch").readWindow(0, 1, 0))
        cache().writeWindow(0, floatArrayOf(.11f), floatArrayOf())
        val marker = File(path("cache"), "identity")
        assertTrue(marker.setLastModified(System.currentTimeMillis() - 25 * 3600_000L))
        assertNull(cache().readWindow(0, 1, 0))
        val root = path("singing-resume")
        val outer = File(root, "a".repeat(64))
        val valid = File(outer, "native/" + "b".repeat(64))
        assertEquals(outer, SingingCachePaths.outer(root, valid))
        assertThrows(IllegalArgumentException::class.java) { SingingCachePaths.outer(root, File(outer, "native/wrong")) }
        assertThrows(IllegalArgumentException::class.java) { SingingCachePaths.outer(root, File(path("outside"), valid.name)) }
        root.mkdirs()
        Files.createSymbolicLink(outer.toPath(), path("cache").toPath())
        assertThrows(IllegalArgumentException::class.java) { SingingCachePaths.outer(root, valid) }
    }

    @Test fun nonIntegralMillisecondCutsAfterResamplingPreserveAlignmentAndRejectShortTails() {
        val segment = SongSegment(103, 1007)
        val inputRate = 48000
        fun resample(cut: SongSegment, offset: Int): List<Float> {
            val out = mutableListOf<Float>()
            var seen = 0L
            val resampler = StereoResampler(inputRate) { left, right ->
                assertEquals(left, right, 0f)
                if (cut.containsFrame(seen++)) out.add(left)
            }
            for (i in 0 until inputRate * 2) {
                val sample = ((i % 17) + offset) / 20f
                resampler.push(sample, sample)
            }
            resampler.finish()
            cut.verify(seen)
            return out
        }
        val ref = resample(SongSegment(), 0)
        val from = 4543
        val to = 44409
        assertEquals(from.toLong(), segment.startFrame)
        assertEquals(to.toLong(), segment.endFrame)
        assertEquals(ref.subList(from, to), resample(segment, 0))
        assertEquals(resample(SongSegment(), 2).subList(from,to), resample(segment, 2))
        assertThrows(SongSegmentException::class.java) { SongSegment(103,2200).verify(88200) }
        assertThrows(SongSegmentException::class.java) { SongSegment(1,1) }
        assertThrows(SongSegmentException::class.java) { SongSegment(-1,10) }
    }
}
