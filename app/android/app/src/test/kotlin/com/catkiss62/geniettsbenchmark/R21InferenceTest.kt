package com.catkiss62.geniettsbenchmark

import java.util.concurrent.CancellationException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class R21InferenceTest {
    private class Handle(private val fail: Boolean = false) : AutoCloseable {
        var closes = 0
        override fun close() {
            closes++
            check(!fail) { "native close failed" }
        }
    }

    @Test
    fun cancellationClosesEveryAcquiredHandleOnce() {
        for (cancelAt in 0..5) {
            val opened = mutableListOf<Handle>()
            assertThrows(CancellationException::class.java) {
                InferenceResources().use { owner ->
                    fun acquire(): Handle {
                        val handle = owner.own(Handle())
                        opened.add(handle)
                        if (opened.lastIndex == cancelAt) throw CancellationException()
                        return handle
                    }
                    acquire() // partial fixture loading
                    val encoder = acquire()
                    val first = acquire()
                    owner.release(encoder)
                    val next = acquire()
                    owner.release(first)
                    owner.release(next)
                    val semantic = acquire()
                    acquire() // audio
                    owner.release(semantic)
                }
            }
            assertEquals(cancelAt + 1, opened.size)
            opened.forEach { assertEquals(1, it.closes) }
        }
    }

    @Test
    fun iterativeDecoderKeepsOnlyTheLiveResult() {
        val last = InferenceResources().use { owner ->
            var current = owner.own(Handle())
            repeat(500) {
                val next = owner.own(Handle())
                assertEquals(0, current.closes)
                owner.release(current)
                assertEquals(1, current.closes)
                current = next
            }
            current
        }
        assertEquals(1, last.closes)
    }

    @Test
    fun closeFailureStillReleasesSuccessorAndInputs() {
        val input = Handle()
        val current = Handle(fail = true)
        val next = Handle()
        assertThrows(IllegalStateException::class.java) {
            InferenceResources().use { owner ->
                owner.own(input)
                owner.own(current)
                owner.own(next)
                owner.release(current)
            }
        }
        for (handle in listOf(input, current, next)) assertEquals(1, handle.closes)
    }

    @Test
    fun warmMetricsAreSampledOnceButFailureObservesCurrentProcess() {
        var ms = 0L
        var reads = 0
        val policy = TtsCheckpointPolicy({ ms }) { ++reads }
        repeat(20) { assertEquals(1, policy.metrics()) }
        ms = 14_999L
        assertEquals(1, policy.metrics())
        ms = 15_000L
        assertEquals(2, policy.metrics())
        assertEquals(3, policy.metrics(failure = true))
        assertEquals(3, policy.metrics())
        ms = 1L
        assertEquals(4, policy.metrics())
    }

    @Test
    fun cancellationAndIntermediateStagesDoNotWriteButNativeEntryAndFailureDo() {
        for (stage in listOf("prepare_frontend_zh", "load_acoustic_models", "infer_en")) {
            assertTrue(TtsCheckpointPolicy.beforeNativeCall(stage))
        }
        for (stage in listOf("infer_ready_zh", "wav_encode", "generation_cancelled")) {
            assertFalse(TtsCheckpointPolicy.persist(TtsCheckpointPolicy.beforeNativeCall(stage), ""))
        }
        assertTrue(TtsCheckpointPolicy.persist(true, ""))
        assertTrue(TtsCheckpointPolicy.persist(false, "IllegalStateException"))
    }
}
