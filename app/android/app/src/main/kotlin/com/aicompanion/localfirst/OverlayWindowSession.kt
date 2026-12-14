package com.aicompanion.localfirst

/** Instance-owned lifetime; a replacement Service cannot revive old callbacks. */
class OverlayWindowSession {
    var alive = true
        private set
    var windowEpoch = 0L
        private set

    // A keyboard callback may be stale even inside the same chat window.
    private var inputEpoch = 0L
    fun invalidateInput(): Long = ++inputEpoch
    fun matchesInput(epoch: Long): Boolean = alive && inputEpoch == epoch
    fun invalidateWindow(): Long {
        invalidateInput()
        return ++windowEpoch
    }
    fun matches(epoch: Long): Boolean = alive && epoch == windowEpoch
    fun destroy() {
        alive = false
        invalidateWindow()
    }
}
