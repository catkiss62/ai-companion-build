package com.catkiss62.geniettsbenchmark

/** Only the objects returned by ORT belong here, never borrowed result views.
 * A decoder step keeps its input owner until the next result has been acquired.
 */
internal class InferenceResources : AutoCloseable {
    private val live = ArrayList<AutoCloseable>()

    fun <T : AutoCloseable> own(resource: T): T {
        live.add(resource)
        return resource
    }

    fun release(resource: AutoCloseable) {
        val index = live.indexOfLast { it === resource }
        check(index >= 0) { "Unowned inference resource" }
        live.removeAt(index).close()
    }

    override fun close() {
        // Cleanup must not mask a cancellation or skip later handles when
        // one native allocation has already failed.
        while (live.isNotEmpty()) {
            val resource = live.removeAt(live.lastIndex)
            runCatching { resource.close() }
        }
    }
}
