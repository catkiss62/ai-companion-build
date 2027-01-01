package com.aicompanion.localfirst

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Test

class ValleyFishingChannelTest {
    private val signer = "aebb5cb0b20c1c5dc54842b7f36bcc477331c35a33fff30f76dd10e385409764"
        .chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    private fun checkPeer(
        digest: ByteArray = signer, owner: String = "cn.littlewhale.valley.game",
        uid: Int = 10123, authority: String = "cn.littlewhale.valley.game.fishing",
        permission: String? = "cn.littlewhale.valley.game.permission.READ_FISHING",
        exported: Boolean = true, grants: Boolean = false,
    ) = ValleyFishingContract.checkPeer(digest, 10123, owner, uid, authority, permission, exported, grants)

    private fun denied(code: String, block: () -> Unit) {
        val failure = assertThrows(ValleyReadFailure::class.java) { block() }
        assertEquals(code, failure.code)
    }

    @Test fun resultTimesAreOptionalBoundedAndScopedToPersonalResults() {
        val row = mapOf("topic" to "results", "status" to "ok", "savedAt" to 100L)
        fun attach(times: LongArray?) = ValleyFishingContract.withResultTimes(row, times)
        assertEquals(listOf(0L, 99L, 100L), attach(longArrayOf(0, 99, 100))["resultTimes"])
        assertNull(row["resultTimes"])
        denied("unsupported_version") { attach(null) }
        denied("unsupported_version") { attach(longArrayOf(-1)) }
        denied("unsupported_version") { attach(longArrayOf(101)) }
        denied("unsupported_version") { attach(LongArray(6)) }
        denied("unsupported_version") { attach(LongArray(0)) }
        denied("unsupported_version") {
            ValleyFishingContract.withResultTimes(row + ("topic" to "chat"), longArrayOf(1))
        }
    }

    @Test fun onlyCurrentSignerAndExpectedReadOnlyOwnerQualify() {
        checkPeer()
        denied("untrusted_provider") { checkPeer(digest = signer.reversedArray()) }
        denied("untrusted_provider") { checkPeer(owner = "cn.littlewhale.valley.game.copy") }
        denied("untrusted_provider") { checkPeer(uid = 10124) }
        denied("untrusted_provider") { checkPeer(authority = "com.example.fishing") }
        denied("untrusted_provider") { checkPeer(permission = null) }
        denied("untrusted_provider") { checkPeer(exported = false) }
        denied("untrusted_provider") { checkPeer(grants = true) }
    }

    private val columns = arrayOf(
        "version", "status", "gameVersion", "saveId", "branch", "residentId", "revision",
        "savedAt", "day", "time", "seq", "at", "outcome", "landed", "itemId", "itemName", "sizeCm", "eventSavedAt",
    )

    private fun read(
        values: Map<String, Any?>, names: Array<String> = columns, count: Int = 1,
    ) = ValleyFishingContract.row(count, names) { values[names[it]] }

    private val caught = mapOf<String, Any?>(
        "version" to 1L, "status" to "ok", "gameVersion" to "0.2.0",
        "saveId" to "ddcb916f-d2b2-4f05-9884-b76a8205ad8e", "branch" to "a362239c-47b5-4dca-be99-6959d1438873",
        "residentId" to "whale", "revision" to "71c3c1d2-deed-4d0d-8a6c-821edfe00dc8",
        "savedAt" to 1800000009000L, "day" to 1L, "time" to 450L, "seq" to 2L, "at" to 407L,
        "outcome" to "caught", "landed" to 0L, "itemId" to "carp", "itemName" to "鲫鱼",
        "sizeCm" to 12L, "eventSavedAt" to 1800000001000L,
    )

    @Test fun preservesSizeTimestampsAndFalseLandedRegardlessOfOrder() {
        assertEquals(caught, read(caught, columns.reversedArray()))
        val noBite = caught + mapOf("outcome" to "empty", "itemName" to null, "itemId" to null, "sizeCm" to null)
        val row = read(noBite)
        assertEquals("ok", row["status"])
        assertEquals("empty", row["outcome"])
        assertNull(row["sizeCm"])
        assertEquals(18, row.size)
    }

    @Test fun downgradeOnlyOnExplicitLegacyUriRejection() {
        val attempts = mutableListOf<String>()
        fun query(failure: Exception? = null, topic: String? = null) =
            ValleyFishingContract.open(topic) { endpoint ->
                attempts.add(endpoint)
                if (failure != null && endpoint != "v1/latest") throw failure
                endpoint
            }
        assertEquals(true to "v3/latest", query())
        assertEquals(false to "v2/diary", query(topic = "diary"))
        assertEquals(false to "v1/latest", query(IllegalArgumentException("Fixed query only")))
        assertEquals(listOf("v3/latest", "v2/diary", "v3/latest", "v1/latest"), attempts)
        attempts.clear()
        assertThrows(SecurityException::class.java) { query(SecurityException()) }
        assertThrows(IllegalArgumentException::class.java) { query(IllegalArgumentException("bad row")) }
        assertThrows(IllegalArgumentException::class.java) {
            query(IllegalArgumentException("Fixed query only"), "chat")
        }
        val empty = ValleyFishingContract.open(null) { attempts.add(it); null }
        assertEquals(true to null, empty)
        assertEquals(listOf("v3/latest","v3/latest","v2/chat","v3/latest"), attempts)
    }

    @Test fun castOriginIsOptionalButNeverSplitOrInferredFromTheSave() {
        val names = columns + arrayOf("origin","occurredAt")
        fun projected(values: Map<String,Any?>) =
            ValleyFishingContract.row(1,names,withOrigin = true) { values[names[it]] }
        val old = caught + ("version" to 3L)
        assertEquals(caught, projected(old))
        val at = 1800000000000L
        for (origin in listOf("manual","auto","takeover")) {
            val pair = mapOf("origin" to origin,"occurredAt" to at)
            assertEquals(caught + pair, projected(old + pair))
        }
        val sample = old + mapOf("origin" to "auto","occurredAt" to at)
        for (change in listOf(
            "origin" to "unknown", "origin" to null, "origin" to 1L,
            "occurredAt" to 0L, "occurredAt" to null,"occurredAt" to at+1001L,
            "status" to "stale","status" to "empty", "version" to 1L,
        )) denied("unsupported_version") { projected(sample + change) }
        denied("unsupported_version") { read(sample, names) }
        denied("unsupported_version") {
            ValleyFishingContract.row(1,columns,withOrigin = true) { old[columns[it]] }
        }
    }

    @Test fun rejectsInvalidShapeProtocolAndTypesBeforeReturningData() {
        denied("unsupported_version") { read(caught, count = 0) }
        denied("unsupported_version") { read(caught, count = 2) }
        denied("unsupported_version") { read(caught, columns + "path") }
        denied("unsupported_version") { read(caught, columns.copyOf().apply { this[1] = "version" }) }
        denied("unsupported_version") { read(caught + ("version" to 2L)) }
        denied("unsupported_version") { read(caught + ("status" to "unknown")) }
        denied("unsupported_version") { read(caught + ("sizeCm" to 12.1)) }
        denied("unsupported_version") { read(caught + ("landed" to "1")) }
        denied("unsupported_version") { read(caught + ("itemName" to "fish\nextra")) }
        denied("unsupported_version") { read(caught + ("itemName" to "x".repeat(129))) }
        denied("unsupported_version") { read(caught + ("at" to -1L)) }
    }

    private val factNames = columns.take(10).toTypedArray() + arrayOf("topic", "facts")
    private val diary = caught.filterKeys { it in factNames } +
        mapOf("version" to 2L, "topic" to "diary", "facts" to "[\"那天去过湖边。\"]")

    private fun facts(
        values: Map<String, Any?>, topic: String = "diary", names: Array<String> = factNames,
    ) = ValleyFishingContract.row(1, names, topic) { values[names[it]] }

    @Test fun savedTopicsAreSeparateFromTheFishingCursor() {
        for (topic in listOf("schedule", "commitments", "chat", "diary", "results")) {
            val data = diary + ("topic" to topic)
            assertEquals(data, facts(data, topic, factNames.reversedArray()))
            val empty = data + mapOf("status" to "empty", "facts" to "[]")
            assertEquals(empty, facts(empty, topic))
        }
        denied("unsupported_version") { facts(caught, names = columns) }
        denied("unsupported_version") { read(diary, factNames) }
        denied("unsupported_version") { facts(diary, "chat") }
        for (topic in listOf("", "all", "diary?x", "diary/more", "../diary", "v1/latest")) {
            denied("unsupported_version") { facts(diary + ("topic" to topic), topic) }
        }
    }

    @Test fun savedQueriesRejectUnexpectedRowsAndLatePayloads() {
        for (status in listOf("disabled", "stale", "updating", "unsupported")) {
            val fields = mapOf("version" to 2L, "status" to status)
            assertEquals(status, facts(fields)["status"])
            assertEquals(2, facts(fields).values.count { it != null })
            denied("unsupported_version") { facts(diary + ("status" to status)) }
        }
        denied("unsupported_version") { facts(diary + ("version" to 1L)) }
        denied("unsupported_version") { facts(diary - "saveId") }
        denied("unsupported_version") { facts(diary + ("day" to "3")) }
        denied("unsupported_version") { facts(diary + ("status" to "empty")) }
        denied("unsupported_version") { facts(diary, names = factNames + "slot") }
        for (payload in listOf(null, 1L, "[]", "{}", "[\n]", "[" + "x".repeat(5415) + "]")) {
            denied("unsupported_version") { facts(diary + ("facts" to payload)) }
        }
    }

    private val task = "262d4086-2790-4ba3-98cc-69ab506c4978"
    private val startDay = mapOf<String,Any>(
        "action" to "start", "task" to task, "sequence" to 4,
        "saveId" to caught.getValue("saveId")!!, "branch" to caught.getValue("branch")!!,
        "residentId" to "whale",
    )

    @Test fun dayCommandAdmitsOnlyKnownVerbsAndBoundIdentity() {
        assertEquals(startDay + ("sequence" to 4L), ValleyPlayContract.command(startDay))
        assertNull(ValleyPlayContract.command(startDay + ("task" to "")))
        assertEquals("status", ValleyPlayContract.command(startDay + mapOf("action" to "status", "task" to ""))?.get("action"))
        assertEquals("pause", ValleyPlayContract.command(startDay + ("action" to "pause"))?.get("action"))
        for (patch in listOf(
            "action" to "resume", "action" to "save", "action" to "play",
            "sequence" to -1, "sequence" to "1", "sequence" to 2.5, "sequence" to Long.MAX_VALUE,
            "slot" to "custom", "residentId" to "x\nz", "saveId" to "x", "branch" to "",
        )) assertNull(ValleyPlayContract.command(startDay + patch))
    }

    @Test fun dayEndpointRequiresItsOwnPermissionAndApplicationProcess() {
        val pkg = ValleyFishingContract.PACKAGE
        fun check(uid: Int = 2, permission: String = ValleyPlayContract.PERMISSION,
                  process: String = pkg, exported: Boolean = true, name: String = ValleyPlayContract.SERVICE) =
            ValleyPlayContract.checkService(2, uid, pkg, name, permission, exported, process)
        check()
        denied("untrusted_provider") { check(uid=3) }
        denied("untrusted_provider") { check(permission=ValleyFishingContract.PERMISSION) }
        denied("untrusted_provider") { check(process="other") }
        denied("untrusted_provider") { check(exported=false) }
        denied("untrusted_provider") { check(name="org.llmvalley.preview.Life") }
    }

    @Test fun dayReceiptsDoNotLeakIdentityOrTreatAcceptanceAsProgress() {
        val start = ValleyPlayContract.command(startDay)!!
        val result = mapOf<String,Any>(
            "version" to 1L,"enabled" to true,"blocked" to true,"accepted" to true,
            "phase" to "starting","task" to task,"sequence" to 4L,"date" to "2026-12-31",
            "reason" to "","limit" to -1L,"used" to 0L,"progress" to false,
            "day" to 4L,"minutes" to 0L,"calls" to 0L,
        )
        assertEquals(result, ValleyPlayContract.response(result + ("saveId" to caught["saveId"]),start))
        for (patch in listOf(
            "sequence" to 5L,"task" to caught["branch"],"phase" to "completed",
            "version" to 2L,"limit" to -2L,"minutes" to -2L,"date" to "today",
            "calls" to "3","enabled" to false,"progress" to 1L,
        )) denied("invalid") { ValleyPlayContract.response(result+patch,start) }
        val closed = ValleyPlayContract.closed("disabled","unsupported")
        assertEquals(closed, ValleyPlayContract.response(closed,start))
        denied("invalid") { ValleyPlayContract.response(result, start+("action" to "status")) }
        val status = start + ("action" to "status")
        val receipt = result + mapOf("accepted" to false, "phase" to "failed", "reason" to "player_saved",
            "progress" to true, "minutes" to 4L)
        assertEquals(receipt, ValleyPlayContract.response(receipt, status))
        for (change in listOf("progress" to false, "minutes" to 0L, "blocked" to false, "phase" to "paused")) {
            denied("invalid") { ValleyPlayContract.response(receipt + change, status) }
        }
    }

    @Test fun noPayloadCanTravelWithUnavailableStatus() {
        for (status in listOf("disabled", "stale", "updating", "unsupported")) {
            val row = read(mapOf("version" to 1L, "status" to status))
            assertEquals(status, row["status"])
            assertEquals(2, row.values.count { it != null })
            denied("unsupported_version") { read(caught + ("status" to status)) }
        }
    }

    private fun readVisual(path: String, row: Map<String, Any?>): Map<String, Any?> {
        val names = row.keys.toTypedArray()
        return ValleyViewContract.row(path, 1, names) { row[names[it]] }
    }

    @Test fun savedViewsHaveNoCallerSuppliedPathOrImplicitAuthority() {
        assertEquals("v4/access", ValleyViewContract.endpoint("savedViewAccess", null))
        assertNull(ValleyViewContract.endpoint("savedViewAccess", "map"))
        for (topic in listOf("map", "self", "scene")) {
            assertEquals("v4/view/$topic", ValleyViewContract.endpoint("savedView", topic))
            assertEquals("v4/stamp/$topic", ValleyViewContract.endpoint("savedViewStamp", topic))
            assertNull(ValleyViewContract.endpoint("savedFacts", topic))
        }
        for (bad in listOf(null, "../map", "map#self", "/map", "scene?file=x", "%73elf", mapOf("view" to "self"))) {
            assertNull(ValleyViewContract.endpoint("savedView", bad))
            assertNull(ValleyViewContract.endpoint("savedViewStamp", bad))
        }
    }

    @Test fun savedViewsRejectWrongGrantsDisguisedFallbacksAndUnexpectedBytes() {
        val access = caught.filterKeys { it in columns.take(10) } + mapOf(
            "version" to 4L, "grant" to "ddcb916f-1234-1234-1234-123456789abc",
        )
        val png = java.util.Base64.getDecoder().decode(
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgZGIGAAAOAAfXb+R4AAAAAElFTkSuQmCC",
        )
        val digest = "f8b784c85c7c8173fdcfc74daee9fc36f7f209d8b145abd05e2918619420edae"
        val stamp = access + mapOf(
            "requested" to "scene", "view" to "map", "kind" to "layout", "location" to "农场",
            "appearance" to "", "digest" to digest, "width" to 1L, "height" to 1L, "generatedAt" to 1800000009999L,
        )
        val full = stamp + ("png" to png)
        assertEquals(access, readVisual("v4/access", access))
        assertEquals(stamp, readVisual("v4/stamp/scene", stamp))
        assertEquals(full, readVisual("v4/view/scene", full))
        val self = full + mapOf("requested" to "self", "view" to "self", "kind" to "outfit", "appearance" to digest)
        assertEquals(self, readVisual("v4/view/self", self))
        denied("unsupported_version") { readVisual("v4/view/self", self + ("appearance" to "")) }
        denied("unsupported_version") { readVisual("v4/view/self", full) }
        denied("unsupported_version") { readVisual("v4/stamp/scene", full) }
        denied("unsupported_version") { readVisual("v4/access", full) }
        denied("unsupported_version") { readVisual("v4/view/scene", stamp) }
        for (change in listOf(
            "version" to 3L, "grant" to "", "day" to -1L, "time" to null, "kind" to "scene",
            "requested" to "map", "location" to "a\nb", "height" to 2L, "width" to 1537L,
            "digest" to "0".repeat(64), "png" to png.reversedArray(), "png" to ByteArray(716801),
        )) denied("unsupported_version") { readVisual("v4/view/scene", full + change) }
        for (state in listOf("disabled", "stale", "empty", "updating", "unsupported")) {
            val error = mapOf("version" to 4L, "status" to state)
            assertEquals(error, readVisual("v4/view/scene", full.mapValues { error[it.key] }))
            denied("unsupported_version") { readVisual("v4/view/scene", full + error) }
        }
    }

    @Test fun replaySelectionIsAlwaysAnEventAndAFrameNumber() {
        val event = "a1234567-1234-1234-1234-123456789abc"
        assertEquals("v5/list", ValleyViewContract.endpoint("replayList", null))
        assertNull(ValleyViewContract.endpoint("replayList", event))
        for (i in 0..2) {
            assertEquals("v5/view/$event/$i", ValleyViewContract.endpoint("replayView", "$event/$i"))
            assertEquals("v5/stamp/$event/$i", ValleyViewContract.endpoint("replayStamp", "$event/$i"))
        }
        for (bad in listOf(null, "/$event/0", "$event/3", "$event/01", "scene", "$event/../0",
            "$event%2F0", "$event/0?token=a", "$event/0#next", "file:///replay.png", mapOf("event" to event))) {
            assertNull(ValleyViewContract.endpoint("replayView", bad))
            assertNull(ValleyViewContract.endpoint("replayStamp", bad))
        }
    }

    @Test fun replayListAndSelectedImageAreSeparateFromCurrentViews() {
        val access = caught.filterKeys { it in columns.take(10) } + mapOf(
            "version" to 5L, "grant" to "ddcb916f-1234-1234-1234-123456789abc",
            "replayGrant" to "adcb916f-1234-1234-1234-123456789abc", "time" to 1850L,
        )
        val event = "b1234567-1234-1234-1234-123456789abc"
        val list = access + ("entries" to "[]")
        assertEquals(list, readVisual("v5/list", list))
        denied("unsupported_version") { readVisual("v5/list", list - "replayGrant") }
        denied("unsupported_version") { readVisual("v5/list", list + ("version" to 4L)) }
        denied("unsupported_version") { readVisual("v5/list", list + ("entries" to "x".repeat(32769))) }
        denied("unsupported_version") { readVisual("v4/access", list) }
        val png = java.util.Base64.getDecoder().decode(
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgZGIGAAAOAAfXb+R4AAAAAElFTkSuQmCC",
        )
        val digest = "f8b784c85c7c8173fdcfc74daee9fc36f7f209d8b145abd05e2918619420edae"
        val stamp = access + mapOf(
            "entry" to """{"event":"$event"}""", "index" to 0L, "digest" to digest,
            "width" to 1L, "height" to 1L,
        )
        val path = "v5/view/$event/0"
        val full = stamp + ("png" to png)
        assertEquals(stamp, readVisual("v5/stamp/$event/0", stamp))
        assertEquals(full, readVisual(path, full))
        for (wrong in listOf("v5/stamp/$event/0", "v5/view/$event/1", "v5/list", "v4/view/map")) {
            denied("unsupported_version") { readVisual(wrong, full) }
        }
        for (change in listOf(
            "grant" to null, "replayGrant" to "", "digest" to "1".repeat(64), "entry" to "[]",
            "png" to png.reversedArray(), "width" to 2L, "index" to 1L, "status" to "stale",
        )) denied("unsupported_version") { readVisual(path, full + change) }
        val unavailable = mapOf("version" to 5L, "status" to "empty")
        assertEquals(unavailable, readVisual(path, full.mapValues { unavailable[it.key] }))
    }
}
