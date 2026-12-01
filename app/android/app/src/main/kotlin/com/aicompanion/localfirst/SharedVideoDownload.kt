package com.aicompanion.localfirst

import java.util.Properties
import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL

/** A job owns one fixed BV/cid. Temporary CDN query tokens are never saved. */
internal class SharedVideoDownload(
    private val open: (String) -> HttpURLConnection,
    private val check: () -> Unit,
    private val release: (HttpURLConnection) -> Unit,
    private val progress: (Long, Long, Boolean) -> Unit,
) {
    fun fetch(dir: File, track: String, urls: List<String>): Map<String, Any> {
        require(track in setOf("video", "audio"))
        val file = File(dir, track)
        val marker = File(dir, "$track.properties")
        val meta = Properties()
        if (marker.exists()) marker.inputStream().use(meta::load)
        if (file.length() > 0 && meta.getProperty("complete")?.toLongOrNull() == file.length())
            return mapOf("bytes" to file.length(), "resumed" to meta.getProperty("resumed").toBoolean())
        fun save() {
            val temp = File(dir, "$track.properties.tmp")
            temp.outputStream().use { out -> meta.store(out,null); out.fd.sync() }
            check(temp.renameTo(marker)) { "媒体进度无法保存" }
        }
        val sources = urls.distinct().filter { address ->
            val u = URL(address)
            u.protocol == "https" && listOf("bilivideo.com","bilivideo.cn","bilibili.com","akamaized.net")
                .any { u.host.equals(it,true) || u.host.lowercase().endsWith(".$it") }
        }
        var last: Exception? = null
        for (address in sources) {
            val url = URL(address)
            val origin = url.host.lowercase() + url.path
            val pinned = meta.getProperty("tag","").isNotEmpty() && file.length() > 0
            if (pinned && origin != meta.getProperty("origin","")) continue
            try {
                var whole = false
                while (true) {
                    check()
                    val tag = meta.getProperty("tag","")
                    if (tag.isNotEmpty() && file.length() > 0 && file.length() == meta.getProperty("total")?.toLongOrNull())
                        java.io.RandomAccessFile(file,"rw").use { it.setLength(file.length() - 1) }
                    val offset = if (tag.isEmpty()) 0L else file.length()
                    val conn = open(address)
                    try {
                        conn.setRequestProperty("Referer","https://www.bilibili.com/")
                        if (!whole) conn.setRequestProperty("Range", if (offset == 0L) "bytes=0-65535" else "bytes=$offset-")
                        if (offset > 0) conn.setRequestProperty("If-Range",tag)
                        val status = conn.responseCode
                        if (status !in setOf(200,206)) throw IOException("HTTP $status")
                        val entity = conn.getHeaderField("ETag").orEmpty().takeIf { it.startsWith('"') && it.endsWith('"') }.orEmpty()
                        val range = if (status == 206) Regex("""bytes (\d+)-(\d+)/(\d+)""")
                            .matchEntire(conn.getHeaderField("Content-Range").orEmpty())?.groupValues
                            ?: throw IllegalStateException("媒体断点响应无法核对") else null
                        val total = range?.get(3)?.toLong() ?: conn.contentLengthLong
                        val end = range?.get(2)?.toLong()
                        if (offset > 0 && (range == null || entity != tag || total != meta.getProperty("total")?.toLongOrNull()))
                            throw VideoSourceChanged()
                        if (range != null && (range[1].toLong() != offset || end!! < offset || end >= total))
                            throw VideoSourceChanged()
                        if (offset == 0L && range != null && entity.isEmpty() && end!! + 1 < total) {
                            check(!whole) { "媒体不支持完整下载" }; whole = true; continue
                        }
                        val expected = end?.let { it - offset + 1 } ?: conn.contentLengthLong
                        if (total >= 0 && total - offset >= dir.usableSpace - SPACE_RESERVE) throw VideoStorageFull()
                        val resumable = offset > 0 && range != null
                        if (offset == 0L) {
                            file.outputStream().close()
                            meta.clear()
                            meta.setProperty("tag", if (range != null) entity else "")
                            meta.setProperty("total",total.toString())
                            meta.setProperty("origin",origin)
                            save()
                        }
                        var written = 0L
                        var lastUpdate = 0L
                        var nextSpaceCheck = 0L
                        conn.inputStream.use { input -> java.io.FileOutputStream(file, true).use { out ->
                            val buf = ByteArray(65536)
                            while (true) {
                                check()
                                val n = input.read(buf)
                                if (n < 0) break
                                if (expected >= 0 && written + n > expected) throw VideoSourceChanged()
                                if (total < 0 && written >= nextSpaceCheck) {
                                    if (dir.usableSpace < SPACE_RESERVE + n) throw VideoStorageFull()
                                    nextSpaceCheck = written + 4L * 1024 * 1024
                                }
                                out.write(buf,0,n); written += n
                                val now = System.nanoTime() / 1_000_000
                                if (now - lastUpdate >= 250) { progress(offset + written,total,resumable); lastUpdate = now }
                            }
                            out.fd.sync()
                        } }
                        if (written <= 0 || expected >= 0 && written != expected) throw IOException("媒体下载中断")
                        if (total < 0 || file.length() == total) {
                            meta.setProperty("complete",file.length().toString())
                            meta.setProperty("resumed",resumable.toString())
                            save()
                            return mapOf("bytes" to file.length(),"resumed" to resumable)
                        }
                    } finally { release(conn) }
                }
            } catch (e: VideoSourceChanged) { throw e }
            catch (e: Exception) {
                if (e is VideoStorageFull || isStorageFull(e)) throw VideoStorageFull()
                check()
                last = e
            }
        }
        if (file.length() > 0 && meta.getProperty("tag","").isNotEmpty() && sources.none {
            val u = URL(it); u.host.lowercase() + u.path == meta.getProperty("origin","")
        }) throw VideoSourceChanged()
        throw last ?: IllegalStateException("没有可读取的媒体地址")
    }
}
internal class VideoSourceChanged : IllegalStateException("媒体源已变化或无法验证断点，可以重新下载。")

private const val SPACE_RESERVE = 8L * 1024 * 1024
internal class VideoStorageFull : IOException("手机存储空间不足，释放空间后可继续阅读")
internal fun isStorageFull(error: Throwable): Boolean = generateSequence(error) { it.cause }.any {
    it is android.system.ErrnoException && it.errno == android.system.OsConstants.ENOSPC ||
        it.message.orEmpty().contains("ENOSPC") || it.message.orEmpty().contains("No space left on device", ignoreCase = true)
}
