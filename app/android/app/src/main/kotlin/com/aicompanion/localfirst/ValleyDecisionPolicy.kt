package com.aicompanion.localfirst

/** Shared by the live Binder and its host-side regression tests. */
internal object ValleyDecisionPolicy {
    const val LEASE_MS = 9_000L
    private const val LEGACY_LEASE_MS = 4_000L

    // A foreground Flutter engine can appear or disappear while a background
    // game is waiting for a paid reply. Pin the live endpoint by identity.
    fun <T : Any> select(session: T?, brain: T?, ui: T?): T? =
        if (session != null && (session === brain || session === ui)) session else brain ?: ui

    // Both ends must opt in. A peer cannot negotiate an arbitrary timeout.
    fun lease(advertised: Long): Long =
        if (advertised == LEASE_MS) LEASE_MS else LEGACY_LEASE_MS

    fun handshake(lease: Long): Long = minOf(8_000L, lease)

    fun live(pulse: Long, now: Long, lease: Long): Boolean =
        pulse >= 0L && now >= pulse && now - pulse < lease

    fun acceptsPulse(previous: Long, stamp: Long, now: Long, lease: Long): Boolean =
        live(previous, now, lease) && stamp >= previous && stamp <= now

    // Acknowledgement is scoped to the closed call's callback. No claim
    // about remote billing or whether the upstream accepted the request.
    fun cancelReceipt(value: Any?): String = when (value) {
        true -> "dart_cancel"
        false -> "no_active_request"
        else -> "cancel_unconfirmed"
    }

    private val stages = setOf(
        "send_ready", "stream_end", "return_ready", "denied", "bad_response",
        "source_changed", "dart_deadline", "call_failed",
    )

    fun stage(endpoint: Any, source: Any, request: String, args: Any?): String? {
        if (source !== endpoint || args !is Map<*, *> || args["id"] != request) return null
        return (args["stage"] as? String)?.takeIf { it in stages }
    }

    // The diagnostic export is also consumed outside the app. Never forward
    // an arbitrary peer-supplied identifier, model response or exception text.
    private val fp = Regex("[0-9a-f]{12}")
    fun field(key: String, value: Any?): Any? = when (key) {
        "owner", "nextOwner", "changedEndpoint" -> when (value) {
            "foreground", "background", "none" -> value
            else -> null
        }
        "taskFp", "requestFp", "epochFp" -> (value as? String)?.takeIf { fp.matches(it) }
        "remainingMs", "pulseAgeMs", "observedAtMs", "leaseMs" ->
            (value as? Long)?.takeIf { it >= 0L }
        else -> null
    }
}
