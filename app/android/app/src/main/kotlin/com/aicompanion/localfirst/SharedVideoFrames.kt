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
import java.io.File
import kotlin.math.abs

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

    private fun pixels(bitmap: Bitmap): IntArray {
        val small = Bitmap.createScaledBitmap(bitmap, 32, 24, true)
        val values = IntArray(32 * 24)
        small.getPixels(values, 0, 32, 0, 0, 32, 24)
        if (small !== bitmap) small.recycle()
        bitmap.recycle()
        return values
    }

    private fun change(previous: IntArray, current: IntArray): Double {
        var sum = 0L
        for (i in previous.indices) {
            val a = previous[i]
            val b = current[i]
            sum += abs(Color.red(a)-Color.red(b)) + abs(Color.green(a)-Color.green(b)) + abs(Color.blue(a)-Color.blue(b))
        }
        return sum.toDouble() / (current.size * 3)
    }

    fun read(input: LocalVideoInput, call: MethodCall, check: () -> Unit): Map<String, Any> {
        val start = call.argument<Number>("start")!!.toLong()
        val end = call.argument<Number>("end")!!.toLong()
        require(end > start)
        val r = MediaMetadataRetriever()
        try {
            input.open(r)
            val times = mutableSetOf<Long>()
            var candidates = 0
            val fixed = call.argument<List<Number>>("fixed")
            if (fixed != null) {
                times.addAll(fixed.map { it.toLong() }.filter { it in start until end })
            } else {
                val first = minOf(start + 200, (start+end)/2)
                val last = maxOf(first, end - 300)
                times.add(first)
                val changes = mutableListOf<Pair<Long, Double>>()
                var previous: IntArray? = null
                var t = first
                while (t < end) {
                    check()
                    val bitmap = frame(r, t, 80, 80)
                    if (bitmap != null) {
                        val current = pixels(bitmap)
                        previous?.let { changes.add(t to change(it, current)) }
                        previous = current
                        candidates++
                    }
                    t += 1100
                }
                times.add(last)
                if (end - start > 25000) times.add((start+end)/2)
                for ((at, score) in changes.sortedByDescending { it.second }) {
                    if (times.size >= 6 || score < 12.0) break
                    if (times.none { abs(it-at) < 1600 }) times.add(at)
                }
            }
            if (times.isEmpty()) return mapOf("times" to emptyList<Long>(), "candidates" to candidates)
            val focus = call.argument<Number>("focus")?.toLong()?.takeIf { it in start until end }
            if (focus != null) {
                for (t in listOf(focus-1100, focus, focus+1100)) if (t in start until end) times.add(t)
            }
            val ordered = times.sorted()
            val columns = if (ordered.size == 1) 1 else 2
            val rows = (ordered.size + columns - 1) / columns
            val sheet = Bitmap.createBitmap(480 * columns, 300 * rows, Bitmap.Config.ARGB_8888)
            try {
                val canvas = Canvas(sheet)
                canvas.drawColor(Color.BLACK)
                val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
                paint.color = Color.WHITE
                paint.textSize = 18f
                val seen = mutableListOf<Long>()
                for (time in ordered) {
                    check()
                    val bitmap = frame(r, time, 480, 272) ?: continue
                    try {
                        val index = seen.size
                        val x = index % columns * 480
                        val y = index / columns * 300
                        val ratio = minOf(480f/bitmap.width, 272f/bitmap.height)
                        val w = (bitmap.width * ratio).toInt().coerceAtLeast(1)
                        val h = (bitmap.height * ratio).toInt().coerceAtLeast(1)
                        val left = x+(480-w)/2
                        val top = y+(272-h)/2
                        canvas.drawBitmap(bitmap,null,Rect(left, top,left+w,top+h),paint)
                        canvas.drawText("${time / 60000}:%02d.%03d".format(java.util.Locale.ROOT, time/1000%60,time%1000),
                            x+6f,y+292f,paint)
                        seen.add(time)
                    } finally { bitmap.recycle() }
                }
                require(seen.size == ordered.size) { "部分代表帧解码失败" }
                val data = ByteArrayOutputStream()
                kotlin.check(sheet.compress(Bitmap.CompressFormat.JPEG, 85, data))
                val result = mutableMapOf<String,Any>("times" to seen, "image" to data.toByteArray(), "candidates" to candidates)
                if (focus != null) frame(r, focus, 1000, 1000)?.let { bitmap ->
                    try {
                        val detail = ByteArrayOutputStream()
                        if (bitmap.compress(Bitmap.CompressFormat.JPEG, 88, detail)) result["detail"] = detail.toByteArray()
                    } finally { bitmap.recycle() }
                }
                return result
            } finally { sheet.recycle() }
        } finally { r.release() }
    }
}
