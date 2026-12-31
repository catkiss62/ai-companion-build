package com.aicompanion.localfirst

import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.zip.CRC32

/** Visual access is opt-in and independent from text, play and sharing grants. */
internal object ValleyViewContract {
    val methods = setOf("savedViewAccess", "savedView", "savedViewStamp", "replayList", "replayView", "replayStamp")
    private val views = setOf("map", "scene", "self")
    private val ids = setOf("saveId", "branch", "revision", "grant")
    private val time = setOf("savedAt", "day", "time")
    private val access = ids + time + setOf("version", "status", "gameVersion", "residentId")
    private val stamp = access + setOf(
        "view", "requested", "kind", "location", "digest", "appearance", "generatedAt", "width", "height",
    )
    private val replay = access + "replayGrant"
    private val frame = replay + setOf("entry", "index", "digest", "width", "height")
    private val uuid = Regex("[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}")
    private val selection = Regex("${uuid.pattern}/[012]")
    private val hash = Regex("[0-9a-f]{64}")
    private const val MAX_INT = 9007199254740991L

    fun endpoint(method: String, arg: Any?): String? {
        if (method == "savedViewAccess" && arg == null) return "v4/access"
        if (method == "replayList" && arg == null) return "v5/list"
        if (arg !is String) return null
        if (method == "replayView" || method == "replayStamp") {
            if (!selection.matches(arg)) return null
            return if (method == "replayView") "v5/view/$arg" else "v5/stamp/$arg"
        }
        if (arg !in views) return null
        return when (method) {
            "savedView" -> "v4/view/$arg"
            "savedViewStamp" -> "v4/stamp/$arg"
            else -> null
        }
    }

    private fun reject(): Nothing = throw ValleyReadFailure("unsupported_version")

    fun row(
        path: String, count: Int, names: Array<out String>, valueAt: (Int) -> Any?,
    ): Map<String, Any?> {
        val topic = path.substringAfterLast('/')
        val replayKey = path.substringAfter('/', "").substringAfter('/', "")
        val isReplay = path.startsWith("v5/")
        val expected = when (path) {
            "v5/list" -> replay + "entries"
            endpoint("replayView", replayKey) -> frame + "png"
            endpoint("replayStamp", replayKey) -> frame
            "v4/access" -> access
            endpoint("savedView", topic) -> stamp + "png"
            endpoint("savedViewStamp", topic) -> stamp
            else -> reject()
        }
        if (count != 1 || names.size != expected.size || names.toSet() != expected) reject()
        val row = names.indices.associate { names[it] to valueAt(it) }
        if (row["version"] != (if (isReplay) 5L else 4L)) reject()
        when (row["status"]) {
            "disabled", "stale", "updating", "unsupported", "empty" -> {
                if (row.values.count { it != null } != 2) reject()
                return row.filterValues { it != null }
            }
            "ok" -> if (row.values.any { it == null }) reject()
            else -> reject()
        }
        fun number(key: String, lower: Long = 1L, upper: Long = MAX_INT): Long =
            (row[key] as? Long)?.takeIf { it in lower..upper } ?: reject()
        fun text(key: String, limit: Int = 128): String =
            (row[key] as? String)?.takeIf { s ->
                s.length <= limit && s.isNotBlank() && s.none { it.isISOControl() }
            } ?: reject()

        for (key in ids) if (!uuid.matches(text(key))) reject()
        text("residentId")
        text("gameVersion")
        for (key in time) number(key, if (key == "time") 0L else 1L)
        if (path == "v4/access") return row
        if (isReplay) {
            if (!uuid.matches(text("replayGrant"))) reject()
            // The signed provider emits only the approved fields. Dart matches
            // the decoded event, phase, time and digest to the chosen receipt.
            if (path == "v5/list") {
                val entries = text("entries", 32768)
                if (!entries.startsWith('[') || !entries.endsWith(']')) reject()
                return row
            }
            val entry = text("entry", 4096)
            if (!entry.startsWith('{') || !entry.endsWith('}') ||
                number("index", 0L, 2L).toString() != topic) reject()
        } else {
            if (row["requested"] != topic) reject()
            val actual = row["view"]
            if (actual != topic && !(topic == "scene" && actual == "map")) reject()
            when (actual) {
                "map" -> if (row["kind"] != "layout" || row["appearance"] != "") reject()
                "scene" -> if (row["kind"] != "scene" || row["appearance"] != "") reject()
                "self" -> if ((row["kind"] != "portrait" && row["kind"] != "outfit") ||
                    !hash.matches(text("appearance"))) reject()
                else -> reject()
            }
            text("location", 64)
            number("generatedAt")
        }
        val digest = text("digest")
        if (!hash.matches(digest)) reject()
        val width = number("width", 1, 1536).toInt()
        val height = number("height", 1, 1536).toInt()
        if (width * height > 1572864) reject()
        if ("png" in expected) inspect(row["png"] as? ByteArray ?: reject(), width, height, digest)
        return row
    }

    // Validate exact bytes before they reach a Dart decoder or vision request.
    // Only the three chunks produced by the renderer are allowed.
    private fun inspect(png: ByteArray, width: Int, height: Int, digest: String) {
        if (png.size !in 57..716800) reject()
        val fingerprint = MessageDigest.getInstance("SHA-256").digest(png)
        for (i in fingerprint.indices) {
            if ((fingerprint[i].toInt() and 255) != digest.substring(2 * i, 2 * i + 2).toInt(16)) reject()
        }
        val input = ByteBuffer.wrap(png)
        if (input.getLong() != -8552249625308161526L) reject()
        var data = false
        while (input.remaining() >= 12) {
            val length = input.getInt()
            val offset = input.position()
            val tag = input.getInt()
            if (length < 0 || length > input.remaining() - 4) reject()
            val crc = CRC32().apply { update(png, offset, length + 4) }
            when {
                offset == 12 -> {
                    if (tag != 0x49484452 || length != 13 || input.getInt() != width || input.getInt() != height ||
                        input.get().toInt() != 8 || input.get().toInt() !in setOf(2, 6) ||
                        input.get().toInt() != 0 || input.get().toInt() != 0 || input.get().toInt() != 0
                    ) reject()
                }
                tag == 0x49444154 -> {
                    if (length > 0) data = true
                    input.position(input.position() + length)
                }
                tag != 0x49454e44 || !data || length != 0 || input.remaining() != 4 -> reject()
            }
            if (input.getInt() != crc.value.toInt()) reject()
            if (tag == 0x49454e44) return
        }
        reject()
    }
}
