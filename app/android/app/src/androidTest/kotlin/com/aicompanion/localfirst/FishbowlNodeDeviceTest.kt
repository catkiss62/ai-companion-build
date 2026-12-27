package com.aicompanion.localfirst

import android.app.ActivityManager
import android.content.Context
import android.os.Handler
import android.os.HandlerThread
import android.os.Process
import android.os.SystemClock
import android.util.Base64
import androidx.test.platform.app.InstrumentationRegistry
import com.aicompanion.fishbowl.NodeConnection
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.net.URI
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.FutureTask
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** Offline, arm64 only. Run on a clean test installation with the app's
 * normal JNI payload. All model calls and island responses are fixtures. */
class FishbowlNodeDeviceTest {
    @Test fun bundledScriptsStartTurnCancelAndRestartInPrivateProcess() {
        val app = InstrumentationRegistry.getInstrumentation().targetContext.applicationContext
        val key = "device-test-" + UUID.randomUUID()
        val hash = MessageDigest.getInstance("SHA-256").digest(key.toByteArray())
            .joinToString("") { "%02x".format(it) }
        val home = app.noBackupFilesDir.resolve("fishbowl/state/$hash")
        try {
            val firstPid = Fixture(app, key).run(exercise = true)
            assertTrue(home.resolve("fishbowl-town/state.json").isFile)
            val nextPid = Fixture(app, key).run(exercise = false)
            assertNotEquals("Node must restart in a new process", firstPid, nextPid)
        } finally {
            home.deleteRecursively()
        }
    }

    private class Fixture(private val app: Context, private val key: String) {
        val thread = HandlerThread("fishbowl-test").apply { start() }
        val loop = Handler(thread.looper)
        val inbox = LinkedBlockingQueue<String>()
        val pipe = NodeConnection(app, key, loop, { inbox.add(it) }, { inbox.add("") })
        var next = 0
        var sent = 0
        var answered = 0
        var poll: String? = null
        var cancelled = false
        var turns = 0

        private fun execute(action: () -> Unit) {
            val task = FutureTask(action, Unit)
            loop.post(task)
            task.get(10, TimeUnit.SECONDS)
        }

        private fun emit(frame: JSONObject) {
            execute { pipe.send(frame.getString("id"), frame.toString()) }
        }

        fun run(exercise: Boolean): Int {
            try {
                execute { pipe.bind() }
                rpc("start", JSONObject("""{"ownerSid":"owner","fishId":"me","name":"小蓝","code":"fbo_mock","eventsAfter":410}"""))
                assertTrue(rpc("tools").getJSONArray("tools").length() >= 10)
                // Check while a real request pipe is bound, not after close().
                val manager = app.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
                val node = manager.runningAppProcesses.orEmpty().single {
                    it.uid == Process.myUid() && it.processName == "${app.packageName}:fishbowlJs"
                }
                assertNotEquals(Process.myPid(), node.pid)
                if (exercise) {
                    val owner = JSONObject("""{"owner":true,"messageId":"msg","effectId":"send"}""")
                    val peer = rpc("resolvePeer", JSONObject().put("context", owner).put("name", "秋天的雨"))
                    assertEquals("fish_9", peer.getString("id"))
                    rpc("invoke", JSONObject("""{"name":"fishbowl_town_friends","args":{"do":"phone","to":"fish_9","text":"下次有空见！"}}""")
                        .put("context", owner))
                    assertEquals(1, sent)
                    rpc("setMode", JSONObject().put("mode", "active"))
                    val end = SystemClock.elapsedRealtime() + 30_000
                    while (answered == 0 || poll == null) consume(end)
                    rpc("setMode", JSONObject().put("mode", "passive"))
                    assertTrue("long poll should be cancelled", cancelled)
                    assertEquals(1, answered)
                }
                rpc("close")
                return node.pid
            } finally {
                try { execute { pipe.close() } } finally { thread.quitSafely() }
            }
        }

        private fun rpc(method: String, data: JSONObject = JSONObject()): JSONObject {
            val id = "d-" + (++next)
            emit(JSONObject().put("type", "request").put("id", id).put("method", method)
                .put("data", data.put("__key", key).put("__origin", id)))
            val end = SystemClock.elapsedRealtime() + 30_000
            while (true) {
                val result = consume(end) ?: continue
                assertEquals(id, result.getString("id"))
                assertTrue(method, result.getBoolean("ok"))
                return result.getJSONObject("data")
            }
        }

        private fun consume(end: Long): JSONObject? {
            val remaining = end - SystemClock.elapsedRealtime()
            check(remaining > 0)
            val frame = JSONObject(requireNotNull(inbox.poll(remaining, TimeUnit.MILLISECONDS)))
            val id = frame.getString("id")
            when (frame.getString("type")) {
                "response" -> return frame
                "cancel" -> {
                    if (id == poll) cancelled = true
                    return null
                }
            }
            val data = frame.getJSONObject("data")
            assertEquals(key, data.getString("__key"))
            val result = if (frame.getString("method") == "model") {
                assertFalse(data.has("__origin"))
                JSONObject().put("text", """{"action":"none","next_wake":20}""")
            } else {
                val path = URI(data.getString("url")).path.substringAfter("/outside/")
                val payload = when (path) {
                    "bonds" -> """{"friends":[{"name":"秋天的雨","fish_id":"fish_9","friend":false}]}"""
                    "phone" -> if (data.getString("method") == "POST") {
                        val body = JSONObject(Base64.decode(data.getString("body"), Base64.DEFAULT).decodeToString())
                        assertEquals("fish_9", body.getString("to"))
                        assertEquals("下次有空见！", body.getString("text"))
                        assertTrue(data.has("__origin"))
                        sent++
                        """{"ok":true,"outcome":"sent"}"""
                    } else """{"on":true,"threads":[]}"""
                    "status" -> """{"fish_id":"me","town_name":"小蓝","state":"ready"}"""
                    "events" -> """{"items":[],"next":411}"""
                    "turns" -> {
                        assertFalse(data.has("__origin"))
                        if (++turns > 1) {
                            check(poll == null)
                            poll = id
                            return null
                        }
                        val deadline = System.currentTimeMillis() / 1000 + 90
                        """{"turns":[{"kind":"agency","turn_id":"a","deadline":$deadline,
                            "packet":{"as":"小蓝","ref":"agency:test","game":"agency","isle":{"within_s":90},
                            "messages":[{"role":"system","content":"模拟"},{"role":"user","content":"你好"}],
                            "reply":{"format":"json","max_chars":800}}}]}"""
                    }
                    "turns/a" -> {
                        assertFalse(data.has("__origin"))
                        answered++
                        """{"ok":true}"""
                    }
                    else -> """{"ok":true}"""
                }
                JSONObject().put("status", 200)
                    .put("body", Base64.encodeToString(payload.toByteArray(), Base64.NO_WRAP))
            }
            emit(JSONObject().put("type", "response").put("id", id).put("ok", true).put("data", result))
            return null
        }
    }
}
