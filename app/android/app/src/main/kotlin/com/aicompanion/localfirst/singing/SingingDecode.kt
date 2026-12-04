package com.aicompanion.localfirst.singing

import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import java.io.File
import java.nio.ByteOrder

internal object SingingDecode {
    fun extract(input: File, destination: SongPcm, segment: SongSegment = SongSegment(), progress: (Float) -> Unit) {
        val extractor = MediaExtractor()
        var decoder: MediaCodec? = null
        try {
            extractor.setDataSource(input.absolutePath)
            val track = (0 until extractor.trackCount).firstOrNull {
                extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true
            } ?: error("选到的文件没有音轨")
            extractor.selectTrack(track)
            var format = extractor.getTrackFormat(track)
            val duration = if (format.containsKey(MediaFormat.KEY_DURATION)) format.getLong(MediaFormat.KEY_DURATION) else 0L
            val codec = MediaCodec.createDecoderByType(format.getString(MediaFormat.KEY_MIME)!!)
            decoder = codec
            codec.configure(format, null, null, 0)
            codec.start()
            val info = MediaCodec.BufferInfo()
            val left = FloatArray(8192)
            val right = FloatArray(8192)
            var pos = 0
            var decoded = 0L
            fun append(l: Float, r: Float) {
                val frame = decoded++
                if (!segment.containsFrame(frame)) return
                left[pos] = l
                right[pos++] = r
                if (pos == left.size) {
                    check(destination.frames.toLong() + pos < Int.MAX_VALUE) { "音轨过长" }
                    destination.append(left, right)
                    pos = 0
                }
            }
            var resampler: StereoResampler? = null
            var sampleRate = 0
            var eos = false
            var idle = 0
            var lastUs = 0L
            while (true) {
                progress(if (!segment.full) (decoded.toFloat() / segment.endFrame).coerceAtMost(1f)
                    else if (duration > 0L) (lastUs.toFloat() / duration).coerceIn(0f, 1f) else 0f)
                var moved = false
                if (!eos) {
                    val slot = codec.dequeueInputBuffer(10_000)
                    if (slot >= 0) {
                        val size = extractor.readSampleData(codec.getInputBuffer(slot)!!, 0)
                        eos = size < 0
                        codec.queueInputBuffer(slot, 0, size.coerceAtLeast(0), extractor.sampleTime.coerceAtLeast(0),
                            if (eos) MediaCodec.BUFFER_FLAG_END_OF_STREAM else 0)
                        if (!eos) extractor.advance()
                        moved = true
                    }
                }
                val slot = codec.dequeueOutputBuffer(info, 10_000)
                if (slot == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    format = codec.outputFormat
                    moved = true
                }
                if (slot >= 0) {
                    try {
                        if (info.size > 0) {
                            val rate = format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                            val channels = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                            require(rate in 8000..384000 && channels in 1..8) { "音轨采样格式无法识别" }
                            if (sampleRate != rate) {
                                resampler?.finish()
                                resampler = StereoResampler(rate, ::append)
                                sampleRate = rate
                            }
                            val encoding = if (format.containsKey(MediaFormat.KEY_PCM_ENCODING))
                                format.getInteger(MediaFormat.KEY_PCM_ENCODING) else AudioFormat.ENCODING_PCM_16BIT
                            require(encoding == AudioFormat.ENCODING_PCM_16BIT || encoding == AudioFormat.ENCODING_PCM_FLOAT) {
                                "解码器返回了不支持的 PCM 编码"
                            }
                            val buf = codec.getOutputBuffer(slot)!!.order(ByteOrder.LITTLE_ENDIAN)
                            buf.position(info.offset)
                            val width = if (encoding == AudioFormat.ENCODING_PCM_FLOAT) 4 else 2
                            fun next() = if (width == 2) buf.short / 32768f else buf.float.coerceIn(-1f,1f)
                            repeat(info.size / (width * channels)) {
                                val l = next()
                                val r = if (channels > 1) next() else l
                                repeat((channels - 2).coerceAtLeast(0)) { next() }
                                resampler!!.push(l, r)
                            }
                            lastUs = info.presentationTimeUs
                        }
                    } finally { codec.releaseOutputBuffer(slot, false) }
                    if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0 || segment.completed(decoded)) break
                    moved = true
                }
                idle = if (moved) 0 else idle + 1
                check(idle < 500) { "音轨解码超时" }
            }
            resampler?.finish()
            segment.verify(decoded)
            if (pos > 0) destination.append(left, right, pos)
            require(destination.frames > 0) { "音源没有可解码的声音" }
        } finally {
            try { decoder?.release() } finally { extractor.release() }
        }
    }
}
