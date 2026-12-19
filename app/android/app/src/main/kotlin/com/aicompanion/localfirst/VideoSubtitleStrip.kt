package com.aicompanion.localfirst

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.media.MediaMetadataRetriever
import android.os.Build
import java.io.ByteArrayOutputStream
import kotlin.math.abs
import kotlin.math.min

/** Crop only candidate lower-screen text. The model still has the full frames
 * and is explicitly asked to transcribe only legible characters. */
internal object VideoSubtitleStrip {
    private const val defaultRows = 7

    private fun signature(bmp: Bitmap): IntArray {
        val scaled = Bitmap.createScaledBitmap(bmp, 96, 24, true)
        val data = IntArray(96 * 24)
        scaled.getPixels(data, 0, 96, 0, 0, 96, 24)
        if (scaled !== bmp) scaled.recycle()
        for (i in data.indices) data[i] = (Color.red(data[i]) * 3 + Color.green(data[i]) * 6 + Color.blue(data[i])) / 10
        return data
    }

    private fun textEdgeBand(sig: IntArray): Boolean {
        var edgeRows = 0
        for (y in 1 until 23) {
            var edges = 0
            for (x in 5 until 91) {
                val i = y * 96 + x
                if (abs(sig[i] - sig[i - 1]) > 40) edges++
            }
            if (edges >= 8) edgeRows++
        }
        return edgeRows >= 2
    }

    fun read(source: LocalVideoInput, start: Long, end: Long, requested: Boolean, check: () -> Unit): Map<String, Any> {
        require(start >= 0 && end > start && end - start <= 60000)
        val retriever = MediaMetadataRetriever()
        val rows = mutableListOf<Pair<Long, Bitmap>>()
        try {
            source.open(retriever)
            var previous: IntArray? = null
            // Spend more samples only when the user requests on-screen text.
            val maxRows = if (requested) 16 else defaultRows
            val steps = min(if (requested) 48L else 24L, (end - start + 699) / 700).toInt()
            // Spread opportunities across the interval. Never fill every row
            // from the opening seconds of a minute with changing backgrounds.
            for (i in 0 until steps) {
                check()
                val at = start + (2 * i + 1) * (end - start) / (2 * steps)
                val full = if (Build.VERSION.SDK_INT >= 27) retriever.getScaledFrameAtTime(at * 1000,
                    MediaMetadataRetriever.OPTION_CLOSEST, 800, 800)
                else retriever.getFrameAtTime(at * 1000, MediaMetadataRetriever.OPTION_CLOSEST)
                if (full == null) continue
                val crop = try {
                    val y = full.height * 65 / 100
                    val lower = Bitmap.createBitmap(full, 0, y, full.width, full.height - y)
                    val scale = min(1.0, min(800.0 / lower.width, 165.0 / lower.height))
                    val row = Bitmap.createScaledBitmap(lower, (lower.width * scale).toInt().coerceAtLeast(1),
                        (lower.height * scale).toInt().coerceAtLeast(1), true)
                    if (lower !== full && lower !== row) lower.recycle()
                    row
                } catch (e: Exception) { full.recycle(); throw e }
                if (crop !== full) full.recycle()
                val sig = signature(crop)
                val prior = previous
                val changed = prior == null || sig.indices.count { abs(sig[it] - prior[it]) >= 18 } >= sig.size / 50
                val slot = i * maxRows / steps
                if (changed && (requested || textEdgeBand(sig)) &&
                    (rows.isEmpty() || rows.last().first < start + (end - start) * slot / maxRows)) {
                    rows.add(at to crop)
                    previous = sig
                } else crop.recycle()
            }
            if (rows.isEmpty()) return emptyMap()
            val width = rows.maxOf { it.second.width } + 86
            val height = rows.sumOf { it.second.height + 4 }
            val sheet = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
            try {
                val canvas = Canvas(sheet)
                canvas.drawColor(Color.BLACK)
                val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
                paint.color = Color.WHITE
                paint.textSize = 15f
                var y = 0
                for ((ms, bmp) in rows) {
                    canvas.drawText(java.lang.String.format(java.util.Locale.ROOT, "%d:%02d.%03d",
                        ms/60000, ms/1000%60, ms%1000), 2f, y + min(20, bmp.height).toFloat(), paint)
                    canvas.drawBitmap(bmp, null, Rect(86, y, 86 + bmp.width, y + bmp.height), paint)
                    y += bmp.height + 4
                }
                val out = ByteArrayOutputStream()
                if (!sheet.compress(Bitmap.CompressFormat.JPEG, 88, out)) return emptyMap()
                return mapOf("image" to out.toByteArray(), "times" to rows.map { it.first })
            } finally { sheet.recycle() }
        } finally {
            rows.forEach { it.second.recycle() }
            retriever.release()
        }
    }
}
