package com.aicompanion.localfirst

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class R21PlaybackSessionTest {
    @Test fun overlayStopIsBoundToBothMessageAndPlaybackLease() {
        val registry = PlaybackSessionRegistry
        try {
            registry.claim(820, "foreground", "same")
            assertTrue(registry.ownsSpeech(820, "same"))
            assertFalse(registry.ownsSpeech(820, "wrong"))
            registry.phase(820, "playing")
            assertTrue(registry.ownsSpeech(820, "same"))
            registry.claim(821, "background", "same")
            assertFalse(registry.ownsSpeech(820, "same"))
            assertTrue(registry.ownsSpeech(821, "same"))
            registry.phase(821, "idle")
            assertFalse(registry.ownsSpeech(821, "same"))
        } finally {
            registry.invalidate(820)
            registry.invalidate(821)
        }
    }

    @Test fun speechObserverFollowsIndependentPlaybackWithoutLeakingOldWindows() {
        val registry = PlaybackSessionRegistry
        var previousCalls = 0
        var calls = 0
        val old: () -> Unit = { previousCalls++ }
        val current: () -> Unit = { calls++ }
        registry.observeSpeech(old)
        try {
            registry.claim(831, "proactive", "message")
            registry.observeSpeech(current)
            registry.removeSpeechObserver(old)
            registry.phase(831, "playing")
            registry.phase(831, "playing")
            registry.phase(830, "idle")
            registry.phase(831, "idle")
            registry.claim(832, "background", "next")
            registry.invalidate(832)
            registry.removeSpeechObserver(current)
            registry.claim(833, "foreground", "hidden")
            assertEquals(1, previousCalls)
            assertEquals(4, calls)
        } finally {
            registry.removeSpeechObserver(old)
            registry.removeSpeechObserver(current)
            for (lease in 831L..833L) registry.invalidate(lease)
        }
    }

    @Test fun recordingYieldsOnlyTheActiveReading() {
        val registry = PlaybackSessionRegistry
        registry.claim(801, "foreground", "message")
        try {
            val original = requireNotNull(registry.activeSpeech())
            assertEquals(801L, original)
            registry.claim(802, "overlay", "other")
            assertFalse(registry.current(original))
            registry.invalidate(original)
            assertEquals(802L, registry.activeSpeech())
            registry.phase(802, "idle")
            assertNull(registry.activeSpeech())
        } finally {
            registry.invalidate(801)
            registry.invalidate(802)
        }
        assertNull(registry.activeSpeech())
    }
}
