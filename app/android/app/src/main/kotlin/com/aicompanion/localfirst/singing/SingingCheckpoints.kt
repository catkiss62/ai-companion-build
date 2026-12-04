package com.aicompanion.localfirst.singing

import java.io.DataInputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest

/** A private, single-worker directory. Only complete, verified stages may be reused. */
internal class SingingCheckpoints(private val directory: File, identity: String, now: Long = System.currentTimeMillis()) {
    companion object {
        private const val TTL = 24L * 60 * 60 * 1000
        private val stages = listOf("decoded", "separated")
        private val windowName = Regex("window-([0-9]+)\\.pcm")

        fun sha(file: File, check: () -> Unit = {}): String {
            val digest = MessageDigest.getInstance("SHA-256")
            val buffer = ByteArray(128 * 1024)
            file.inputStream().buffered().use { input ->
                while (true) {
                    check()
                    val bytes = input.read(buffer)
                    if (bytes < 0) break
                    digest.update(buffer, 0, bytes)
                }
            }
            return digest.digest().hex()
        }

        private fun ByteArray.hex() = joinToString("") { "%02x".format(it) }

        private fun remove(file: File) {
            if (file.canonicalFile == file.absoluteFile && file.isDirectory) {
                file.listFiles()?.forEach(::remove) ?: throw IOException("无法读取歌曲缓存")
            }
            check(file.delete() || !file.exists()) { "无法清理歌曲缓存" }
        }
    }

    private val key = MessageDigest.getInstance("SHA-256").digest(("song-pcm-v1\n" + identity).toByteArray()).hex()
    private val marker = File(directory, "identity")
    init {
        require(directory.canonicalFile == directory.absoluteFile && (!directory.exists() || directory.isDirectory)) { "歌曲缓存位置无效" }
        val reuse = marker.canonicalFile == marker.absoluteFile && marker.isFile && marker.length() == 64L &&
            now - marker.lastModified() in 0 until TTL && try { marker.readText() == key } catch (_: IOException) { false }
        if (!reuse && directory.exists()) remove(directory)
        check(directory.isDirectory || directory.mkdirs()) { "无法创建歌曲缓存" }
        if (!reuse) {
            val temp = child("identity.part")
            temp.writeText(key)
            check(temp.renameTo(marker)) { "无法保存歌曲缓存身份" }
        }
    }

    private fun child(name: String): File = File(directory, name).also {
        require(it.absoluteFile == it.canonicalFile) { "歌曲缓存路径异常" }
    }

    private fun touch() { check(marker.setLastModified(System.currentTimeMillis())) { "无法更新歌曲缓存" } }

    /** Failed writers leave uncommitted data which the next attempt discards as one stage. */
    fun stage(name: String, files: List<String>, check: () -> Unit, build: (List<File>) -> Unit): List<File> {
        val index = stages.indexOf(name)
        require(index >= 0 && files.isNotEmpty() && files.all { it.matches(Regex("[a-z]+\\.raw")) })
        val paths = files.map(::child)
        val receipt = child("$name.ok")
        fun fingerprint() = paths.joinToString("\n") { "${it.name} ${it.length()} ${sha(it, check)}" }
        val valid = receipt.isFile && receipt.length() in 1..512 && paths.all { it.isFile } && try {
            fingerprint() == receipt.readText()
        } catch (_: IOException) { false }
        if (valid) {
            touch()
            return paths
        }
        for (i in index until stages.size) child("${stages[i]}.ok").let { if (it.exists()) remove(it) }
        dropWindows(0)
        paths.forEach { if (it.exists()) remove(it) }
        build(paths)
        require(paths.all { it.isFile }) { "歌曲缓存阶段未写完" }
        val text = fingerprint()
        val temp = child("$name.ok.part")
        temp.writeText(text)
        check(temp.renameTo(receipt)) { "无法保存歌曲阶段" }
        touch()
        return paths
    }

    data class Window(val samples: FloatArray, val tail: FloatArray)

    private fun windowDigest(start: Int, write: Int, tail: Int, bytes: ByteArray): ByteArray {
        val digest = MessageDigest.getInstance("SHA-256")
        digest.update("$key/$start/$write/$tail\n".toByteArray())
        return digest.digest(bytes)
    }

    fun readWindow(start: Int, write: Int, tailSize: Int): Window? {
        val file = child("window-$start.pcm")
        val size = (write.toLong() + tailSize) * 4
        if (!file.isFile) return null
        if (file.length() != size + 32) return null
        return try {
            DataInputStream(FileInputStream(file).buffered()).use { input ->
                val bytes = ByteArray(size.toInt()).also(input::readFully)
                val checksum = ByteArray(32).also(input::readFully)
                if (!MessageDigest.isEqual(windowDigest(start, write, tailSize, bytes), checksum)) return null
                val pcm = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN).asFloatBuffer()
                val samples = FloatArray(write).also { pcm.get(it) }
                val tail = FloatArray(tailSize).also { pcm.get(it) }
                if (samples.all(Float::isFinite) && tail.all(Float::isFinite)) Window(samples, tail) else null
            }
        } catch (_: IOException) { null }
    }

    fun dropWindows(from: Int) {
        directory.listFiles()?.forEach { file ->
            val start = windowName.matchEntire(file.name)?.groupValues?.get(1)?.toIntOrNull()
            if ((start != null && start >= from) || file.name == "window.part") remove(file)
        }
    }

    fun writeWindow(start: Int, samples: FloatArray, tail: FloatArray) {
        require(samples.all(Float::isFinite) && tail.all(Float::isFinite)) { "歌声模型输出了无效采样" }
        val buffer = ByteBuffer.allocate((samples.size + tail.size) * 4).order(ByteOrder.LITTLE_ENDIAN)
        buffer.asFloatBuffer().put(samples).put(tail)
        val bytes = buffer.array()
        val temp = child("window.part")
        FileOutputStream(temp).buffered().use { output ->
            output.write(bytes)
            output.write(windowDigest(start, samples.size, tail.size, bytes))
        }
        check(temp.renameTo(child("window-$start.pcm"))) { "无法保存已换声片段" }
        touch()
    }
}

internal class SongSegmentException(message: String) : IllegalArgumentException(message)

internal class SongSegment(val startMs: Long = 0, val endMs: Long = 0) {
    val full = startMs == 0L && endMs == 0L
    init {
        if (!full && (startMs < 0 || endMs <= startMs || endMs > Int.MAX_VALUE * 1000L / SONG_RATE)) {
            throw SongSegmentException("歌曲时间范围无效，请重新选择起止时间")
        }
    }

    // A sample belongs to [startMs, endMs) iff its time is at or after the first limit and before the second.
    val startFrame = (startMs * SONG_RATE + 999) / 1000
    val endFrame = if (full) Long.MAX_VALUE else (endMs * SONG_RATE + 999) / 1000
    fun containsFrame(index: Long) = index >= startFrame && index < endFrame
    fun completed(decoded: Long) = !full && decoded >= endFrame
    fun verify(decoded: Long) {
        if (!full && decoded < endFrame) throw SongSegmentException("所选片段超出实际音轨时长，请重新选择起止时间")
    }
}

internal object SingingCachePaths {
    fun outer(root: File, directory: File): File {
        val hex = Regex("[0-9a-f]{64}")
        val native = directory.parentFile
        val outer = native?.parentFile
        require(native != null && outer != null && outer.parentFile == root && hex.matches(outer.name) &&
            native.name == "native" && hex.matches(directory.name) && directory.canonicalFile == directory) {
            "歌曲续做位置无效"
        }
        return outer
    }
}
