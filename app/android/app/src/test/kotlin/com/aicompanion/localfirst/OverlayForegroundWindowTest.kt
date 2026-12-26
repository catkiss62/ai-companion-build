package com.aicompanion.localfirst

import org.junit.After
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [28])
class OverlayForegroundWindowTest {
    private val app: android.app.Application get() = RuntimeEnvironment.getApplication()

    @After fun reset() {
        CompanionRuntimeState.markAccessibilityDisconnected(app, "cleanup")
        CurrentAppResolver.clearTrackedApp(app, "cleanup")
    }

    @Test fun disconnectExpiresBothWindowsAndOldCallbacksCannotReviveTheCandidate() {
        CompanionRuntimeState.markAccessibilityConnected(app)
        CurrentAppResolver.noteForegroundApp(app, "test.reader", "accessibility_interactive_window")
        assertEquals("test.reader", CompanionRuntimeState.foregroundWindowSnapshot()?.packageName)
        assertEquals(true, CurrentAppResolver.diagnosticStatus(app)["currentAppTrackerHasCandidate"])
        CompanionRuntimeState.markAccessibilityDisconnected(app, "unbound")
        CurrentAppResolver.noteForegroundApp(app, "test.reader", "accessibility_event")
        assertNull(CompanionRuntimeState.foregroundWindowSnapshot())
        assertEquals(false, CurrentAppResolver.diagnosticStatus(app)["currentAppTrackerHasCandidate"])
        CompanionRuntimeState.markAccessibilityConnected(app)
        assertNull(CompanionRuntimeState.foregroundWindowSnapshot())
        CurrentAppResolver.noteForegroundApp(app, "test.new", "accessibility_event")
        assertEquals("test.new", CompanionRuntimeState.foregroundWindowSnapshot()?.packageName)
    }

    @Test fun independentlyMeasuredUsageDoesNotDependOnAccessibility() {
        CompanionRuntimeState.markAccessibilityConnected(app)
        CurrentAppResolver.noteForegroundApp(app, "test.usage", "usage_events")
        CompanionRuntimeState.markAccessibilityDisconnected(app, "destroyed")
        assertEquals("test.usage", CompanionRuntimeState.foregroundWindowSnapshot()?.packageName)
        assertEquals(true, CurrentAppResolver.diagnosticStatus(app)["currentAppTrackerHasCandidate"])
    }
}
