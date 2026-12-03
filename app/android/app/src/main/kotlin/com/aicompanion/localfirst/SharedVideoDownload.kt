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
    /** Reuse checked ranges on the same representation. Never combine bytes
     * from different responses or throw away another track in this job. */
    fun fetchTrack(dir: File, track: String, urls: List<String>, bvid: String?, page: Int,
                   html5: Boolean): Map<String, Any> {
        check()
        val stored = storedVideoFormat(dir, track)
        var restarted = false
        if (stored != null && track == "video" && stored != html5) {
            restarted = resetIncompleteVideoTrack(dir, track)
            check(restarted) { "已有其他模式的完整媒体，不能替换" }
        }
        val result = try {
            fetch(dir, track, urls, bvid, page, html5)
        } catch (changed: VideoSourceChanged) {
            check()
            if (restarted || !resetIncompleteVideoTrack(dir, track)) throw changed
            restarted = true
            fetch(dir, track, urls, bvid, page, html5)
        }
        return result + ("restarted" to restarted)
    }

    fun fetch(dir: File, track: String, urls: List<String>, bvid: String? = null, page: Int = 1,
              html5: Boolean = false): Map<String, Any> {
        require(track in setOf("video", "audio"))
        val pageUrl = if (bvid != null && bvid.matches(Regex("BV[0-9A-Za-z]{10}")) && page >= 1)
            "https://www.bilibili.com/video/$bvid/?p=$page" else "https://www.bilibili.com/"
        val file = File(dir, track)
        val marker = File(dir, "$track.properties")
        val meta = Properties()
        if (marker.exists()) marker.inputStream().use(meta::load)
        if (file.length() > 0 && meta.getProperty("complete")?.toLongOrNull() == file.length())
            return mapOf("cached" to true, "bytes" to file.length(), "resumed" to meta.getProperty("resumed").toBoolean())
        fun save() {
            val temp = File(dir, "$track.properties.tmp")
            temp.outputStream().use { out -> meta.store(out,null); out.fd.sync() }
            check(temp.renameTo(marker)) { "媒体进度无法保存" }
        }
        val sources = urls.distinct().mapNotNull { runCatching { URL(it) }.getOrNull() }.filter(::trustedMediaUrl).take(3)
        var last: Exception? = null
        var denied = 0
        var attempts = 0
        var routeFailures = 0
        for (url in sources) {
            val origin = url.host.lowercase() + url.path
            val pinned = meta.getProperty("tag","").isNotEmpty() && file.length() > 0
            if (pinned && origin != meta.getProperty("origin","")) continue
            attempts++
            var target = url
            var stage = "连接媒体服务器"
            val trackName = if (track == "audio") "下载音轨" else "下载视频轨"
            try {
                var hops = 0
                var whole = false
                while (true) {
                    check()
                    val tag = meta.getProperty("tag","")
                    if (tag.isNotEmpty() && file.length() > 0 && file.length() == meta.getProperty("total")?.toLongOrNull()) {
                        stage = "核对本机断点"
                        java.io.RandomAccessFile(file,"rw").use { it.setLength(file.length() - 1) }
                    }
                    val offset = if (tag.isEmpty()) 0L else file.length()
                    stage = "连接媒体服务器"
                    val conn = open(target.toExternalForm())
                    try {
                        conn.instanceFollowRedirects = false
                        conn.setRequestProperty("Referer",pageUrl)
                        conn.setRequestProperty("User-Agent","LittleWhale/0.42 (Android)")
                        conn.setRequestProperty("Accept","*/*")
                        if (!whole) conn.setRequestProperty("Range", if (offset == 0L) "bytes=0-65535" else "bytes=$offset-")
                        if (offset > 0) conn.setRequestProperty("If-Range",tag)
                        val status = conn.responseCode
                        if (status in mediaRedirectCodes) {
                            val location = conn.getHeaderField("Location")
                            val next = location?.takeIf { it.isNotBlank() }?.let { runCatching { URL(target, it) }.getOrNull() }
                            if (next == null || !trustedMediaUrl(next))
                                throw MediaRequestFailure("$trackName · ${target.host}：HTTP $status，跳转地址不受支持")
                            if (++hops > 4)
                                throw MediaRequestFailure("$trackName · ${target.host}：HTTP $status，跳转次数过多")
                            target = next
                            continue
                        }
                        if (status !in setOf(200,206))
                            throw MediaHttpFailure("$trackName · ${target.host}：HTTP $status", status)
                        hops = 0
                        val finalOrigin = mediaIdentity(target)
                        if (offset > 0 && finalOrigin != meta.getProperty("target", mediaIdentity(url)))
                            throw VideoSourceChanged()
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
                            stage = "写入本机临时文件"
                            file.outputStream().close()
                            meta.clear()
                            if (html5) meta.setProperty("html5", "true")
                            meta.setProperty("tag", if (range != null) entity else "")
                            meta.setProperty("total",total.toString())
                            meta.setProperty("origin",origin)
                            meta.setProperty("target",finalOrigin)
                            save()
                        }
                        var written = 0L
                        var lastUpdate = 0L
                        var nextSpaceCheck = 0L
                        stage = "读取媒体响应"
                        conn.inputStream.use { input ->
                            stage = "写入本机临时文件"
                            java.io.FileOutputStream(file, true).use { out ->
                                val buf = ByteArray(65536)
                                while (true) {
                                    check()
                                    stage = "读取媒体响应"
                                    val n = input.read(buf)
                                    if (n < 0) break
                                    if (expected >= 0 && written + n > expected) throw VideoSourceChanged()
                                    if (total < 0 && written >= nextSpaceCheck) {
                                        if (dir.usableSpace < SPACE_RESERVE + n) throw VideoStorageFull()
                                        nextSpaceCheck = written + 4L * 1024 * 1024
                                    }
                                    stage = "写入本机临时文件"
                                    out.write(buf,0,n); written += n
                                    val now = System.nanoTime() / 1_000_000
                                    if (now - lastUpdate >= 250) { progress(offset + written,total,resumable); lastUpdate = now }
                                }
                                stage = "写入本机临时文件"
                                out.fd.sync()
                            }
                        }
                        if (written <= 0 || expected >= 0 && written != expected) throw PrematureMediaEnd("$trackName · ${target.host}：媒体响应提前结束（读取 $written 字节）")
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
                if (e is MediaHttpFailure && e.status == 403) denied++
                val remoteIo = e is IOException && e !is MediaRequestFailure &&
                    stage in setOf("连接媒体服务器", "读取媒体响应")
                if (remoteIo || e is PrematureMediaEnd || e is MediaHttpFailure &&
                    (e.status in setOf(403, 404, 408, 410) || e.status in 500..599)) routeFailures++
                last = if (e is IOException && e !is MediaRequestFailure)
                    MediaRequestFailure("$trackName · ${target.host}：$stage，${videoIoReason(e)}", e) else e
            }
        }
        if (file.length() > 0 && meta.getProperty("tag","").isNotEmpty() && sources.none {
            it.host.lowercase() + it.path == meta.getProperty("origin","")
        }) throw VideoSourceChanged()
        if (track == "video" && !html5 && file.length() == 0L && denied > 0 && denied == sources.size)
            throw VideoTrackDenied(checkNotNull(last).message.orEmpty())
        if (track == "video" && attempts > 0 && routeFailures == attempts)
            throw VideoRouteFailure(checkNotNull(last).message.orEmpty(), last)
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


// A signed query can rotate while a task is paused. The host, port, path,
// strong ETag and total length still have to identify the saved representation.
private fun mediaIdentity(url: URL) = "${url.host.lowercase(java.util.Locale.ROOT)}:${if (url.port < 0) 443 else url.port}${url.path}"
private val mediaDomains = listOf("bilivideo.com", "bilivideo.cn", "bilibili.com", "akamaized.net")
private val mediaRedirectCodes = setOf(301, 302, 303, 307, 308)
private fun trustedMediaUrl(url: URL): Boolean {
    if (url.protocol != "https" || url.userInfo != null) return false
    if (url.toExternalForm().any { it == '\\' || it.isWhitespace() || it.isISOControl() }) return false
    val host = url.host.lowercase(java.util.Locale.ROOT)
    return mediaDomains.any { host == it || host.endsWith(".$it") }
}
internal open class MediaRequestFailure(message: String, cause: Throwable? = null) : IOException(message,cause)
private class MediaHttpFailure(message: String, val status: Int) : MediaRequestFailure(message)
internal class VideoTrackDenied(message: String) : MediaRequestFailure(message)
internal class VideoRouteFailure(message: String, cause: Throwable?) : MediaRequestFailure(message, cause)
private class PrematureMediaEnd(message: String) : MediaRequestFailure(message)

internal fun storedVideoFormat(dir: File, track: String = "video"): Boolean? {
    require(track in setOf("video", "audio"))
    val marker = File(dir, "$track.properties")
    if (File(dir, track).length() == 0L || !marker.isFile) return null
    val meta = Properties()
    marker.inputStream().use(meta::load)
    return meta.getProperty("html5") == "true"
}

internal fun isCompletedVideoTrack(dir: File, track: String): Boolean {
    require(track in setOf("video", "audio"))
    val length = File(dir, track).length()
    val marker = File(dir, "$track.properties")
    if (length <= 0 || !marker.isFile) return false
    val meta = Properties()
    marker.inputStream().use(meta::load)
    return meta.getProperty("complete")?.toLongOrNull() == length
}

internal fun resetIncompleteVideoTrack(dir: File, track: String): Boolean {
    require(track in setOf("video", "audio"))
    val file = File(dir, track)
    val marker = File(dir, "$track.properties")
    if (!file.isFile || file.length() == 0L) return false
    if (isCompletedVideoTrack(dir, track)) return false
    if (marker.exists() && !marker.delete()) throw IOException("无法重置媒体断点")
    if (!file.delete()) throw IOException("无法重置未完成的媒体文件")
    return true
}

internal fun hasHtml5Video(dir: File) = storedVideoFormat(dir) == true
internal fun videoIoReason(e: IOException): String = when (e) {
    is java.net.SocketTimeoutException -> "连接或读取超时"
    is java.net.UnknownHostException -> "域名解析失败"
    is javax.net.ssl.SSLException -> "HTTPS 握手或传输失败"
    is java.net.ConnectException -> "无法建立连接"
    is java.io.EOFException -> "响应提前结束"
    is java.net.SocketException -> "连接中断"
    else -> "读写失败（${e.javaClass.simpleName}）"
}
