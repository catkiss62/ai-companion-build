package com.aicompanion.localfirst

import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.MotionEvent
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/** No extra thread or per-frame channel traffic. Measure main-loop lateness
 * and time already spent in the input queue. Never store touch coordinates. */
internal class ChatWindowProbe(messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "ai_companion/chat_window_trace")
    private val main = Handler(Looper.getMainLooper())
    private var token = 0L
    private var started = 0L
    private var due = 0L
    private var running = false
    private var lag = 0L
    private var lagAt = 0L
    private var touchLag = 0L
    private var touchAt = 0L
    private var touches = 0
    private val tick = object : Runnable {
        override fun run() {
            if (!running) return
            val now = SystemClock.uptimeMillis()
            measure(now)
            if (now - started >= 245000) { pause(); return }
            due = now + 120
            main.postAtTime(this, due)
        }
    }
    init {
        channel.setMethodCallHandler { call, result ->
            val id = (call.arguments as? Number)?.toLong() ?: 0L
            when (call.method) {
                "begin" -> {
                    pause()
                    token = id
                    lag = 0; lagAt = 0; touchLag = 0; touchAt = 0; touches = 0
                    started = SystemClock.uptimeMillis()
                    running = true
                    due = started + 120
                    main.postAtTime(tick, due)
                    result.success(System.currentTimeMillis())
                }
                "end" -> {
                    if (id != token) result.success(null)
                    else {
                        pause()
                        result.success(mapOf("maxLoopLagMs" to lag, "loopLagAtMs" to lagAt,
                            "touchCount" to touches, "maxInputQueueMs" to touchLag,
                            "inputDelayAtMs" to touchAt))
                    }
                }
                else -> result.notImplemented()
            }
        }
    }
    private fun measure(now: Long) {
        if (now - due > lag) { lag = now - due; lagAt = now - started }
    }
    fun touch(event: MotionEvent, now: Long) {
        if (!running || (event.actionMasked != MotionEvent.ACTION_DOWN &&
            event.actionMasked != MotionEvent.ACTION_UP && event.actionMasked != MotionEvent.ACTION_MOVE)) return
        touches++
        val wait = now - event.eventTime
        if (wait > touchLag) { touchLag = wait; touchAt = now - started }
    }
    fun pause() {
        if (running) measure(SystemClock.uptimeMillis())
        running = false
        main.removeCallbacks(tick)
    }
    fun dispose() { pause(); channel.setMethodCallHandler(null) }
}
