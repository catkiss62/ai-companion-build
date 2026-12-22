package com.aicompanion.localfirst

import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.file.Files
import java.util.UUID

class CompletedVideoCacheTest {
    @get:Rule val temp = TemporaryFolder()
    private val tasks get() = File(temp.root, "tasks")
    private val finished get() = File(temp.root, "finished")
    private val readable = mutableSetOf<String>()
    private val released = mutableListOf<String>()
    private var now = 500_000_000L
    private val ownership get() = VideoSourceOwnership(listOf(tasks, finished), readable::contains,
        { readable.add(it) }, { readable.remove(it); released.add(it) })
    private fun store(version: ((String) -> String?)? = null) = CompletedVideoCache(finished, tasks, ownership::clear, readable::contains,
        { from, to -> Files.createLink(to.toPath(), from.toPath()) }, { now }, 10, version)
    private fun task() = File(tasks, UUID.randomUUID().toString()).apply { mkdirs() }
    private fun video(bytes: Int, local: Boolean = false): File = task().apply {
        File(this, "video").writeBytes(ByteArray(bytes) { 7 })
        if (!local) File(this, "video.properties").writeText("complete=$bytes")
    }

    @Test fun retainsOnlyVideoAfterFinishingAndPrunesAgainstSurvivingRecords() {
        val task = video(7)
        File(task, "audio").writeText("audio")
        val cache = store()
        assertTrue(cache.retain(task.name, "", now, false, null))
        assertTrue(cache.retain(task.name, "", now, false, null))
        ownership.clear(task)
        val restored = store()
        val entry = restored.lookup(task.name, "")!!
        assertArrayEquals(ByteArray(7) { 7 }, File(entry.dir, "video").readBytes())
        assertFalse(File(entry.dir, "audio").exists())
        assertNull(restored.lookup(task.name, "other"))
        assertTrue(restored.prune("", emptySet()).isEmpty())
        assertFalse(entry.dir.exists())
    }

    @Test fun temporaryReviewSharesCapacityAndNeverExtendsEitherDeadline() {
        val first = video(2)
        val second = video(3)
        val draft = video(4)
        val from = now
        assertTrue(store().retain(first.name, "", now++, false, null))
        assertTrue(store().retain(second.name, "", now++, false, null))
        val until = from + CompletedVideoCache.reviewLifetimeMs
        assertFalse(store().retain(draft.name, "", now, false, null, now + CompletedVideoCache.reviewLifetimeMs + 1))
        assertTrue(store().retain(draft.name, "", now, false, null, until))
        ownership.clear(draft)
        assertNull(store().lookup(first.name, ""))
        assertEquals(until, store().lookup(draft.name, "")!!.expiresAt)
        now = until - 1
        assertNotNull(store().lookup(draft.name, ""))
        now = until
        assertNull(store().lookup(draft.name, ""))
        assertEquals(from + 1 + CompletedVideoCache.lifetimeMs, store().lookup(second.name, "")!!.expiresAt)
    }

    @Test fun originalDeadlineSurvivesRestartAccessAndRecovery() {
        val item = video(6, true)
        val done = now
        assertTrue(store().retain(item.name, "scope", done, true, null))
        now += CompletedVideoCache.lifetimeMs - 1
        assertNotNull(store().lookup(item.name, "scope"))
        now++
        assertNull(store().lookup(item.name, "scope"))
        assertFalse(store().retain(item.name, "scope", done, true, null))
        assertFalse(store().retain(item.name, "scope", now, true, null))
    }

    @Test fun totalBudgetAndCountEvictOldestAndOversizedFilePreservesExisting() {
        val cache = store()
        fun add(n: Int) = video(n).also { assertTrue(cache.retain(it.name, "", ++now, false, null)) }
        val first = add(3); val second = add(3)
        assertFalse(cache.retain(video(11).name, "", ++now, false, null))
        assertEquals(listOf(second.name, first.name), cache.prune().map { it.dir.name })
        val third = add(4)
        assertEquals(listOf(third.name, second.name), cache.prune().map { it.dir.name })
        val fourth = add(9)
        assertEquals(listOf(fourth.name), cache.prune().map { it.dir.name })
    }

    @Test fun copiedLocalMovieUsesOwnedBytesAndAnUnfinishedDownloadCannotEnter() {
        val incomplete = video(4)
        File(incomplete, "video.properties").writeText("complete=6")
        assertFalse(store().retain(incomplete.name, "", now, false, null))
        val local = video(6, true)
        assertTrue(store().retain(local.name, "", now, true, null))
        assertEquals(6L, store().lookup(local.name, "")!!.bytes)
    }

    @Test fun albumOwnerIsTransferredAcrossBothRootsAndReleasedExactlyOnce() {
        val uri = "content://test/picked"
        val original = task()
        val other = task()
        ownership.retain(uri, original)
        assertTrue(store().retain(original.name, "", now, true, null))
        assertEquals(0L, store().lookup(original.name, "")!!.bytes)
        ownership.clear(original)
        ownership.retain(uri, other)
        store().remove(original.name, "")
        assertTrue(uri in readable)
        assertTrue(released.isEmpty())
        ownership.clear(other)
        assertEquals(listOf(uri), released)
    }

    @Test fun changingTheVersionAtTheSameUriInvalidatesTheOldShare() {
        val uri = "content://test/editable"
        readable.add(uri)
        val local = task()
        ownership.retain(uri, local)
        File(local, "local-version").writeText("initial")
        var version = "initial"
        val cache = store { version }
        assertTrue(cache.retain(local.name, "", now, true, uri))
        assertTrue(cache.lookup(local.name, "") != null)
        version = "edited"
        assertNull(cache.lookup(local.name, ""))
    }

    @Test fun preexistingPermissionIsBorrowedAndRevocationIsAnImmediateMiss() {
        val uri = "content://test/external"
        readable.add(uri)
        val local = task()
        ownership.retain(uri, local)
        assertFalse(File(local, "local-grant").exists())
        val cache = store()
        assertTrue(cache.retain(local.name, "", now, true, null))
        assertEquals(uri, cache.lookup(local.name, "")!!.uri)
        ownership.clear(local)
        readable.remove(uri)
        assertNull(cache.lookup(local.name, ""))
        assertTrue(released.isEmpty())
    }

    @Test fun deletionDuringCommitRecoveryIsTerminalForThatTask() {
        val cache = store()
        val source = video(2)
        cache.remove(source.name, "scope", markCompletedTask = true)
        assertFalse(cache.retain(source.name, "scope", now, false, null))
        assertTrue(File(source, "video").exists())
    }

    @Test fun lateOldScopeCallsCannotRebindNewScopeOrMarkNewJob() {
        val gate = VideoCacheScope()
        gate.bind("")
        gate.replace("restored")
        gate.bind("")
        val cache = store()
        val next = video(4)
        if (gate.allows("")) cache.remove(next.name, "", markCompletedTask = true)
        assertTrue(gate.allows("restored"))
        assertTrue(cache.retain(next.name, "restored", now, false, null))
        if (gate.allows("")) cache.prune("", emptySet())
        assertNotNull(cache.lookup(next.name, "restored"))
    }

    @Test fun completingExpiryJobCannotCancelItsSuccessor() {
        val first = VideoCacheExpiryService.successor(null, 100L, emptyMap())!!
        val next = VideoCacheExpiryService.successor(first, 200L, mapOf(first to 100L))!!
        assertNotEquals(first, next)
        assertNull(VideoCacheExpiryService.successor(first, 200L, mapOf(next to 200L)))
        assertEquals(first, VideoCacheExpiryService.successor(next, 300L, mapOf(next to 200L)))
    }

    @Test fun newScopePurgesOldFilesWithoutTouchingActiveTaskOrExternalGrant() {
        val cache = store()
        val album = task(); val other = task()
        val uri = "content://test/shared"
        ownership.retain(uri, album)
        assertTrue(cache.retain(album.name, "old", now, true, null))
        ownership.retain(uri, other)
        ownership.clear(album)
        assertTrue(cache.prune("new").isEmpty())
        assertTrue(uri in readable)
        assertTrue(other.exists())
    }
}
