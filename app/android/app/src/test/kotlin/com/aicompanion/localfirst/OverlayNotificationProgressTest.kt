package com.aicompanion.localfirst

import java.util.ArrayDeque
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class OverlayNotificationProgressTest {
    private class ClockedWriter(capacity: Int = 128) {
        val jobs = ArrayDeque<Runnable>()
        val events = NotificationEventQueue(Executor { jobs.addLast(it) }, capacity)
        val writes = mutableListOf<String>()
        fun post(key: String?, progress: Boolean, ms: Long, label: String): Boolean =
            events.offer(key, progress, ms) { writes.add(label) }
        fun flush() {
            assertEquals(1, jobs.size)
            jobs.removeFirst().run()
            assertTrue(jobs.isEmpty())
        }
    }

    @Test fun repeatedTransportRetainsTransitionsRepostsAndMessages() {
        val f = ClockedWriter()
        fun push(at: Long, state: String?, key: String? = "player") =
            f.events.offer(key, false, at, state) { f.writes.add(state ?: "message") }
        assertTrue(push(0, "playing"))
        repeat(200) { assertFalse(push(1L + it, "playing")) }
        assertTrue(push(60_000, "playing"))
        assertTrue(push(60_001, "paused"))
        assertTrue(push(60_002, "playing"))
        assertTrue(push(60_003, "playing", "other"))
        f.events.removed("player")
        assertTrue(push(60_004, "playing"))
        f.events.disconnected()
        assertTrue(push(60_005, "playing"))
        repeat(2) { assertTrue(push(60_006, null)) }
        repeat(2) { assertTrue(push(60_007, "playing", "")) }
        f.flush()
        assertEquals(11, f.writes.size)
        assertTrue(push(60_008, "playing"))
        f.events.freeze("restore") {}
        f.events.release("restore")
        assertTrue(push(60_009, "playing"))
        f.flush()
        assertEquals(12, f.writes.size)
    }

    private fun active(
        summary: String = "正在下载文件", packageName: String = "example.browser",
        category: String? = "progress", ongoing: Boolean = true, hasMessages: Boolean = false,
        group: Boolean = false, current: Int = 10, max: Int = 100, indeterminate: Boolean = false,
        channelId: String? = null,
    ) = DownloadProgress.active(
        packageName, summary, category, ongoing, hasMessages, group, current, max, indeterminate, channelId,
    )

    @Test fun chatSkipsOnlyDiagnosticRootReadsWithoutConsumingTheNextProbe() {
        val gate = AccessibilityEventLoadShedder()
        for (now in 0L..5_000L step 500L) {
            assertFalse(gate.shouldProbeRoot(now, windowChanged = false, chatExpanded = true))
            assertFalse(gate.shouldProbeRoot(now, windowChanged = true, chatExpanded = true))
            assertTrue(gate.shouldProbeWindows(now))
        }
        assertTrue(gate.shouldProbeRoot(5_001L, windowChanged = false))
    }

    @Test fun sampledProgressCannotStealTheWakeForOrdinaryMessages() {
        val f = ClockedWriter()
        val wake = mutableListOf<String>()
        fun post(id: String, active: Boolean, ms: Long, label: String) {
            f.events.offer(id, active, ms) { intermediate ->
                f.writes.add(label)
                if (!intermediate) wake.add(label)
            }
        }
        post("d", true, 0, "start")
        repeat(2_999) { post("d", true, it + 1L, "suppressed") }
        post("d", true, 3_000, "progress")
        post("m", false, 3_001, "message")
        post("d", false, 3_002, "done")
        post("d", true, 3_003, "restart")
        f.flush()
        assertEquals(listOf("start", "progress", "message", "done", "restart"), f.writes)
        assertEquals(listOf("start", "message", "done", "restart"), wake)
    }

    @Test fun onlyStructuredOngoingDownloadsAreSamples() {
        assertTrue(active())
        assertTrue(active("Downloading file", category = null))
        assertTrue(active("file.apk", "com.android.providers.downloads"))
        assertFalse(active("upload 10%"))
        assertFalse(active("uploading from downloads"))
        assertTrue(active("file.apk · 10 MB / 20 MB", channelId = "downloads"))
        assertTrue(active("file.apk · 10 MB / 20 MB", channelId = "browser.download-progress"))
        assertFalse(active("file.apk · 10 MB / 20 MB", channelId = "other"))
        assertFalse(active("file.apk · 10 MB / 20 MB", channelId = "nondownloads"))
        assertFalse(active("file.apk · 10 MB / 20 MB", channelId = "downloads", category = "msg"))
        assertFalse(active("下载 10%", current = -1))
        assertFalse(active(max = 0))
        assertFalse(active(indeterminate = true))
        assertFalse(active(ongoing = false))
        assertFalse(active(current = 100))
        assertFalse(active(category = "msg"))
        assertFalse(active(category = "email"))
        assertFalse(active(category = "err"))
        assertFalse(active(hasMessages = true))
        assertFalse(active(group = true))
        for (status in listOf("完成", "成功", "失败", "暂停", "取消", "等待", "100%", "failed", "completed")) {
            assertFalse(status, active("下载 $status"))
        }
    }

    @Test fun perKeySamplingPreservesFirstFinalAndEveryOrdinaryEventInOrder() {
        val f = ClockedWriter()
        assertTrue(f.post("a", true, 0, "first"))
        repeat(2_999) { assertFalse(f.post("a", true, it + 1L, "burst")) }
        assertTrue(f.post("b", true, 2_999, "second file"))
        assertTrue(f.post("a", true, 3_000, "sample"))
        assertTrue(f.post("m", false, 3_001, "message"))
        assertTrue(f.post("m", false, 3_001, "message"))
        assertTrue(f.post("a", false, 3_002, "done"))
        assertTrue(f.post("a", true, 3_003, "reused"))
        assertTrue(f.post("b", false, 3_004, "failure"))
        assertTrue(f.writes.isEmpty())
        f.flush()
        assertEquals(
            listOf("first", "second file", "sample", "message", "message", "done", "reused", "failure"),
            f.writes,
        )
    }

    @Test fun slowStoreKeepsOneNewestSampleAndMovesItAfterInterveningMessages() {
        val f = ClockedWriter()
        f.post("a", true, 0, "first")
        f.post("a", true, 3_000, "old")
        f.post("b", false, 4_000, "message")
        repeat(100) { f.post("a", true, 6_000L + 3_000L * it, "sample $it") }
        f.flush()
        assertEquals(listOf("first", "message", "sample 99"), f.writes)
        assertFalse(f.post("a", true, 303_001, "suppressed after drain"))
        f.events.removed("a")
        assertTrue(f.post("a", true, 303_002, "after removal"))
        f.events.disconnected()
        assertTrue(f.post("a", true, 303_003, "after reconnect"))
        f.flush()
        assertEquals(listOf("after removal", "after reconnect"), f.writes.takeLast(2))
    }

    @Test fun capacityPrefersMessagesAndTerminalEventsWithoutBlockingTheCaller() {
        val f = ClockedWriter(3)
        f.post("a", true, 0, "first")
        f.post("a", true, 3_000, "sample")
        f.post("b", false, 3_010, "message")
        assertTrue(f.post("a", false, 3_020, "done"))
        assertFalse(f.post("c", true, 3_030, "excess progress"))
        assertTrue(f.writes.isEmpty())
        f.flush()
        assertEquals(listOf("first", "message", "done"), f.writes)
    }

    @Test fun restoreEvictsOldWorkWaitsForInFlightAndRequiresMatchingRelease() {
        val f = ClockedWriter()
        f.events.offer("a", true, 0) {
            f.writes.add("started")
            f.events.freeze("one") { f.writes.add("ready") }
            f.writes.add("finished")
        }
        f.post("m", false, 1, "must not cross")
        f.flush()
        assertEquals(listOf("started", "finished", "ready"), f.writes)
        f.events.freeze("two") { f.writes.add("second ready") }
        f.events.release("one")
        assertFalse(f.post("m", false, 2, "while frozen"))
        f.events.release("wrong")
        assertFalse(f.post("m", false, 3, "wrong attempt"))
        f.events.release("two")
        assertTrue(f.post("a", true, 4, "new first"))
        f.flush()
        assertEquals(listOf("started", "finished", "ready", "second ready", "new first"), f.writes)
    }

    @Test fun aFullQueueOfProgressCannotDisplaceAnOrdinaryMessage() {
        val f = ClockedWriter(3)
        repeat(3) { f.post("file$it", true, it.toLong(), "first $it") }
        assertTrue(f.post("chat", false, 4, "message"))
        assertTrue(f.post("file1", false, 5, "failed"))
        f.flush()
        assertEquals(listOf("first 2", "message", "failed"), f.writes)
    }

    @Test(timeout = 8_000L) fun waitingForARealWorkerDoesNotHoldTheOfferLock() {
        val pool = Executors.newSingleThreadExecutor()
        val queue = NotificationEventQueue(pool)
        val started = CountDownLatch(1)
        val finish = CountDownLatch(1)
        val ready = CountDownLatch(1)
        val writes = mutableListOf<String>()
        try {
            queue.offer("key", true, 0) {
                started.countDown()
                finish.await()
                writes.add("before")
            }
            assertTrue(started.await(2, TimeUnit.SECONDS))
            assertTrue(queue.offer("chat", false, 1) { writes.add("queued") })
            queue.freeze("attempt") { ready.countDown() }
            assertEquals(1L, ready.count)
            assertFalse(queue.offer("chat", false, 2) { writes.add("frozen") })
            finish.countDown()
            assertTrue(ready.await(2, TimeUnit.SECONDS))
            assertEquals(listOf("before"), writes)
        } finally {
            finish.countDown()
            pool.shutdownNow()
        }
    }

    @Test fun oneBrokenEventDoesNotStopTheWorker() {
        val f = ClockedWriter()
        f.events.offer("m", false, 0) { error("synthetic interruption") }
        f.post("m", false, 1, "next")
        f.flush()
        assertEquals(listOf("next"), f.writes)
    }
}
