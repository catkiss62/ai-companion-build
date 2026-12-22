package com.aicompanion.localfirst

import java.io.File
import java.io.IOException
import java.util.Properties
import java.util.UUID

/** The active task, the completed cache and the picker can own the same Android read grant. */
internal val videoSourceFilesLock = Any()

/** The cache owns only links/files below its private root and explicit picker grant markers. */
internal class CompletedVideoCache(
    private val root: File,
    private val taskRoot: File,
    private val clearDirectory: (File) -> Boolean,
    private val mayReadUri: (String) -> Boolean,
    private val linkOrMove: (File, File) -> Unit,
    private val clock: () -> Long = System::currentTimeMillis,
    private val maxBytes: Long = 512L * 1024 * 1024,
    private val uriVersion: ((String) -> String?)? = null,
) {
    companion object {
        const val lifetimeMs = 24L * 60 * 60 * 1000
        const val reviewLifetimeMs = 10L * 60 * 1000
        private const val marker = "review-completed"
    }

    data class Entry(val dir: File, val scope: String, val completedAt: Long, val uri: String?, val bytes: Long,
                     val expiresAt: Long = completedAt + lifetimeMs)

    private fun fresh(at: Long, now: Long) = at > 0 && at <= now && now - at < lifetimeMs
    private fun validId(id: String) = runCatching { UUID.fromString(id).toString() == id }.getOrDefault(false)
    private fun properties(file: File) = Properties().apply { file.inputStream().use(::load) }

    private fun entry(dir: File, now: Long): Entry? {
        if (!validId(dir.name)) return null
        return runCatching {
            val p = properties(File(dir, "entry"))
            val at = p.getProperty("completedAt").toLong()
            val scope = requireNotNull(p.getProperty("scope"))
            val uri = p.getProperty("uri")
            val bytes = p.getProperty("bytes").toLong()
            val source = File(dir, "video")
            val available = if (uri != null) bytes == 0L && mayReadUri(uri) &&
                (uriVersion == null || p.getProperty("uriVersion")?.let { it == uriVersion.invoke(uri) } == true)
                else bytes in 1..maxBytes && source.isFile && source.length() == bytes
            val until = p.getProperty("reviewUntil")?.let {
                it.toLong().also { deadline -> require(deadline > at && deadline - at <= reviewLifetimeMs) }
            } ?: (at + lifetimeMs)
            if (available && fresh(at, now) && now < until) Entry(dir, scope, at, uri, bytes, until) else null
        }.getOrNull()
    }

    private fun entries(scope: String?, live: Set<String>? = null): List<Entry> {
        val now = clock()
        val usable = root.listFiles().orEmpty().mapNotNull { dir ->
            val e = entry(dir, now)
            if (e == null || scope != null && (e.scope != scope || live != null && dir.name !in live)) {
                check(clearDirectory(dir)) { "旧视频缓存未能清理" }
                null
            } else e
        }.sortedWith(compareByDescending<Entry> { it.completedAt }.thenByDescending { it.dir.name })
        val kept = usable.toMutableList()
        var total = usable.sumOf { it.bytes }
        while (kept.size > 2 || total > maxBytes) {
            val removed = kept.removeAt(kept.lastIndex)
            check(clearDirectory(removed.dir)) { "旧视频缓存未能清理" }
            total -= removed.bytes
        }
        return kept
    }

    fun prune(scope: String? = null, live: Set<String>? = null) = synchronized(videoSourceFilesLock) {
        entries(scope, live)
    }

    fun lookup(job: String, scope: String): Entry? = synchronized(videoSourceFilesLock) {
        entries(null).firstOrNull { it.dir.name == job && it.scope == scope }
    }

    fun retain(job: String, scope: String, completedAt: Long, local: Boolean, requestedUri: String?,
               reviewUntil: Long? = null): Boolean =
        synchronized(videoSourceFilesLock) {
            require(validId(job))
            val existing = entries(null)
            val current = existing.firstOrNull { it.dir.name == job }
            if (current != null) return@synchronized current.scope == scope && current.completedAt == completedAt
            val now = clock()
            if (!fresh(completedAt, now)) return@synchronized false
            if (reviewUntil != null && (local || reviewUntil <= now ||
                    reviewUntil - completedAt > reviewLifetimeMs)) return@synchronized false
            val task = File(taskRoot, job)
            val done = File(task, marker)
            if (!task.isDirectory || done.exists()) return@synchronized false
            val source = File(task, "video")
            val selected = File(task, "local-source")
            val grant = File(task, "local-grant")
            val uri = if (local && !source.isFile) {
                val value = when {
                    selected.isFile -> selected.readText()
                    grant.isFile -> grant.readText()
                    else -> requestedUri
                }
                if (value == null || !mayReadUri(value)) return@synchronized false
                value
            } else null
            val version = if (uri != null && uriVersion != null) {
                val selectedVersion = File(task, "local-version").takeIf { it.isFile }?.readText()
                if (selectedVersion == null || uriVersion.invoke(uri) != selectedVersion) return@synchronized false
                selectedVersion
            } else null
            val bytes = if (uri != null) 0L else source.length()
            if (uri == null && (!source.isFile || bytes !in 1..maxBytes)) return@synchronized false
            if (!local && runCatching {
                properties(File(task, "video.properties")).getProperty("complete")?.toLongOrNull()
            }.getOrNull() != bytes) return@synchronized false
            if (existing.count { it.completedAt > completedAt } >= 2) return@synchronized false
            val dir = File(root, job)
            check(dir.mkdirs()) { "无法创建视频缓存目录" }
            try {
                // The receipt is valid only once its file/permission is also present.
                val data = Properties().apply {
                    setProperty("scope", scope)
                    setProperty("completedAt", completedAt.toString())
                    setProperty("bytes", bytes.toString())
                    if (reviewUntil != null) setProperty("reviewUntil", reviewUntil.toString())
                    if (uri != null) setProperty("uri", uri)
                    if (version != null) setProperty("uriVersion", version)
                }
                if (uri != null && grant.isFile && grant.readText() == uri) writeVideoSourceMarker(File(dir, "local-grant"), uri)
                File(dir, "entry").outputStream().use { output -> data.store(output, null); output.fd.sync() }
                if (uri == null) linkOrMove(source, File(dir, "video"))
                // Survives a crash between deleting/evicting this entry and clearing the completed task.
                done.createNewFile()
            } catch (e: Exception) {
                clearDirectory(dir)
                throw e
            }
            entries(null).any { it.dir == dir }
        }

    fun remove(job: String, scope: String, markCompletedTask: Boolean = false) = synchronized(videoSourceFilesLock) {
        require(validId(job))
        val dir = File(root, job)
        val found = entries(null).firstOrNull { it.dir == dir && it.scope == scope }
        val task = File(taskRoot, job)
        if (markCompletedTask && task.isDirectory) File(task, marker).createNewFile()
        if (found != null && !clearDirectory(dir)) throw IOException("视频缓存未能清理")
        Unit
    }
}
