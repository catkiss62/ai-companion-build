package com.aicompanion.localfirst

import android.content.Context
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import com.aicompanion.fishbowl.NodeConnection
import com.aicompanion.fishbowl.NodeRoutes
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.util.IdentityHashMap

/**
 * Shared by the UI and companionBackgroundMain. The channel belongs to a
 * FlutterEngine, while the private process belongs to one binding/generation.
 * There is no island-specific tool catalog, message parser or replay path.
 */
internal object FishbowlChannel {
    private const val NAME = "ai_companion/fishbowl_js"
    private val main = Handler(Looper.getMainLooper())
    private val loop = Handler(HandlerThread("fishbowl-router").apply { start() }.looper)
    // Main thread only. An engineLifecycleListener covers normal teardown,
    // startup failures and OverlayBubbleService's explicit engine replacement.
    private val engines = IdentityHashMap<FlutterEngine, Client>()
    // Router thread only.
    private val clients = mutableSetOf<Client>()
    @Volatile private var current: Session? = null

    fun attach(app: Context, engine: FlutterEngine, background: Boolean) {
        if (engines.containsKey(engine)) return
        val client = Client(app.applicationContext, engine, background)
        engines[engine] = client
        engine.addEngineLifecycleListener(client)
    }

    fun detach(engine: FlutterEngine) {
        val client = engines.remove(engine) ?: return
        engine.removeEngineLifecycleListener(client)
        client.dispose()
    }

    private class Client(
        val app: Context,
        val engine: FlutterEngine,
        val background: Boolean,
    ) : FlutterEngine.EngineLifecycleListener {
        val channel = MethodChannel(engine.dartExecutor.binaryMessenger, NAME)
        @Volatile var disposed = false

        init {
            loop.post { clients.add(this) }
            channel.setMethodCallHandler { call, result ->
                if (call.method != "send" && call.method != "reset") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                loop.post {
                    if (disposed) return@post
                    try {
                        val string = call.arguments as String
                        if (call.method == "reset") {
                            current?.takeIf { it.key == string && it.closing === this }?.stop()
                        } else send(this, string)
                        result.success(null)
                    } catch (_: Exception) {
                        result.error("fishbowl_unavailable", null, null)
                    }
                }
            }
        }

        fun notify(method: String, payload: String, source: Session? = null) {
            main.post {
                if (!disposed && (source == null || source === current)) channel.invokeMethod(method, payload)
            }
        }

        private fun forget() {
            loop.post {
                clients.remove(this)
                val session = current ?: return@post
                if (clients.isEmpty() || session.routes.runner === this || session.closing === this) {
                    session.stop()
                } else {
                    session.routes.detach(this, session::cancel, session::reject)
                }
            }
        }

        fun dispose() {
            if (disposed) return
            disposed = true
            channel.setMethodCallHandler(null)
            forget()
        }

        override fun onEngineWillDestroy() {
            // Flutter is iterating its listeners here, so don't mutate that list.
            engines.remove(engine)
            dispose()
        }

        override fun onPreEngineRestart() {
            forget()
            loop.post { if (!disposed) clients.add(this) }
        }
    }

    private class Session(app: Context, val key: String) {
        val routes = NodeRoutes<Client>()
        var closing: Client? = null
        val pipe = NodeConnection(app, key, loop, ::receive, ::stop)

        fun cancel(id: String) {
            pipe.send(id, JSONObject().put("type", "cancel").put("id", id).toString(), cancel = true)
        }

        fun reject(id: String) {
            pipe.send(id, JSONObject().put("type", "response").put("id", id)
                .put("ok", false).put("error", "fishbowl_stale").toString())
        }

        private fun receive(text: String) {
            if (this !== current) return
            try {
                val frame = JSONObject(text)
                val id = frame.getString("id")
                val owner = when (frame.getString("type")) {
                    "response" -> routes.response(id)
                    "cancel" -> routes.cancelCallback(id)
                    "request" -> {
                        val data = frame.getJSONObject("data")
                        val origin = if (data.has("__origin")) data.getString("__origin") else null
                        val client = if (data.getString("__key") == key) routes.callback(id, origin) else null
                        if (client == null) reject(id)
                        client
                    }
                    else -> error("Invalid RPC")
                }
                owner?.notify("message", text, this)
            } catch (_: Exception) {
                stop()
            }
        }

        fun stop() {
            if (this !== current) return
            current = null
            pipe.close()
            clients.forEach { it.notify("disconnected", key) }
        }
    }

    private fun send(client: Client, text: String) {
        val frame = JSONObject(text)
        val id = frame.getString("id")
        require(id.isNotEmpty())
        when (val type = frame.getString("type")) {
            "request" -> {
                val data = frame.getJSONObject("data")
                val key = data.getString("__key")
                val method = frame.getString("method")
                require(key.isNotEmpty() && data.getString("__origin") == id)
                require(method != "setMode" || client.background)
                if (current?.key != key) {
                    require(method == "start")
                    current?.stop()
                    val created = Session(client.app, key)
                    current = created
                    try {
                        created.pipe.bind()
                    } catch (e: Exception) {
                        created.stop()
                        throw e
                    }
                }
                val session = requireNotNull(current)
                require(session.closing == null)
                session.routes.request(id, client, elect = method == "setMode")
                if (method == "close") session.closing = client
                try {
                    // Forward verbatim. Never rebuild a plugin payload from fields.
                    session.pipe.send(id, text)
                } catch (e: Exception) {
                    session.routes.cancelRequest(id, client)
                    throw e
                }
            }
            "response", "cancel" -> {
                val session = requireNotNull(current)
                if (type == "response") {
                    require(session.routes.reply(id, client) { session.pipe.send(id, text) })
                } else {
                    require(session.routes.cancelRequest(id, client))
                    session.pipe.send(id, text, cancel = true)
                }
            }
            else -> error("Unknown RPC")
        }
    }
}
