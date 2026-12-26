package com.aicompanion.localfirst

/** Process-wide presentation identity; no inference or audio waits under its lock. */
object PlaybackSessionRegistry {
    private var lease = -1L
    private var host = ""
    private var message = ""
    private var phase = "idle"
    private var version = 0L
    // The overlay only posts a main-thread refresh. Never run rendering or
    // audio work here, since playback can advance on a worker thread.
    private var observer: (() -> Unit)? = null
    @Synchronized fun observeSpeech(listener: () -> Unit) { observer = listener }
    @Synchronized fun removeSpeechObserver(listener: () -> Unit) {
        if (observer === listener) observer = null
    }
    private fun changed() {
        version++
        observer?.invoke()
    }
    private var cue = 0L
    private var cueHost = ""
    private var cueParent: Long? = null
    private var cancelCue: (() -> Unit)? = null
    @Synchronized fun claimCue(hostId: String, parent: Long?, stop: () -> Unit): Long {
        if (parent != null) check(matches(parent)) { "stale_cue_parent" }
        cancelCue?.invoke()
        cue++; cueHost = hostId; cueParent = parent; cancelCue = stop
        return cue
    }
    @Synchronized fun currentCue(value: Long, parent: Long?): Boolean =
        value == cue && (parent == null || matches(parent))
    @Synchronized fun stopCue(hostId: String, value: Long?) {
        if (cueHost != hostId || value != null && cue != value) return
        cue++; cancelCue?.invoke(); cancelCue = null
    }
    @Synchronized fun claim(value: Long, hostId: String, messageId: String) {
        cue++; cancelCue?.invoke(); cancelCue = null
        lease = value; host = hostId; message = messageId; phase = "synthesizing"
        changed()
    }
    @Synchronized fun invalidate(value: Long) {
        if (lease != value) return
        lease = -1L; phase = "idle"
        if (cueParent == value) { cue++; cancelCue?.invoke(); cancelCue = null }
        changed()
    }
    // Compare the same local waveform without changing the saved motion setting.
    @Synchronized fun motionAudition(owner: Long?): Int =
        if (owner == null || owner != lease || lease < 0) 0 else when (message) {
            "deepseek-motion:original" -> 2
            "deepseek-motion:on" -> 1
            "deepseek-motion:off" -> -1
            else -> 0
        }
    @Synchronized fun validForTail(value: Long): Boolean = lease == value || lease == -1L
    @Synchronized fun matches(value: Long): Boolean = value == lease
    @Synchronized fun current(value: Long): Boolean = value == lease && phase != "idle"
    @Synchronized fun activeSpeech(): Long? = lease.takeIf { it >= 0 && phase != "idle" }
    @Synchronized fun ownsSpeech(value: Long, messageId: String): Boolean =
        value >= 0 && value == lease && phase != "idle" && messageId.isNotBlank() && message == messageId
    @Synchronized fun phase(value: Long, next: String) {
        if (value == lease && next != phase) { phase = next; changed() }
    }
    @Synchronized fun ownsHost(hostId: String): Long? = if (host == hostId && phase != "idle") lease else null
    @Synchronized fun snapshot(): Map<String, Any> = mapOf("lease" to lease, "host" to host,
        "message_id" to message, "phase" to phase, "version" to version)
}
