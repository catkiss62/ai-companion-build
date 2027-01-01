package com.aicompanion.localfirst

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class ValleyDecisionPolicyTest {
    private val policy = ValleyDecisionPolicy
    private data class Endpoint(val role: String)
    private val brain = Endpoint("background")
    private val ui = Endpoint("foreground")

    @Test fun foregroundTransitionsDoNotStealBackgroundWork() {
        val owner = policy.select(null, brain, ui)
        assertSame(brain, owner)
        assertSame(owner, policy.select(owner, brain, null))
        assertSame(owner, policy.select(owner, brain, Endpoint("foreground")))
    }

    @Test fun backgroundReadyCannotStealAnExistingForegroundSession() {
        val owner = policy.select(null, null, ui)
        assertSame(ui, owner)
        assertSame(owner, policy.select(owner, brain, ui))
        assertSame(brain, policy.select(null, brain, ui))
    }

    @Test fun losingOrReplacingTheEndpointInvalidatesIdentityEvenIfTheRoleIsUnchanged() {
        val replacement = Endpoint("background")
        assertSame(replacement, policy.select(brain, replacement, ui))
        assertSame(ui, policy.select(brain, null, ui))
        assertSame(brain, policy.select(ui, brain, null))
        assertNull(policy.select(brain, null, null))
        assertNull(policy.select<Endpoint>(null, null, null))
    }

    @Test fun onlyTheAgreedLeaseExtendsBothPeers() {
        val lease = policy.lease(9_000L)
        assertEquals(9_000L, lease)
        assertEquals(8_000L, policy.handshake(lease))
        assertEquals(4_000L, policy.handshake(policy.lease(0L)))
        for (advertised in listOf(0L, -1L, 4_000L, 9_001L, Long.MAX_VALUE)) {
            assertEquals(4_000L, policy.lease(advertised))
        }
        assertFalse(policy.live(100L, 4_100L, policy.lease(0L)))
        assertTrue(policy.live(100L, 4_100L, lease))
        assertTrue(policy.live(100L, 9_099L, lease))
        assertFalse(policy.live(100L, 9_100L, lease))
        assertFalse(policy.live(-1L, 0L, lease))
        assertFalse(policy.live(101L, 100L, lease))
    }

    @Test fun delayedPulseCanRecoverButCannotBackdateOrReviveAnExpiredSession() {
        val lease = policy.lease(9_000L)
        assertTrue(policy.acceptsPulse(100L, 6_000L, 9_099L, lease))
        assertFalse(policy.acceptsPulse(100L, 99L, 6_000L, lease))
        assertFalse(policy.acceptsPulse(100L, 6_001L, 6_000L, lease))
        assertFalse(policy.acceptsPulse(100L, 9_100L, 9_100L, lease))
        assertFalse(policy.acceptsPulse(100L, 9_900L, 10_000L, lease))
    }

    @Test fun stageRequiresTheExactEndpointRequestAndKnownCode() {
        fun record(source: Endpoint, code: Any?, id: String = "id") =
            policy.stage(brain, source, "id", mapOf("id" to id, "stage" to code))
        for (code in listOf(
            "send_ready", "stream_end", "return_ready", "denied", "bad_response",
            "source_changed", "dart_deadline", "call_failed",
        )) assertEquals(code, record(brain, code))
        assertEquals("dart_cancel", policy.cancelReceipt(true))
        assertEquals("no_active_request", policy.cancelReceipt(false))
        assertEquals("cancel_unconfirmed", policy.cancelReceipt(null))
        assertEquals("cancel_unconfirmed", policy.cancelReceipt("untrusted"))
        assertNull(record(brain, "dart_cancel"))
        assertNull(record(ui, "send_ready"))
        assertNull(record(Endpoint("background"), "send_ready"))
        assertNull(record(brain, "send_ready", "old"))
        assertNull(record(brain, "unexpected content"))
        assertNull(record(brain, 0L))
        assertNull(policy.stage(brain, brain, "id", "send_ready"))
    }

    @Test fun diagnosticFieldsAreAllowlistedAndRawIdsAreDropped() {
        val fp = "012345abcdef"
        for (key in listOf("taskFp", "requestFp", "epochFp")) {
            assertEquals(fp, policy.field(key, fp))
            assertNull(policy.field(key, "012345ABCDEF"))
            assertNull(policy.field(key, "012345abcdef0"))
            assertNull(policy.field(key, "d713b1ab-9751-4b7d-918c-c573152103f9"))
        }
        assertNull(policy.field("message", "private"))
        assertNull(policy.field("owner", "private"))
        assertNull(policy.field("remainingMs", -1L))
        assertEquals("background", policy.field("nextOwner", "background"))
        assertEquals(100L, policy.field("pulseAgeMs", 100L))
    }
}
