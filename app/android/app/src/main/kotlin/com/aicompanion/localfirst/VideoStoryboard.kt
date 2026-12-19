package com.aicompanion.localfirst

import kotlin.math.abs

/** Works on one minute of small RGB samples. Full-size frames are decoded only after selection. */
internal object VideoStoryboard {
    const val width = 48
    const val height = 32
    const val maxCells = 18

    data class Sample(val at: Long, val rgb: IntArray)
    data class Cell(val at: Long, val firstSample: Long = at, val lastSample: Long = at)
    data class Plan(val cells: List<Cell>, val detected: Int)

    // The strongest spatial block also counts: a character appearing in a corner may leave
    // the global RGB mean nearly unchanged. Spatial averaging dampens single-pixel noise.
    private fun difference(before: IntArray, after: IntArray): Double {
        val blocks = IntArray(8 * 4)
        var total = 0
        for (y in 0 until height) for (x in 0 until width) {
            val i = y * width + x
            val a = before[i]
            val b = after[i]
            val delta = abs((a ushr 16 and 255) - (b ushr 16 and 255)) +
                abs((a ushr 8 and 255) - (b ushr 8 and 255)) + abs((a and 255) - (b and 255))
            blocks[(y / 8) * 8 + x / 6] += delta
            total += delta
        }
        return maxOf(total / (width * height * 3.0), (blocks.maxOrNull() ?: 0) / (6 * 8 * 3.0) * 0.55)
    }

    private fun sharpness(rgb: IntArray): Long {
        var sum = 0L
        fun luma(p: Int) = (p ushr 16 and 255) + 2 * (p ushr 8 and 255) + (p and 255)
        for (y in 1 until height) for (x in 1 until width) {
            val i = y * width + x
            val here = luma(rgb[i])
            sum += abs(here - luma(rgb[i - 1])) + abs(here - luma(rgb[i - width]))
        }
        return sum
    }

    private fun representative(samples: List<Sample>, first: Int, last: Int): Cell {
        val middle = (first + last) / 2
        // Stay inside the shot and avoid a blurred middle frame when a clearer neighbour exists.
        val radius = (last - first) / 4
        val clearest = (middle - radius..middle + radius).maxByOrNull { sharpness(samples[it].rgb) } ?: middle
        val best = if (sharpness(samples[middle].rgb) >= sharpness(samples[clearest].rgb) * 0.85) middle else clearest
        return Cell(samples[best].at, samples[first].at, samples[last].at)
    }

    // A brief insert (e.g. an on-screen message) needs a clear cut on both sides
    // and at least two similar probes. A single flash or a gap is not such evidence.
    private fun shortDetails(samples: List<Sample>, cells: List<Cell>): List<Cell> {
        val rgb = samples.associate { it.at to it.rgb }
        return (1 until cells.lastIndex).mapNotNull { i ->
            val cell = cells[i]
            val before = cells[i - 1].lastSample
            val after = cells[i + 1].firstSample
            // Candidate cadence is 250 or 500 ms. Never promote a decode gap to a cut.
            if (cell.lastSample - cell.firstSample !in 250L..999L ||
                cell.firstSample - before > 500 || after - cell.lastSample > 500) return@mapNotNull null
            val first = rgb.getValue(cell.firstSample)
            val last = rgb.getValue(cell.lastSample)
            if (difference(first, last) >= 12) return@mapNotNull null
            val cut = minOf(difference(rgb.getValue(before), first), difference(last, rgb.getValue(after)))
            if (cut < 24) return@mapNotNull null
            // Average adjacent luma difference (0..255). Exclude flat transitions
            // and cap the benefit of texture so noise cannot dominate the ranking.
            val detail = sharpness(rgb.getValue(cell.at)) / ((width - 1) * (height - 1) * 8.0)
            if (detail < 2) return@mapNotNull null
            cell to (cut + minOf(detail, 24.0))
        }.sortedByDescending { it.second }.map { it.first }
    }

    fun select(samples: List<Sample>): Plan {
        require(samples.isNotEmpty()) { "该时段未解出候选画面" }
        val cells = mutableListOf<Cell>()
        var first = 0
        var accumulated = 0.0
        for (i in 1 until samples.size) {
            val step = difference(samples[i - 1].rgb, samples[i].rgb)
            accumulated += (step - 2.0).coerceAtLeast(0.0)
            val elapsed = samples[i].at - samples[first].at
            val drift = if (elapsed >= 1000) difference(samples[first].rgb, samples[i].rgb) else 0.0
            // A cut starts a new shot. Gradual change is measured against the beginning
            // of the current shot, so neither a slow pan nor small sustained motion is lost.
            if (samples[i].at - samples[i - 1].at > 1000 || step >= 24 || elapsed >= 1000 && drift >= 17 ||
                elapsed >= 1800 && accumulated >= 65 && drift >= 8 || elapsed >= 8000 && drift >= 5) {
                cells.add(representative(samples, first, i - 1))
                first = i
                accumulated = 0.0
            }
        }
        cells.add(representative(samples, first, samples.lastIndex))
        if (cells.size <= maxCells) return Plan(cells, cells.size)

        // In very fast cuts retain sustained shots first, then distribute remaining cells
        // across the timeline. A still after a cut never competes on its change score.
        val selected = linkedSetOf(cells.first(), cells.last())
        cells.sortedByDescending { it.lastSample - it.firstSample }
            .filter { it.lastSample - it.firstSample >= 1000 }.take(maxCells / 2).forEach(selected::add)
        fun fillGaps(limit: Int) {
            while (selected.size < limit) {
                val next = cells.filterNot(selected::contains).maxByOrNull { cell ->
                    selected.minOf { abs(it.at - cell.at) } + minOf(2000L, cell.lastSample - cell.firstSample)
                } ?: break
                selected.add(next)
            }
        }
        // Keep the first 16 picks unchanged. Up to two remaining slots can cover
        // missed inserts, without clustering around an already represented instant.
        fillGaps(maxCells - 2)
        for (cell in shortDetails(samples, cells)) {
            if (selected.none { abs(it.at - cell.at) < 1000 }) selected.add(cell)
            if (selected.size == maxCells) break
        }
        fillGaps(maxCells)
        return Plan(selected.sortedBy { it.at }, cells.size)
    }
}
