package com.aicompanion.localfirst

import java.util.ArrayDeque
import java.util.concurrent.Executor

/** Require structured, unfinished progress and evidence that this is a download. */
internal object DownloadProgress {
    private val download = Regex("下载|下載|ダウンロード|\\bdownload(?:ing|s)?\\b", RegexOption.IGNORE_CASE)
    // Some browsers put only a filename and byte counts in the visible text.
    private val downloadChannel = Regex("(?:^|[._-])downloads?(?:$|[._-])", RegexOption.IGNORE_CASE)
    private val terminal = Regex(
        "完成|成功|失败|失敗|出错|錯誤|错误|无法|無法|暂停|暫停|取消|中断|中斷|等待|停止|完了|一時停止|キャンセル|" +
            "超时|超時|重试|重試|被拦截|已阻止|上传|上傳|" +
            "100\\s*[%％]|\\b(?:complete[sd]?|finished|downloaded|failed|failure|error|paused|cancelled|canceled|waiting|stopped|interrupted|blocked|timeout|retry|upload(?:ing)?)\\b",
        RegexOption.IGNORE_CASE,
    )

    fun active(
        packageName: String, summary: String, category: String?, ongoing: Boolean,
        hasMessages: Boolean, groupSummary: Boolean, current: Int, maximum: Int, indeterminate: Boolean,
        channelId: String? = null,
    ): Boolean {
        if (!ongoing || hasMessages || groupSummary || category == "msg" || category == "email" ||
            category == "err" || indeterminate || current < 0 || current >= maximum
        ) return false
        if (packageName != "com.android.providers.downloads" &&
            !downloadChannel.containsMatchIn(channelId.orEmpty()) && !download.containsMatchIn(summary)
        ) return false
        return !terminal.containsMatchIn(summary)
    }
}

/**
 * One drain per process, even if the listener is rebound. Only hashes identify
 * progress streams. The lock never covers SQLite, the wake, or a restore reply.
 */
internal class NotificationEventQueue(
    private val executor: Executor,
    private val capacity: Int = 128,
    private val intervalMs: Long = 3_000L,
) {
    private class Entry(val progress: Boolean, val sample: String?, val write: () -> Unit)
    private val pending = ArrayDeque<Entry>()
    private val last = LinkedHashMap<String, Long>()
    // One opaque state per live key, no notification text or access token.
    private data class Media(val state: String, val at: Long)
    private val media = LinkedHashMap<String, Media>()
    private val frozen = mutableSetOf<String>()
    private val idleReplies = ArrayDeque<() -> Unit>()
    private var draining = false

    @Synchronized
    fun offer(keyHash: String?, progress: Boolean, elapsedMs: Long, mediaState: String? = null, write: (intermediate: Boolean) -> Unit): Boolean {
        if (frozen.isNotEmpty()) return false
        val key = keyHash?.takeIf { it.isNotEmpty() }
        val state = mediaState?.takeIf { key != null && !progress && it.isNotEmpty() }
        if (key != null) {
            val old = media[key]
            if (state != null && old != null && old.state == state &&
                elapsedMs - old.at in 0L until 60_000L) return false
            // Any different kind or state terminates the duplicate window.
            media.remove(key)
        }
        val previous = when {
            key == null -> null
            progress -> last[key]
            else -> { last.remove(key); null }
        }
        val sample = if (progress && previous != null) key else null
        if (sample != null && previous != null) {
            if (elapsedMs - previous in 0L until intervalMs) return false
            // Never queue multiple intermediate writes while a DB lock is held.
            pending.removeAll { it.sample == sample }
        }
        if (pending.size >= capacity) {
            // Prefer first/terminal/ordinary events. Never run on the caller
            // or build an unbounded backlog if even those saturate the queue.
            val victim = pending.firstOrNull { it.sample != null }
                ?: pending.firstOrNull { !progress && it.progress }
                ?: return false
            pending.remove(victim)
        }
        if (progress && key != null) {
            last.remove(key)
            if (last.size >= capacity) last.remove(last.keys.first())
            last[key] = elapsedMs
        }
        val accepted = if (key != null && state != null) {
            if (media.size >= capacity) media.remove(media.keys.first())
            Media(state, elapsedMs).also { media[key] = it }
        } else null
        pending.addLast(Entry(progress, sample) {
            try {
                write(sample != null)
            } catch (error: Throwable) {
                if (key != null && accepted != null) synchronized(this) {
                    if (media[key] === accepted) media.remove(key)
                }
                throw error
            }
        })
        if (!draining) {
            draining = true
            executor.execute(::drain)
        }
        return true
    }

    @Synchronized fun removed(keyHash: String) { last.remove(keyHash); media.remove(keyHash) }
    @Synchronized fun disconnected() { last.clear(); media.clear() }

    /** The caller awaits this callback before acquiring the restore freeze. */
    fun freeze(attempt: String, ready: () -> Unit) {
        synchronized(this) {
            frozen.add(attempt)
            last.clear()
            media.clear()
            pending.clear()
            if (draining) {
                idleReplies.addLast(ready)
                return
            }
        }
        ready()
    }

    @Synchronized fun release(attempt: String) { frozen.remove(attempt) }

    private fun drain() {
        while (true) {
            val action = synchronized(this) {
                pending.pollFirst()?.write ?: idleReplies.pollFirst() ?: run {
                    draining = false
                    return
                }
            }
            // One malformed event must not stall subsequent messages or freeze.
            runCatching { action() }
        }
    }
}
