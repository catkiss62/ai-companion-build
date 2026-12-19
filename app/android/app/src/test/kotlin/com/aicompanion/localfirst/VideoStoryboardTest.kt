package com.aicompanion.localfirst

import org.junit.Assert.*
import org.junit.Test

class VideoStoryboardTest {
    private fun solid(rgb: Int) = IntArray(VideoStoryboard.width * VideoStoryboard.height) { rgb }
    private fun secondGrid(seconds: Int, image: (Long) -> IntArray) =
        (80L until seconds * 1000L step 250L).map { VideoStoryboard.Sample(it, image(it)) }
    private fun card(light: Int) = IntArray(VideoStoryboard.width * VideoStoryboard.height) { i ->
        val x = i % VideoStoryboard.width
        if (x in 5..40 && i / VideoStoryboard.width % 4 == 1) 0x121212 else light
    }

    @Test fun briefDetailedInsertsSurviveCrowdedMinutesAtBothProbeRates() {
        for (step in listOf(250L, 500L)) {
            fun plan(inserts: Boolean) = VideoStoryboard.select((80L until 60000L step step).map { t ->
                val rgb = when {
                    t in 9000L..9999L -> if (inserts) card(0xfafafa) else solid(0xfafafa)
                    t in 37000L..37999L -> if (inserts) card(0xdedede) else solid(0xdedede)
                    else -> solid(if (t / 2000 % 2 == 0L) 0x252525 else 0x606060)
                }
                VideoStoryboard.Sample(t, rgb)
            })
            val plain = plan(false)
            val detailed = plan(true)
            assertEquals(32, detailed.detected)
            assertEquals(VideoStoryboard.maxCells, detailed.cells.size)
            assertEquals(detailed.cells.sortedBy { it.at }, detailed.cells)
            assertEquals(plain.cells.first(), detailed.cells.first())
            assertEquals(plain.cells.last(), detailed.cells.last())
            assertEquals(16, detailed.cells.intersect(plain.cells.toSet()).size)
            for (start in listOf(9080L, 37080L)) {
                val shot = detailed.cells.single { it.firstSample == start }
                assertEquals(start + 1000L - step, shot.lastSample)
                assertTrue(shot.at in shot.firstSample..shot.lastSample)
            }
        }
    }

    @Test fun isolatedFlashAndShiftingInsertDoNotEarnPriority() {
        fun plan(pattern: Boolean) = VideoStoryboard.select(secondGrid(60) { t ->
            when {
                t in 9000L..9249L -> if (pattern) card(0xffffff) else solid(0xffffff)
                t in 37000L..37999L -> {
                    val shade = if (t < 37500) 0xfafafa else 0xe4e4e4
                    if (pattern) card(shade) else solid(shade)
                }
                else -> solid(if (t / 2000 % 2 == 0L) 0x252525 else 0x606060)
            }
        })
        assertEquals(plan(false), plan(true))
    }

    @Test fun stableCharacterAt26SecondsSurvivesEarlierFastCuts() {
        val samples = secondGrid(32) { t ->
            when {
                t < 22000 -> solid(if ((t / 250) % 2 == 0L) 0xf0e0c0 else 0x143258)
                t in 24800..28500 -> solid(0xd04090)
                else -> solid(0x15212d)
            }
        }
        val plan = VideoStoryboard.select(samples)
        assertTrue(plan.detected > VideoStoryboard.maxCells)
        assertEquals(VideoStoryboard.maxCells, plan.cells.size)
        val held = plan.cells.single { it.at in 24800..28500 }
        assertTrue(held.firstSample <= 25100 && held.lastSample >= 28200)
        assertTrue(held.at in 25800..27600)
        assertEquals(plan.cells.sortedBy { it.at }, plan.cells)
    }

    @Test fun smallForegroundChangeOnFixedBackgroundGetsItsOwnFrame() {
        val background = solid(0x282828)
        val detail = background.copyOf()
        for (y in 16 until 22) for (x in 36 until 41) detail[y * VideoStoryboard.width + x] = 0xe8bc78
        val plan = VideoStoryboard.select(secondGrid(32) { if (it in 25400..27600) detail else background })
        assertEquals(3, plan.cells.size)
        assertTrue(plan.cells[1].at in 25400..27600)
    }

    @Test fun gradualChangesAccumulateAndAnUnchangedShotStaysDeduplicated() {
        assertEquals(1, VideoStoryboard.select(secondGrid(60) { solid(0x222222) }).cells.size)
        val changing = VideoStoryboard.select(secondGrid(16) {
            val level = (it / 250).toInt() + 20
            solid(level * 0x010101)
        })
        assertTrue(changing.cells.size in 3..8)
        assertTrue(changing.cells.last().at > 12000)
    }

    @Test fun missingDecodedCandidatesDoNotImplyOneContinuousShot() {
        val image = solid(0x34567a)
        val plan = VideoStoryboard.select(listOf(80L, 330, 8300, 8550).map { VideoStoryboard.Sample(it, image) })
        assertEquals(2, plan.cells.size)
        assertEquals(330L, plan.cells.first().lastSample)
        assertEquals(8300L, plan.cells.last().firstSample)
    }

    @Test fun shortWindowsAndMinuteOffsetsPreserveTheirAbsoluteTimes() {
        val image = solid(0x123456)
        val afterMinute = listOf(VideoStoryboard.Sample(60080, image), VideoStoryboard.Sample(60170, image))
        val cell = VideoStoryboard.select(afterMinute).cells.single()
        assertEquals(60080L, cell.firstSample)
        assertEquals(60170L, cell.lastSample)
        assertTrue(cell.at in 60080..60170)
        assertEquals(60170L, VideoStoryboard.select(afterMinute.takeLast(1)).cells.single().at)
    }
}
