package com.aicompanion.fishbowl

import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.ByteArrayInputStream
import java.security.MessageDigest

class NodePipeTest {
    @get:Rule val tmp = TemporaryFolder()

    @Test fun onlyOneRunnerAndNoOwnerFallback() {
        val routes = NodeRoutes<Any>()
        val main = Any()
        val background = Any()
        assertNull(routes.callback("n0", null))
        routes.request("d1", background, elect = true)
        assertSame(background, routes.response("d1"))
        routes.request("d2", main, elect = false)
        assertSame(main, routes.callback("n1", "d2"))
        assertSame(background, routes.callback("n2", null))
        assertFalse(routes.reply("n1", background))
        assertFalse(routes.cancelRequest("d2", background))
        assertTrue(routes.reply("n1", main))
        assertFalse(routes.reply("n1", main))
        assertSame(main, routes.response("d2"))
        assertNull(routes.callback("n3", "d2"))
        assertSame(background, routes.cancelCallback("n2"))
        assertFalse(routes.reply("n2", background))
        assertThrows(IllegalArgumentException::class.java) { routes.request("d3", main, true) }
    }

    @Test fun failedEnqueueAllowsExactlyOneCompactFailureFromSameOwner() {
        val routes = NodeRoutes<Any>()
        val owner = Any()
        routes.request("d", owner, true)
        routes.callback("n", "d")
        assertThrows(IllegalArgumentException::class.java) {
            routes.reply("n", owner) { throw IllegalArgumentException("frame too large") }
        }
        var delivered = 0
        assertFalse(routes.reply("n", Any()) { delivered++ })
        assertTrue(routes.reply("n", owner) { delivered++ })
        assertFalse(routes.reply("n", owner) { delivered++ })
        assertEquals(1, delivered)
    }

    @Test fun closingOneEngineCancelsOnlyItsWork() {
        val routes = NodeRoutes<Any>()
        val main = Any()
        val bg = Any()
        routes.request("b", bg, true)
        routes.request("a", main, false)
        routes.callback("n1", "a")
        routes.callback("n2", null)
        val cancelled = mutableListOf<String>()
        val rejected = mutableListOf<String>()
        routes.detach(main, { cancelled.add(it) }, { rejected.add(it) })
        assertEquals(listOf("a"), cancelled)
        assertEquals(listOf("n1"), rejected)
        assertNull(routes.response("a"))
        assertFalse(routes.reply("n1", main))
        assertSame(bg, routes.runner)
        assertTrue(routes.reply("n2", bg))
        assertSame(bg, routes.response("b"))
        val next = NodeRoutes<Any>()
        assertNull(next.callback("n3", "a"))
        assertNull(next.callback("n4", null))
    }

    @Test fun framesAreUtf8AcrossBufferBoundaries() {
        val first = "a".repeat(32767) + "鲸鱼🐟"
        val second = "下一行"
        val events = mutableListOf<String>()
        readFrames("$first\n$second\nincomplete".byteInputStream()) { events += it }
        assertEquals(listOf(first, second), events)
    }

    @Test fun unboundedPacketCannotReachRouter() {
        assertThrows(IllegalStateException::class.java) {
            readFrames(ByteArrayInputStream(ByteArray(MAX_BYTES))) { fail("Oversized packet") }
        }
    }

    @Test fun installUsesSignedManifestAndPreservesOnlyState() {
        val root = tmp.newFolder()
        val state = root.resolve("state/epoch/sentinel")
        state.parentFile!!.mkdirs()
        state.writeText("private")
        val content = "export default '岛'".toByteArray()
        val hash = MessageDigest.getInstance("SHA-256").digest(content)
            .joinToString("") { "%02x".format(it) }
        fun install(path: String, bytes: ByteArray) = ScriptAssets.install(root) {
            if (it == "manifest.sha256") "$hash  $path".toByteArray() else bytes
        }
        val path = "island_host/entry.mjs"
        install(path, content)
        val stale = root.resolve("code/leftover.js").apply { writeText("stale") }
        assertArrayEquals(content, install(path, content).readBytes())
        assertFalse(stale.exists())
        assertThrows(IllegalStateException::class.java) { install(path, byteArrayOf()) }
        assertThrows(IllegalArgumentException::class.java) { install("../state/epoch/sentinel", content) }
        assertEquals("private", state.readText())
    }
}
