package com.aicompanion.fishbowl

/** One instance per process generation. No engine may claim a different
 * engine's response, and an expired owner route never falls back to the bot. */
class NodeRoutes<T : Any> {
    private val requests = mutableMapOf<String, T>()
    private val callbacks = mutableMapOf<String, T>()
    var runner: T? = null
        private set

    fun request(id: String, engine: T, elect: Boolean) {
        require(id !in requests)
        if (elect) {
            require(runner == null || runner === engine)
            runner = engine
        }
        requests[id] = engine
    }

    fun response(id: String): T? = requests.remove(id)

    fun callback(id: String, origin: String?): T? {
        require(id !in callbacks)
        val owner = if (origin == null) runner else requests[origin]
        if (owner != null) callbacks[id] = owner
        return owner
    }

    fun cancelCallback(id: String): T? = callbacks.remove(id)

    fun cancelRequest(id: String, engine: T): Boolean =
        requests[id] === engine && requests.remove(id) != null

    fun reply(id: String, engine: T, enqueue: () -> Unit = {}): Boolean {
        if (callbacks[id] !== engine) return false
        // Keep ownership if frame validation fails. Dart can then resolve the
        // original Node promise with its compact error instead of losing it.
        enqueue()
        callbacks.remove(id)
        return true
    }

    fun detach(engine: T, cancel: (String) -> Unit, reject: (String) -> Unit) {
        requests.filterValues { it === engine }.keys.forEach { requests.remove(it); cancel(it) }
        callbacks.filterValues { it === engine }.keys.forEach { callbacks.remove(it); reject(it) }
        if (runner === engine) runner = null
    }
}
