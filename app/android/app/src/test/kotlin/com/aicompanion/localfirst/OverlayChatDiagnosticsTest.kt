package com.aicompanion.localfirst

import android.os.Looper
import java.time.Duration
import java.util.concurrent.Executor
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.LooperMode

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [28])
@LooperMode(LooperMode.Mode.PAUSED)
class OverlayChatDiagnosticsTest {
    @Test fun delayedFatalKeepsEntryAndStackSymbolsButNoContentAndAlwaysDelegates() {
        val app = RuntimeEnvironment.getApplication()
        RuntimeDiagnosticStore.clear(app)
        val thread = Thread()
        val forwarded = mutableListOf<Throwable>()
        val original = Thread.UncaughtExceptionHandler { _, failure -> forwarded.add(failure) }
        thread.uncaughtExceptionHandler = original
        val trace = checkNotNull(OverlayChatDiagnostics.install(app, "message_notification:private-id", thread))
        trace.stage("ime_requested", true)
        trace.stopping("service_destroyed", true, Executor { it.run() })
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(42))
        assertSame(trace, thread.uncaughtExceptionHandler)
        val cause = IllegalStateException("private-editor").apply {
            stackTrace = arrayOf(
                StackTraceElement("android.widget.EditText", "onFocusChanged", "/private-name", 7),
                StackTraceElement("com.aicompanion.localfirst.OverlayBubbleService", "enterChatInputMode", "/private-name", 33),
            )
        }
        val failure = RuntimeException("private-wrapper", cause)
        trace.uncaughtException(thread, failure)
        assertSame(failure, forwarded.single())
        val report = RuntimeDiagnosticStore.snapshot(app)
        assertEquals(listOf("stopping_in_input", "ui_uncaught"), report.map { it["phase"] })
        val event = report.last()
        val fields = event["metadata"] as Map<*, *>
        assertEquals("message_notification", fields["operation"])
        assertEquals("ime_requested", fields["stage"])
        assertEquals("stopped_input", fields["state"])
        assertEquals("IllegalStateException", fields["failureType"])
        assertEquals("OverlayBubbleService.enterChatInputMode:33", fields["failureTarget"])
        assertFalse(report.toString().contains("private-"))
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(16))
        assertSame(original, thread.uncaughtExceptionHandler)
    }

    @Test fun aReplacementChatCannotLoseItsObserverOrChainIntoAnOldOne() {
        val app = RuntimeEnvironment.getApplication()
        RuntimeDiagnosticStore.clear(app)
        val thread = Thread()
        var delegated = 0
        val original = Thread.UncaughtExceptionHandler { _, _ -> delegated++ }
        thread.uncaughtExceptionHandler = original
        val old = checkNotNull(OverlayChatDiagnostics.install(app, "foreground_notification", thread))
        old.stopping("service_destroyed", false, Executor { it.run() })
        val next = checkNotNull(OverlayChatDiagnostics.install(app, "pet_double_tap_menu", thread))
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(16))
        assertSame(next, thread.uncaughtExceptionHandler)
        next.uncaughtException(thread, IllegalArgumentException())
        assertEquals(1, delegated)
        assertEquals("pet", (RuntimeDiagnosticStore.snapshot(app).single()["metadata"] as Map<*, *>)["operation"])
        next.detach()
        assertSame(original, thread.uncaughtExceptionHandler)
    }
}
