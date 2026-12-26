package com.aicompanion.localfirst.pet

/** Pure interaction geometry copied from ds-local-pet/pet/interaction.py. */
object PetTouchRegions {
    /** Old square pet window inside the wider 16:9 drawing surface. */
    fun accepts(x: Float, y: Float, visualWidth: Int, oldWindowSize: Int): Boolean {
        if (visualWidth <= 0 || oldWindowSize <= 0) return false
        val left = (visualWidth - oldWindowSize) / 2f
        return x >= left && x < left + oldWindowSize && y >= 0f && y < oldWindowSize
    }

    fun classify(x: Float, y: Float, width: Int, height: Int): String {
        if (width <= 0 || height <= 0) return "body"
        val nx = x / width.toFloat()
        val ny = y / height.toFloat()
        if (nx !in 0f..1f || ny !in 0f..1f) return "body"
        if (nx in 0.27f..0.73f && ny in 0.20f..0.43f) return "face"
        if (nx in 0.14f..0.86f && ny in 0.02f..0.40f) return "head"
        if ((nx >= 0.72f || nx <= 0.24f) && ny in 0.45f..0.88f) return "tail"
        return "body"
    }
}

/** Display size and source-raster tier are independent but deliberately paired. */
object PetOverlaySizing {
    const val SMALL = "small"
    const val MEDIUM = "medium"
    const val LARGE = "large"

    fun normalized(value: String?): String = when (value) {
        SMALL, MEDIUM, LARGE -> value
        else -> MEDIUM
    }

    fun windowDp(size: String): Int = when (normalized(size)) {
        SMALL -> 112
        LARGE -> 200
        else -> 152
    }

    /** Full 16:9 clips need a wider drawing surface at the old pet height. */
    fun visualWidthDp(size: String): Int = (windowDp(size) * 16 + 4) / 9

    fun assetHeight(size: String): Int = when (normalized(size)) {
        SMALL -> 187
        LARGE -> 306
        else -> 238
    }

    fun badgeTopDp(size: String): Int = when (normalized(size)) {
        SMALL -> 9
        LARGE -> 30
        else -> 15
    }

    fun badgeEndDp(size: String): Int = when (normalized(size)) {
        SMALL -> 24
        LARGE -> 56
        else -> 36
    }
}

/** Pure release and persisted-mode contract shared by every pet motion region. */
object PetMotionPolicy {
    const val FREE = "free"
    const val EDGE = "edge"
    const val HALF_TOP = "half_top"
    const val HALF_BOTTOM = "half_bottom"
    const val HALF_LEFT = "half_left"
    const val HALF_RIGHT = "half_right"

    private val modes = setOf(
        FREE,
        HALF_TOP,
        HALF_BOTTOM,
        HALF_LEFT,
        HALF_RIGHT,
    )

    /** `edge` remains a read-only migration token; it is now free + dock state. */
    fun normalized(value: String?): String =
        if (value == EDGE) FREE else value?.takeIf(modes::contains) ?: FREE

    fun isHalf(value: String?): Boolean = normalized(value).startsWith("half_")

    /** Called only for an actual user drag release, never autonomous motion. */
    fun shouldDockAfterUserDrag(
        mode: String?,
        isThrow: Boolean,
        nearEdge: Boolean,
    ): Boolean = normalized(mode) == FREE && !isThrow && nearEdge

    /**
     * A throw needs sustained evidence, not one noisy last sample. A stable tail
     * always wins so a long, deliberate drag can still be placed gently.
     */
    fun shouldThrow(
        speedDpPerSecond: Float,
        recentTravelDp: Float,
        totalDisplacementDp: Float,
        tailStable: Boolean,
    ): Boolean = !tailStable &&
        speedDpPerSecond >= 650f &&
        recentTravelDp >= 30f &&
        totalDisplacementDp >= 48f
}

/** Pure bridge from durable chat/TTS state into the pet's expressive cue. */
object PetConversationPolicy {
    const val IDLE = "idle"
    const val THINKING = "thinking"
    const val TALKING = "talking"

    /** A lost foreground owner cannot leave the desktop pet speaking forever. */
    fun appSpeechLeaseExpired(phase: String, lastUpdateMs: Long, nowMs: Long): Boolean =
        phase == "playing" && lastUpdateMs > 0L && nowMs - lastUpdateMs > 8_000L

    fun cueFor(
        generationActive: Boolean,
        generationPhase: String?,
        ttsPhase: String?,
    ): String {
        if (ttsPhase == "playing") return TALKING
        if (!generationActive) return IDLE
        // Streaming a reply is still generation, not speech. Keeping it on the
        // thinking cue prevents a new-message arrival from looking like an
        // unsolicited side-to-side "talking" shake. Real TTS remains TALKING.
        return THINKING
    }

    fun actionFor(cue: String?): String? = when (cue) {
        THINKING -> "THINKING"
        TALKING -> "TALKING"
        else -> null
    }
}

/** A delayed health check must not bring back an entry while the screen is off. */
object PetDisplayPolicy {
    fun canShow(screenOff: Boolean, interactive: Boolean, deviceLocked: Boolean, keyguard: Boolean): Boolean =
        !screenOff && interactive && !deviceLocked && !keyguard

    // A still experimental pose needs no redraw between source frames.
    // Standard idle breathing, decorations and the last fade frame must advance.
    fun holdFrame(effect: String, sameFrame: Boolean, fading: Boolean): Boolean =
        sameFrame && !fading && effect == "experimental_idle"
}

/** UI-thread admission for one outstanding decode and a replaceable hit-mask request. */
internal class PetFrameGate {
    private var busy = false
    private var nextMask: (() -> Unit)? = null
    private var released = false

    fun begin(mask: Boolean, load: () -> Unit) {
        if (released) return
        if (busy) {
            if (mask) nextMask = { begin(true, load) }
            return
        }
        busy = true
        load()
    }

    // If levels changed in flight, retry the mask only when no newer size is waiting.
    fun retryMaskIfCurrent(load: () -> Unit) {
        if (!released && nextMask == null) nextMask = load
    }

    fun complete() {
        busy = false
        val next = nextMask
        nextMask = null
        next?.invoke()
    }

    fun release() {
        released = true
        nextMask = null
    }
}
