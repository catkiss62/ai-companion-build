package com.aicompanion.localfirst

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Test

class R21PlaybackSessionTest {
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
