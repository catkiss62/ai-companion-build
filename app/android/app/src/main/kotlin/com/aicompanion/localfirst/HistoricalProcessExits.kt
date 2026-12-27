package com.aicompanion.localfirst

/** Only explicitly declared process roles may cross the diagnostic bridge. */
internal object HistoricalProcessExits {
    data class Exit(
        val process: String?,
        val reason: String,
        val at: Long,
        val status: Int,
        val importance: Int,
        val pssKb: Long,
        val rssKb: Long,
        val sanitizedTrace: () -> Map<String, Any> = { emptyMap() },
    )

    private val failures = setOf(
        "crash", "native_crash", "anr", "initialization_failure", "low_memory",
        "excessive_resource", "freezer", "dependency_died",
    )
    private val traceReasons = setOf("anr", "native_crash")

    fun summarize(packageName: String, exits: List<Exit>): Map<String, Any> {
        val result = mutableMapOf<String, Any>()
        val faults = mutableMapOf<String, Any>()
        fun append(suffix: String, role: String, prefix: String) {
            val records = exits.filter { it.process == packageName + suffix }
            val last = records.maxByOrNull { it.at } ?: return
            result[prefix + "Reason"] = last.reason
            result[prefix + "At"] = last.at
            result[prefix + "Status"] = last.status
            // The existing restart and attachment correlations always refer to
            // the actual latest main exit, even when it was a normal update.
            if (suffix.isEmpty()) {
                result["historicalExitImportance"] = last.importance
                result["historicalExitProcessRole"] = role
                result["historicalExitPssKb"] = last.pssKb
                result["historicalExitRssKb"] = last.rssKb
                result["historicalExitDescriptionIncluded"] = false
                result["historicalExitTraceIncluded"] = false
                if (last.reason in traceReasons) result.putAll(last.sanitizedTrace())
            }
            // Do not infer a crash from an ordinary child stop or SIGKILL.
            val fault = records.filter { it.reason in failures }.maxByOrNull { it.at } ?: return
            val evidence = mutableMapOf<String, Any>(
                "reason" to fault.reason, "at" to fault.at, "status" to fault.status,
                "importance" to fault.importance, "pssKb" to fault.pssKb, "rssKb" to fault.rssKb,
                "isLatestExit" to (fault === last),
            )
            if (suffix.isEmpty() && fault !== last && fault.reason in traceReasons) {
                evidence["sanitizedTrace"] = fault.sanitizedTrace()
            }
            faults[role] = evidence
        }
        append("", "app_process", "historicalExit")
        append(":genie_tts", "tts_child", "historicalTtsChildExit")
        append(":singing", "singing_child", "historicalSingingChildExit")
        append(":slam_process", "slam_child", "historicalSlamChildExit")
        if (faults.isNotEmpty()) result["historicalLastAbnormalExits"] = faults
        return result
    }
}
