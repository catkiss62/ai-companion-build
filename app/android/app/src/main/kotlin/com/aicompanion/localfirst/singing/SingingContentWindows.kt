package com.aicompanion.localfirst.singing

import java.nio.FloatBuffer

/** Four consecutive synthesis windows share the lyrics/phoneme context of one sung phrase. */
internal class SingingContentWindows(
    private val length: Int,
    private val read: (start: Int, wave: FloatArray, offset: Int, count: Int) -> Unit,
    private val encode: (FloatArray) -> FloatBuffer,
) {
    companion object {
        const val SHORT = 131072
        const val LONG = 647168
        const val CONTEXT = 12288
        const val OVERLAP = 8192
        const val CORE = SHORT - 2 * CONTEXT
        const val STRIDE = CORE - OVERLAP
        const val HOP = 512
        const val WIDTH = 768
        const val SHORT_FRAMES = SHORT / HOP + 1
        const val LONG_FRAMES = LONG / HOP + 1
        private const val GROUP = 4L * STRIDE
    }

    private val wave = FloatArray(LONG)
    private var cachedStart: Long? = null
    private var features: FloatBuffer? = null

    internal fun contextStart(start: Int): Long {
        require(start >= 0 && start < length && start % STRIDE == 0)
        val first = start / GROUP * GROUP
        val lastWindow = ((length.toLong() - CORE).coerceAtLeast(0) + STRIDE - 1) / STRIDE * STRIDE
        val last = minOf(first + 3L * STRIDE, lastWindow)
        val paddedEnd = ((length.toLong() + CONTEXT + HOP - 1) / HOP) * HOP
        val preferred = maxOf(-CONTEXT.toLong(), minOf(first - CONTEXT - STRIDE, paddedEnd - LONG))
        // Always include all 257 frames of the last synthesis window. A short
        // last word can end within its padding and still needs the full tensor.
        return preferred.coerceIn(last - CONTEXT + SHORT - LONG, first - CONTEXT)
    }

    fun units(start: Int, check: () -> Unit): FloatBuffer {
        check()
        val origin = contextStart(start)
        if (cachedStart != origin) {
            cachedStart = null
            features = null
            wave.fill(0f)
            val begin = maxOf(0L, origin)
            val end = minOf(length.toLong(), origin + LONG)
            if (end > begin) read(begin.toInt(), wave, (begin - origin).toInt(), (end - begin).toInt())
            check()
            val units = encode(wave)
            check()
            require(units.remaining() == LONG_FRAMES * WIDTH) { "歌声模型的歌词特征长度不符" }
            features = units.slice()
            cachedStart = origin
        }
        val frame = ((start.toLong() - CONTEXT - origin) / HOP).toInt()
        val view = checkNotNull(features).duplicate()
        view.position(frame * WIDTH)
        view.limit((frame + SHORT_FRAMES) * WIDTH)
        return view.slice()
    }
}
