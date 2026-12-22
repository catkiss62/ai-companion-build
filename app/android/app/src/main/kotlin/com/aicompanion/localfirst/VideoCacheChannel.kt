package com.aicompanion.localfirst

import android.content.Context
import android.os.Handler
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.util.concurrent.Executor

/** Startup binds once. Only the explicit restore event can supersede an already active scope. */
internal class VideoCacheScope {
    @Volatile private var current: String? = null
    @Synchronized fun bind(scope: String) { if (current == null) current = scope }
    @Synchronized fun replace(scope: String) { current = scope }
    fun allows(scope: String) = current == scope
}

internal class VideoCacheChannel(
    private val context: Context,
    private val files: VideoCacheFiles,
    private val main: Handler,
    private val worker: Executor,
    private val completedManifest: () -> JSONObject?,
) {
    private val scopeGate = VideoCacheScope()
    @Volatile private var closed = false
    @Volatile private var readGeneration = 0L
    private fun valid(scope: String) = !closed && scopeGate.allows(scope)

    fun dispose() { closed = true }

    fun activate(scope: String) {
        if (closed) return
        scopeGate.replace(scope)
        worker.execute {
            synchronized(videoSourceFilesLock) {
                if (valid(scope)) runCatching { schedule(files.cache.prune(scope)) }
            }
        }
    }

    private fun schedule(entries: List<CompletedVideoCache.Entry>) {
        // Logical expiry is always enforced at lookup, including during power-saving deferral.
        runCatching { VideoCacheExpiryService.schedule(context, entries) }
    }

    private fun completed(scope: String, job: String? = null) = completedManifest()?.takeIf {
        it.optString("scope") == scope && it.optString("phase") == "completed" &&
            (job == null || it.optString("id") == job)
    }

    fun handle(call: MethodCall, result: MethodChannel.Result): Boolean {
        if (call.method !in methods) return false
        val scope = call.argument<String>("scope") ?: run {
            result.error("scope", "缺少视频记录范围", null)
            return true
        }
        if (call.method == "pruneVideoCache") scopeGate.bind(scope)
        if (valid(scope) && (call.method == "deleteCachedVideo" || call.method == "clearVideoCache")) readGeneration++
        val generation = readGeneration
        val job = call.argument<String>("job").orEmpty()
        val unavailable: Any? = when (call.method) {
            "pruneVideoCache" -> emptyList<String>()
            "cacheCompletedVideo", "cacheReviewVideo", "hasCachedVideo" -> false
            else -> null
        }
        worker.execute {
            try {
                var expiresAt = Long.MAX_VALUE
                val value: Any? = synchronized(videoSourceFilesLock) {
                    if (!valid(scope)) return@synchronized unavailable
                    val cache = files.cache
                    when (call.method) {
                        "pruneVideoCache" -> cache.prune(scope)
                            .also(::schedule).map { it.dir.name }
                        "cacheReviewVideo" -> {
                            if (generation != readGeneration) return@synchronized false
                            // A unique, disposable download ID. Never refresh the original share's deadline.
                            val until = requireNotNull(call.argument<Number>("reviewUntil")).toLong()
                            cache.retain(job, scope, System.currentTimeMillis(), false, null,
                                reviewUntil = until).also { schedule(cache.prune()) }
                        }
                        "cacheCompletedVideo" -> {
                            val saved = completed(scope, job) ?: return@synchronized false
                            cache.retain(job, scope, requireNotNull(call.argument<Number>("completedAt")).toLong(),
                                saved.has("filename"), call.argument<String>("localUri")).also { schedule(cache.prune()) }
                        }
                        "deleteCachedVideo" -> {
                            cache.remove(job, scope, completed(scope, job) != null)
                            schedule(cache.prune())
                            null
                        }
                        "clearVideoCache" -> {
                            completed(scope)?.getString("id")?.let { cache.remove(it, scope, markCompletedTask = true) }
                            schedule(cache.prune(scope, emptySet()))
                            null
                        }
                        "hasCachedVideo" -> cache.lookup(job, scope) != null
                        else -> {
                            val source = cache.lookup(job, scope) ?: return@synchronized null
                            expiresAt = source.expiresAt
                            val ms = requireNotNull(call.argument<Number>("atMs")).toLong()
                            val input = LocalVideoInput(context, source.uri?.let(LocalVideoInput::uri), source.dir)
                            val bytes = runCatching {
                                if (call.method == "cachedSubtitleStrip") {
                                    val duration = SharedVideoFrames.duration(input)
                                    if (ms !in 0 until duration) null else VideoSubtitleStrip.read(input,
                                        maxOf(0L, ms-1800), minOf(duration, ms+1801), true) {
                                            check(valid(scope) && generation == readGeneration)
                                        }["image"] as? ByteArray
                                } else SharedVideoFrames.reviewFrame(input, ms)
                            }.getOrNull()
                            bytes?.takeIf { valid(scope) && cache.lookup(job, scope) != null }
                        }
                    }
                }
                main.post {
                    val canceled = (call.method == "cachedVideoFrame" || call.method == "cachedSubtitleStrip") &&
                        (generation != readGeneration || System.currentTimeMillis() >= expiresAt)
                    if (!closed) result.success(if (valid(scope) && !canceled) value else unavailable)
                }
            } catch (_: Exception) {
                main.post { if (!closed) result.error("video_cache", "无法处理本机视频缓存", null) }
            }
        }
        return true
    }

    companion object {
        private val methods = setOf("pruneVideoCache", "deleteCachedVideo", "clearVideoCache",
            "cacheCompletedVideo", "cacheReviewVideo", "hasCachedVideo", "cachedVideoFrame", "cachedSubtitleStrip")
    }
}
