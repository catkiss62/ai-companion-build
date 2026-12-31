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

    @Test fun noPayloadCanTravelWithUnavailableStatus() {
        for (status in listOf("disabled", "stale", "updating", "unsupported")) {
            val row = read(mapOf("version" to 1L, "status" to status))
            assertEquals(status, row["status"])
            assertEquals(2, row.values.count { it != null })
            denied("unsupported_version") { read(caught + ("status" to status)) }
        }
    }
}
