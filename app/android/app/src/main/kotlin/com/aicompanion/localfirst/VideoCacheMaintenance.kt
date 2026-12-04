package com.aicompanion.localfirst

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.system.Os
import java.io.File
import java.io.IOException

/** Private, same-volume media links. No provider file is modified or duplicated. */
internal class VideoCacheFiles(context: Context) {
    val tasks = File(context.noBackupFilesDir, "shared_video_tasks")
    private val finished = File(context.noBackupFilesDir, "shared_video_completed")
    val ownership = VideoSourceOwnership(context, listOf(tasks, finished))
    val cache = CompletedVideoCache(finished, tasks, ownership::clear, ownership.canRead, { from, to ->
        try { Os.link(from.path, to.path) }
        catch (linkError: android.system.ErrnoException) {
            // Both are private files on the same volume. Completed tasks no longer need their video track.
            if (!from.renameTo(to)) throw IOException("不能转存已完成的视频", linkError)
        }
    }, uriVersion = { value -> localVideoVersion(context, value) })
}

class VideoCacheExpiryService : JobService() {
    companion object {
        private const val firstJob = 0x564344
        private const val secondJob = firstJob + 1
        internal fun successor(running: Int?, at: Long, deadlines: Map<Int, Long?>): Int? {
            val candidates = listOf(firstJob, secondJob).filter { it != running }
            if (candidates.any { deadlines[it] == at }) return null
            return candidates.firstOrNull { deadlines[it] == null } ?: candidates.first()
        }

        internal fun schedule(context: Context, entries: List<CompletedVideoCache.Entry>, running: Int? = null) {
            val jobs = context.getSystemService(JobScheduler::class.java) ?: return
            val at = entries.minOfOrNull { it.completedAt + CompletedVideoCache.lifetimeMs }
            // Never replace a running expiry with its successor under the same ID:
            // jobFinished for the old run must not cancel the newly scheduled job.
            val candidates = listOf(firstJob, secondJob).filter { it != running }
            if (at == null) {
                candidates.forEach { if (jobs.getPendingJob(it) != null) jobs.cancel(it) }
                return
            }
            val deadlines = candidates.associateWith { jobs.getPendingJob(it)?.extras?.getLong("expireAt") }
            val id = successor(running, at, deadlines) ?: return
            val delay = (at - System.currentTimeMillis()).coerceAtLeast(0L)
            val info = JobInfo.Builder(id, ComponentName(context, VideoCacheExpiryService::class.java))
                .setMinimumLatency(delay).setPersisted(true)
                .setExtras(android.os.PersistableBundle().apply { putLong("expireAt", at) }).build()
            check(jobs.schedule(info) == JobScheduler.RESULT_SUCCESS) { "未能预约缓存清理" }
        }
    }

    override fun onStartJob(params: JobParameters): Boolean {
        Thread({
            val success = runCatching {
                synchronized(videoSourceFilesLock) {
                    schedule(applicationContext, VideoCacheFiles(applicationContext).cache.prune(), params.jobId)
                }
            }.isSuccess
            android.os.Handler(android.os.Looper.getMainLooper()).post { jobFinished(params, !success) }
        }, "video-cache-expiry").start()
        return true
    }

    override fun onStopJob(params: JobParameters) = true
}
