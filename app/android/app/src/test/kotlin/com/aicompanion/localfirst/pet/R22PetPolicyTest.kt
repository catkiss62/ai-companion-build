package com.aicompanion.localfirst.pet

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class R22PetPolicyTest {
    @Test
    fun offBroadcastAndBothKindsOfLockBlockHealthRecovery() {
        for (state in 0..15) {
            val off = state and 1 != 0
            val interactive = state and 2 != 0
            val secured = state and 4 != 0
            val keyguard = state and 8 != 0
            assertEquals(state == 2, PetDisplayPolicy.canShow(off, interactive, secured, keyguard))
        }
    }

    @Test
    fun standaloneSpeechFollowsActualPlaybackWithoutAChatGeneration() {
        val phases = listOf("idle", "synthesizing", "playing", "idle")
        val actions = phases.map {
            PetConversationPolicy.actionFor(PetConversationPolicy.cueFor(false, "idle", it))
        }
        assertEquals(listOf(null, null, "TALKING", null), actions)
        assertEquals("talking", PetConversationPolicy.cueFor(true, "thinking", "playing"))
        assertEquals("thinking", PetConversationPolicy.cueFor(true, "thinking", "idle"))
    }

    @Test
    fun unchangedExperimentalFrameRestsWithoutFreezingBreathOrFades() {
        assertTrue(PetDisplayPolicy.holdFrame("experimental_idle", true, false))
        assertFalse(PetDisplayPolicy.holdFrame("experimental_idle", false, false))
        assertFalse(PetDisplayPolicy.holdFrame("experimental_idle", true, true))
        for (effect in listOf("breath", "micro_idle", "think", "experimental_jelly")) {
            assertFalse(PetDisplayPolicy.holdFrame(effect, true, false))
        }
    }

    @Test
    fun levelChangesRetryAStandingMaskUnlessANewerSizeHasReplacedIt() {
        val gate = PetFrameGate()
        val started = mutableListOf<String>()
        gate.begin(true) { started.add("old colors") }
        gate.retryMaskIfCurrent { gate.begin(true) { started.add("updated colors") } }
        gate.complete()
        gate.begin(true) { started.add("new size") }
        gate.retryMaskIfCurrent { gate.begin(true) { started.add("obsolete") } }
        gate.complete()
        assertEquals(listOf("old colors", "updated colors", "new size"), started)
    }

    @Test
    fun slowDecodeDropsTickBacklogAndOnlyKeepsTheNewestTouchMask() {
        val gate = PetFrameGate()
        val started = mutableListOf<String>()
        gate.begin(false) { started.add("initial") }
        repeat(300) { gate.begin(false) { started.add("obsolete") } }
        gate.begin(true) { started.add("small") }
        gate.begin(true) { started.add("large") }
        assertEquals(listOf("initial"), started)
        gate.complete()
        gate.begin(false) { started.add("during mask") }
        assertEquals(listOf("initial", "large"), started)
        gate.complete()
        gate.begin(false) { started.add("current") }
        assertEquals(listOf("initial", "large", "current"), started)
        gate.begin(true) { started.add("after destroy") }
        gate.release()
        gate.complete()
        gate.begin(false) { started.add("late tick") }
        assertEquals(listOf("initial", "large", "current"), started)
    }
}
