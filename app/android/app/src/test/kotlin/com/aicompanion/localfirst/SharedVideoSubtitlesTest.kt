package com.aicompanion.localfirst

import org.junit.Assert.*
import org.junit.Test
import java.nio.ByteBuffer

class SharedVideoSubtitlesTest {
    private fun box(kind: String, payload: ByteArray) = ByteBuffer.allocate(8 + payload.size)
        .putInt(8 + payload.size).put(kind.toByteArray()).put(payload).array()

    @Test fun tx3gReadsOnlyDeclaredTextAndUsesNextStateTimestamp() {
        val text = "中".toByteArray()
        val encoded = byteArrayOf(0, text.size.toByte()) + text + byteArrayOf(1, 2)
        val cue = VideoSubtitlePackets.decode("text/3gpp", encoded, 24000, 25500).single()
        assertEquals(VideoSubtitlePackets.Cue(24000, 25500, "中"), cue)
        assertTrue(VideoSubtitlePackets.decode("text/3gpp", byteArrayOf(0, 0), 25500, 32000).isEmpty())
        assertTrue(VideoSubtitlePackets.decode("text/3gpp", byteArrayOf(0, 7, 1), 1, 2).isEmpty())
    }

    @Test fun boxedWebVttAndClearSamplesStayOnTrackTimeline() {
        val bytes = box("vttc", box("sttg", "align:center".toByteArray()) + box("payl", "<b>你好</b>".toByteArray()))
        assertEquals("你好", VideoSubtitlePackets.decode("text/vtt", bytes, 300, null).single().text)
        assertTrue(VideoSubtitlePackets.decode("text/vtt", box("vtte", byteArrayOf()), 700, 900).isEmpty())
    }

    @Test fun plainPacketDoesNotInventEndAndTextCuePreservesExplicitTimes() {
        val packet = VideoSubtitlePackets.decode("application/x-subrip", "Hello".toByteArray(), 15000, 30000).single()
        assertNull(packet.end)
        val timed = "WEBVTT\n\n00:01.250 --> 00:02.100 align:center\n<b>OK</b>"
        assertEquals(VideoSubtitlePackets.Cue(1250, 2100, "OK"),
            VideoSubtitlePackets.decode("text/vtt", timed.toByteArray(), 0, 5000).single())
    }
}
