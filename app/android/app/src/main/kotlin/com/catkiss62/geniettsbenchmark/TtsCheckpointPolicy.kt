package com.catkiss62.geniettsbenchmark

/** Used by the single-owner speech process. Keep a crash breadcrumb before
 * native inference and fresh evidence on every terminal result. Intermediate
 * metadata still accumulates in memory until the next persisted stage.
 */
internal class TtsCheckpointPolicy<T : Any>(
    private val elapsedMs: () -> Long,
    private val collect: () -> T,
) {
    private var sampledAt = 0L
    private var sample: T? = null

    @Synchronized
    fun metrics(failure: Boolean = false): T {
        val time = elapsedMs()
        val previous = sample
        if (!failure && previous != null && time - sampledAt in 0L until 15_000L) return previous
        return collect().also {
            sampledAt = time
            sample = it
        }
    }

    companion object {
        fun beforeNativeCall(stage: String): Boolean =
            stage.startsWith("prepare_frontend_") || stage == "load_acoustic_models" ||
                (stage.startsWith("infer_") && !stage.startsWith("infer_ready_"))

        fun persist(durable: Boolean, failure: String): Boolean = durable || failure.isNotEmpty()
    }
}
