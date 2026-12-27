package com.aicompanion.localfirst

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class OverlayHistoricalProcessExitsTest {
    private val app = "private.package"
    private val reads = mutableListOf<Long>()
    private fun exit(reason: String, at: Long, suffix: String = "") =
        HistoricalProcessExits.Exit(app + suffix, reason, at, 7, 8, 900, 1000) {
            reads.add(at)
            mapOf("traceAt" to at)
        }

    private fun Map<String, Any>.fault(role: String) =
        (get("historicalLastAbnormalExits") as Map<*, *>)[role] as Map<*, *>

    @Test fun mainRestartRetainsItsActualCauseAndAnOlderFaultSeparately() {
        val report = HistoricalProcessExits.summarize(app, listOf(
            exit("package_updated", 40), exit("anr", 30), exit("native_crash", 20),
            exit("exit_self", 50, ":genie_tts"), exit("crash", 60, ":foreign"),
        ))
        assertEquals("package_updated", report["historicalExitReason"])
        assertEquals(40L, report["historicalExitAt"])
        assertEquals("app_process", report["historicalExitProcessRole"])
        assertEquals("exit_self", report["historicalTtsChildExitReason"])
        assertFalse(report.containsKey("traceAt"))
        val fault = report.fault("app_process")
        assertEquals("anr", fault["reason"])
        assertEquals(false, fault["isLatestExit"])
        assertEquals(mapOf("traceAt" to 30L), fault["sanitizedTrace"])
        assertEquals(listOf(30L), reads)
        assertFalse(report.toString().contains(app))
        assertFalse(report.toString().contains("foreign"))
    }

    @Test fun childOnlyRecordsPreserveRolesAndNeverConsumeTraces() {
        val report = HistoricalProcessExits.summarize(app, listOf(
            exit("exit_self", 60, ":singing"), exit("native_crash", 45, ":singing"),
            exit("anr", 40, ":slam_process"), exit("other", 35, ":genie_tts"),
            exit("crash", 30, ":slam_process"), exit("anr", 90, ":singing_clone"),
        ))
        assertFalse(report.containsKey("historicalExitAt"))
        assertEquals("other", report["historicalTtsChildExitReason"])
        assertEquals(60L, report["historicalSingingChildExitAt"])
        assertEquals("exit_self", report["historicalSingingChildExitReason"])
        assertEquals(7, report["historicalSlamChildExitStatus"])
        assertEquals("anr", report["historicalSlamChildExitReason"])
        assertEquals("native_crash", report.fault("singing_child")["reason"])
        assertEquals(40L, report.fault("slam_child")["at"])
        assertTrue(reads.isEmpty())
    }

    @Test fun currentNativeFaultIsReadOnceAndNotDuplicatedInHistory() {
        val report = HistoricalProcessExits.summarize(app, listOf(
            exit("native_crash", 35), exit("anr", 28), exit("anr", 42, ":slam_process"),
        ))
        assertEquals(listOf(35L), reads)
        assertEquals(35L, report["traceAt"])
        assertEquals(true, report.fault("app_process")["isLatestExit"])
        assertFalse(report.fault("app_process").containsKey("sanitizedTrace"))
        assertEquals(false, report["historicalExitDescriptionIncluded"])
        assertEquals(false, report["historicalExitTraceIncluded"])
    }

    @Test fun unknownAndOrdinaryStopsNeverSupplyCrashEvidence() {
        assertTrue(HistoricalProcessExits.summarize(app, emptyList()).isEmpty())
        val report = HistoricalProcessExits.summarize(app, listOf(
            exit("user_requested", 2), exit("signaled", 3, ":genie_tts"),
            exit("crash", 100, ":foreign"),
        ))
        assertFalse(report.containsKey("historicalLastAbnormalExits"))
        assertTrue(reads.isEmpty())
    }

    @Test fun anOlderLowMemoryExitKeepsItsOwnSampleAfterUserStop() {
        val report = HistoricalProcessExits.summarize(app, listOf(
            exit("low_memory", 10).copy(pssKb = 2000, rssKb = 3100),
            exit("user_stopped", 30),
        ))
        assertEquals(900L, report["historicalExitPssKb"])
        assertEquals(2000L, report.fault("app_process")["pssKb"])
        assertEquals(3100L, report.fault("app_process")["rssKb"])
        assertTrue(reads.isEmpty())
    }
}
