package com.aicompanion.localfirst

import java.nio.ByteBuffer
import java.nio.charset.Charset

/** Android exposes text samples as timed state changes (MP4 tx3g / WebVTT)
 * or as packets whose end is unavailable (e.g. Matroska SubRip). Only the
 * former may use the next sample, including an empty clearing sample, as end. */
internal object VideoSubtitlePackets {
    private val tx3g = setOf("text/3gpp", "application/x-quicktime-tx3g")
    private val vtt = setOf("application/x-mp4-vtt", "text/vtt", "application/webvtt")
    val supported = tx3g + vtt + setOf("application/x-subrip", "text/srt", "text/plain")
    private val timing = Regex("""(?:(\d+):)?(\d{2}):(\d{2})[.,](\d{3})""")
    private val tags = Regex("""</?(?:[biu]|c(?:\.[^ >]+)?|v|lang|ruby|rt)(?:\s+[^>]*)?>""", RegexOption.IGNORE_CASE)

    data class Cue(val start: Long, val end: Long?, val text: String)
    private data class Sample(val text: String, val state: Boolean)

    private fun clean(value: String) = value.replace("\r", "").replace(tags, "")
        .replace("&lt;", "<").replace("&gt;", ">").replace("&nbsp;", " ").replace("&amp;", "&")
        .trim().take(4096)

    private fun clock(text: String): Long? {
        val g = timing.matchEntire(text.trim())?.groupValues ?: return null
        return ((g[1].toLongOrNull() ?: 0L) * 3600 + g[2].toLong() * 60 + g[3].toLong()) * 1000 + g[4].toLong()
    }

    private fun text(data: ByteArray, start: Int, size: Int): String {
        if (size < 2) return String(data, start, size, Charsets.UTF_8)
        val a = data[start].toInt() and 255
        val b = data[start + 1].toInt() and 255
        val charset: Charset = if ((a == 0xfe && b == 0xff) || (a == 0xff && b == 0xfe))
            Charsets.UTF_16 else Charsets.UTF_8
        return String(data, start, size, charset).removePrefix("\uFEFF")
    }

    private fun boxText(data: ByteArray): String? {
        val values = mutableListOf<String>()
        var recognized = false
        fun boxes(start: Int, end: Int, nested: Boolean) {
            var offset = start
            while (end - offset >= 8) {
                val declared = ByteBuffer.wrap(data, offset, 4).int
                val size = if (declared == 0) end - offset else declared
                if (size < 8 || size > end - offset) break
                val kind = String(data, offset + 4, 4, Charsets.US_ASCII)
                when {
                    !nested && kind == "vtte" -> recognized = true
                    !nested && kind == "vttc" -> { recognized = true; boxes(offset + 8, offset + size, true) }
                    nested && kind == "payl" -> values.add(text(data, offset + 8, size - 8))
                }
                offset += size
            }
        }
        boxes(0, data.size, false)
        return if (recognized) values.joinToString("\n") else null
    }

    private fun sample(mime: String, bytes: ByteArray): Sample? {
        if (mime in tx3g) {
            if (bytes.size < 2) return null
            val count = ((bytes[0].toInt() and 255) shl 8) or (bytes[1].toInt() and 255)
            if (count > bytes.size - 2) return null
            return Sample(clean(text(bytes, 2, count)), true)
        }
        if (mime in vtt) boxText(bytes)?.let { return Sample(clean(it), true) }
        return Sample(text(bytes, 0, bytes.size), false)
    }

    internal fun decode(mime: String, bytes: ByteArray, start: Long, next: Long?): List<Cue> {
        val line = sample(mime, bytes) ?: return emptyList()
        if (line.text.isBlank()) return emptyList()
        if (line.state) return listOf(Cue(start, next?.takeIf { it > start }, line.text))
        val chunks = line.text.replace("\r", "").split(Regex("\n[ \t]*\n"))
        val timed = mutableListOf<Cue>()
        for (chunk in chunks) {
            val lines = chunk.trim().lines()
            val index = lines.indexOfFirst { "-->" in it }
            if (index < 0) continue
            val parts = lines[index].split("-->", limit = 2)
            val from = clock(parts[0].trim()) ?: continue
            val until = clock(parts[1].trim().substringBefore(' ')) ?: continue
            val body = clean(lines.drop(index + 1).joinToString("\n"))
            if (until > from && body.isNotEmpty()) timed.add(Cue(from, until, body))
        }
        if (timed.isNotEmpty()) return timed
        val body = clean(line.text)
        return if (body.isBlank() || body == "WEBVTT") emptyList() else listOf(Cue(start, null, body))
    }

}
