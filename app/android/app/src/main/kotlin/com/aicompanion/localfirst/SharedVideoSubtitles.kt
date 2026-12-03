package com.aicompanion.localfirst

import android.media.MediaExtractor
import android.media.MediaFormat
import android.os.Build
import java.nio.ByteBuffer

internal object SharedVideoSubtitles {
    fun read(source: LocalVideoInput, duration: Long, check: () -> Unit): Map<String, Any> {
        val extractor = MediaExtractor()
        try {
            source.open(extractor)
            val tracks = (0 until extractor.trackCount).filter {
                extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME) in VideoSubtitlePackets.supported
            }.sortedBy {
                val lang = extractor.getTrackFormat(it).getString(MediaFormat.KEY_LANGUAGE).orEmpty().lowercase()
                if (lang.startsWith("zh") || lang == "chi" || lang == "zho") 0 else 1
            }
            val buffer = ByteBuffer.allocate(128 * 1024)
            for (track in tracks) {
                val format = extractor.getTrackFormat(track)
                val mime = format.getString(MediaFormat.KEY_MIME) ?: continue
                val language = format.getString(MediaFormat.KEY_LANGUAGE).orEmpty().take(32)
                val trackEnd = if (format.containsKey(MediaFormat.KEY_DURATION))
                    (format.getLong(MediaFormat.KEY_DURATION) / 1000).coerceAtMost(duration) else null
                val result = mutableListOf<Map<String, Any>>()
                var chars = 0
                extractor.selectTrack(track)
                try {
                    extractor.seekTo(0, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
                    while (extractor.sampleTime >= 0 && chars < 1_000_000 && result.size < 12000) {
                        check()
                        val at = extractor.sampleTime / 1000
                        if (at >= duration) break
                        if (Build.VERSION.SDK_INT >= 28 && extractor.sampleSize > buffer.capacity()) {
                            if (!extractor.advance()) break
                            continue
                        }
                        buffer.clear()
                        val count = extractor.readSampleData(buffer, 0)
                        if (count < 0 || count > buffer.capacity()) break
                        val bytes = ByteArray(count)
                        buffer.position(0)
                        buffer.get(bytes)
                        val hasNext = extractor.advance()
                        val next = if (hasNext) minOf(extractor.sampleTime / 1000, duration) else trackEnd
                        for (cue in VideoSubtitlePackets.decode(mime, bytes, at, next)) {
                            if (cue.start !in 0 until duration) continue
                            val end = cue.end?.coerceAtMost(duration)
                            if (end != null && end <= cue.start) continue
                            result.add(mapOf("start" to cue.start, "end" to (end ?: cue.start + 1),
                                "endKnown" to (end != null), "text" to cue.text))
                            chars += cue.text.length
                        }
                        if (!hasNext) break
                    }
                } finally { extractor.unselectTrack(track) }
                if (result.isNotEmpty()) return mapOf("language" to language, "cues" to result)
            }
            return mapOf("cues" to emptyList<Any>())
        } finally { extractor.release() }
    }
}
