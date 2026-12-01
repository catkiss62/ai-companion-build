package com.aicompanion.localfirst

import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import io.flutter.plugin.common.MethodCall
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs

/** Decode one bounded time interval from the selected part. Keep time on the
 * original presentation timeline, including silence between encoded samples. */
object SharedVideoAudio {
    fun read(dir: File, call: MethodCall, check: () -> Unit): Map<String, Any> {
        val start = call.argument<Number>("start")!!.toLong() * 1000
        val end = call.argument<Number>("end")!!.toLong() * 1000
        require(end > start && end-start <= 60_000_000)
        val extractor = MediaExtractor()
        var codec: MediaCodec? = null
        try {
            val audio = File(dir,"audio")
            extractor.setDataSource((if (audio.exists()) audio else File(dir,"video")).path)
            val track = (0 until extractor.trackCount).firstOrNull {
                extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true
            } ?: return mapOf("state" to "noTrack")
            extractor.selectTrack(track)
            extractor.seekTo(start, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
            val input = extractor.getTrackFormat(track)
            val decoder = MediaCodec.createDecoderByType(input.getString(MediaFormat.KEY_MIME)!!)
            codec = decoder
            decoder.configure(input, null, null, 0)
            decoder.start()
            var format = input
            val out = ShortArray(((end-start)*16000/1_000_000).toInt().coerceAtLeast(1))
            val info = MediaCodec.BufferInfo()
            var inputDone = false
            var peak = 0
            var idle = 0
            while (true) {
                check()
                var progressed = false
                if (!inputDone) {
                    val pos = decoder.dequeueInputBuffer(10000)
                    if (pos >= 0) {
                        val time = extractor.sampleTime
                        val size = if (time < 0 || time >= end) -1 else extractor.readSampleData(decoder.getInputBuffer(pos)!!,0)
                        inputDone = size < 0
                        decoder.queueInputBuffer(pos,0,maxOf(0,size),maxOf(0,time),
                            if (inputDone) MediaCodec.BUFFER_FLAG_END_OF_STREAM else 0)
                        if (!inputDone) extractor.advance()
                        progressed = true
                    }
                }
                val pos = decoder.dequeueOutputBuffer(info,10000)
                if (pos == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    format = decoder.outputFormat
                    progressed = true
                }
                if (pos >= 0) {
                    try {
                        if (info.size > 0) {
                            val buf = decoder.getOutputBuffer(pos)!!.order(ByteOrder.LITTLE_ENDIAN)
                            val channels = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                            val rate = format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                            val encoding = if (format.containsKey(MediaFormat.KEY_PCM_ENCODING))
                                format.getInteger(MediaFormat.KEY_PCM_ENCODING) else AudioFormat.ENCODING_PCM_16BIT
                            require(encoding == AudioFormat.ENCODING_PCM_16BIT || encoding == AudioFormat.ENCODING_PCM_FLOAT) {
                                "音轨 PCM 格式暂不支持"
                            }
                            val bytes = if (encoding == AudioFormat.ENCODING_PCM_FLOAT) 4 else 2
                            val count = info.size/(bytes*channels)
                            val delta = info.presentationTimeUs - start
                            val begin = maxOf(0L,(delta*16000+999999)/1_000_000).toInt()
                            val stop = minOf(out.size.toLong(), ((delta + count * 1_000_000L / rate)*16000+999999)/1_000_000).toInt()
                            for (i in begin until stop) {
                                val j = ((i * 1_000_000L/16000 - delta)*rate/1_000_000).toInt().coerceIn(0,count-1)
                                var sum = 0L
                                for (c in 0 until channels) {
                                    val offset = info.offset + (j*channels+c)*bytes
                                    sum += if (bytes == 2) buf.getShort(offset).toInt()
                                        else (buf.getFloat(offset).coerceIn(-1f,1f)*32767).toInt()
                                }
                                val sample = (sum/channels).toInt()
                                out[i] = sample.toShort()
                                peak = maxOf(peak,abs(sample))
                            }
                        }
                    } finally { decoder.releaseOutputBuffer(pos,false) }
                    if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) break
                    progressed = true
                }
                idle = if (progressed) 0 else idle + 1
                require(idle < 500) { "音轨解码没有进展" }
            }
            if (peak == 0) return mapOf("state" to "silence")
            val length = out.size * 2
            val wav = ByteBuffer.allocate(length+44).order(ByteOrder.LITTLE_ENDIAN)
            fun tag(value: String) { wav.put(value.toByteArray(Charsets.US_ASCII)) }
            tag("RIFF"); wav.putInt(length+36); tag("WAVE"); tag("fmt "); wav.putInt(16)
            wav.putShort(1); wav.putShort(1); wav.putInt(16000); wav.putInt(32000)
            wav.putShort(2); wav.putShort(16); tag("data"); wav.putInt(length)
            wav.asShortBuffer().put(out)
            return mapOf("state" to "wav","wav" to wav.array())
        } finally {
            try { codec?.release() } finally { extractor.release() }
        }
    }
}
