package com.aicompanion.localfirst

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.media.MediaMetadataRetriever
import android.os.Build
import io.flutter.plugin.common.MethodCall
import java.io.ByteArrayOutputStream
import kotlin.math.roundToInt

internal object SharedVideoFrames {
    fun duration(input: LocalVideoInput): Long {
        val r = MediaMetadataRetriever()
        try {
            input.open(r)
            return r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()
                ?.takeIf { it > 0 } ?: error("视频轨未提供有效时长")
        } finally { r.release() }
    }

    private fun frame(r: MediaMetadataRetriever, ms: Long, width: Int, height: Int): Bitmap? {
        if (Build.VERSION.SDK_INT >= 27) return r.getScaledFrameAtTime(ms * 1000,
            MediaMetadataRetriever.OPTION_CLOSEST, width, height)
        val full = r.getFrameAtTime(ms * 1000, MediaMetadataRetriever.OPTION_CLOSEST) ?: return null
        val scale = minOf(width.toFloat()/full.width, height.toFloat()/full.height, 1f)
        val small = Bitmap.createScaledBitmap(full, (full.width*scale).toInt().coerceAtLeast(1),
            (full.height*scale).toInt().coerceAtLeast(1), true)
        if (small !== full) full.recycle()
        return small
    }

    fun reviewFrame(input: LocalVideoInput, atMs: Long): ByteArray? {
        val retriever = MediaMetadataRetriever()
        try {
            input.open(retriever)
            val duration = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: return null
            if (atMs !in 0 until duration) return null
            val bitmap = frame(retriever, atMs, 1000, 1000) ?: return null
            try {
                val output = ByteArrayOutputStream()
                return if (bitmap.compress(Bitmap.CompressFormat.JPEG, 82, output)) output.toByteArray() else null
            } finally { bitmap.recycle() }
        } finally { retriever.release() }
    }

    private fun candidate(r: MediaMetadataRetriever, at: Long): VideoStoryboard.Sample? {
        val thumb = frame(r, at, 96, 96) ?: return null
        try {
            val w = VideoStoryboard.width
            val h = VideoStoryboard.height
            val small = Bitmap.createScaledBitmap(thumb, w, h, true)
            try {
                val rgb = IntArray(w * h)
                small.getPixels(rgb, 0, w, 0, 0, w, h)
                return VideoStoryboard.Sample(at, rgb)
            } finally { if (small !== thumb) small.recycle() }
        } finally { thumb.recycle() }
    }

    private data class Track(val width: Int, val height: Int) {
        private val scale = minOf(600.0 / width, 800.0 / height, 1.0)
        val cellWidth = (width * scale).roundToInt().coerceAtLeast(1)
        val cellHeight = (height * scale).roundToInt().coerceAtLeast(1)
    }

    private fun track(r: MediaMetadataRetriever): Track? {
        val w = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull() ?: return null
        val h = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull() ?: return null
        if (w <= 0 || h <= 0) return null
        val rotation = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toIntOrNull()
        return if (rotation == 90 || rotation == 270) Track(h, w) else Track(w, h)
    }

    private data class Page(val bytes: ByteArray, val size: String)

    private fun drawPage(
        r: MediaMetadataRetriever, cells: List<VideoStoryboard.Cell>, track: Track, check: () -> Unit,
    ): Page {
        val cols = minOf(2, cells.size)
        val w = maxOf(112, track.cellWidth)
        val h = track.cellHeight
        val rowHeight = h + 30
        val sheet = Bitmap.createBitmap(w * cols, rowHeight * ((cells.size + cols - 1) / cols), Bitmap.Config.ARGB_8888)
        try {
            val canvas = Canvas(sheet)
            canvas.drawColor(Color.BLACK)
            val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG).apply {
                color = Color.WHITE
                textSize = 19f
            }
            for ((i, cell) in cells.withIndex()) {
                check()
                val bitmap = frame(r, cell.at, track.cellWidth, h) ?: error("部分分镜画面解码失败")
                try {
                    val x = (i % cols) * w
                    val y = (i / cols) * rowHeight
                    val ratio = minOf(w.toFloat() / bitmap.width, h.toFloat() / bitmap.height, 1f)
                    val bw = (bitmap.width * ratio).roundToInt().coerceAtLeast(1)
                    val bh = (bitmap.height * ratio).roundToInt().coerceAtLeast(1)
                    val left = x + (w - bw) / 2
                    val top = y + (h - bh) / 2
                    canvas.drawBitmap(bitmap, null, Rect(left, top, left + bw, top + bh), paint)
                    val time = cell.at
                    val stamp = "%d:%02d.%03d".format(java.util.Locale.ROOT, time / 60000, time / 1000 % 60, time % 1000)
                    canvas.drawText(stamp, x + 5f, y + h + 22f, paint)
                } finally { bitmap.recycle() }
            }
            val data = ByteArrayOutputStream()
            kotlin.check(sheet.compress(Bitmap.CompressFormat.JPEG, 85, data))
            return Page(data.toByteArray(), "${sheet.width}×${sheet.height}")
        } finally { sheet.recycle() }
    }

    fun read(input: LocalVideoInput, call: MethodCall, check: () -> Unit): Map<String, Any> {
        val start = call.argument<Number>("start")!!.toLong()
        val end = call.argument<Number>("end")!!.toLong()
        require(start >= 0 && end > start && end - start <= 60000)
        val r = MediaMetadataRetriever()
        try {
            input.open(r)
            val fixed = call.argument<List<Number>>("fixed")
            val focus = call.argument<Number>("focus")?.toLong()?.takeIf { it in start until end }
            var candidates = 0
            val plan = if (fixed != null) {
                val cells = fixed.map { it.toLong() }.filter { it in start until end }.distinct().sorted()
                VideoStoryboard.Plan(cells.map { VideoStoryboard.Cell(it) }, cells.size)
            } else {
                val samples = mutableListOf<VideoStoryboard.Sample>()
                val duration = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()
                val step = if (duration != null && duration <= 120000) 250L else 500L
                val first = minOf(start + 80, (start + end) / 2)
                val last = maxOf(first, end - 80)
                var at = first
                while (true) {
                    check()
                    candidate(r, at)?.let(samples::add)
                    if (at == last) break
                    at = minOf(last, at + step)
                }
                candidates = samples.size
                VideoStoryboard.select(samples)
            }
            val cells = plan.cells.associateByTo(mutableMapOf()) { it.at }
            if (focus != null) {
                for (at in listOf(focus - 1100, focus, focus + 1100)) {
                    if (at in start until end && at !in cells) cells[at] = VideoStoryboard.Cell(at)
                }
            }
            val ordered = cells.values.sortedBy { it.at }
            val source = track(r)
            val display = source ?: Track(600, 480)
            val groups = ordered.chunked(if (display.cellHeight > 430) 4 else 6)
            val pages = groups.map { drawPage(r, it, display, check) }
            val result = mutableMapOf<String, Any>(
                "times" to ordered.map { it.at }, "images" to pages.map { it.bytes }, "sizes" to pages.map { it.size },
                "pageTimes" to groups.map { page -> page.map { it.at } },
                "ranges" to ordered.map { listOf(it.firstSample, it.lastSample, it.at) },
                "candidates" to candidates, "detected" to plan.detected,
            )
            if (source != null) result["sourceSize"] = "${source.width}×${source.height}"
            if (focus != null) {
                check()
                frame(r, focus, 1000, 1000)?.let { bitmap ->
                    try {
                        val detail = ByteArrayOutputStream()
                        if (bitmap.compress(Bitmap.CompressFormat.JPEG, 88, detail)) result["detail"] = detail.toByteArray()
                    } finally { bitmap.recycle() }
                }
            }
            return result
        } finally { r.release() }
    }
}
