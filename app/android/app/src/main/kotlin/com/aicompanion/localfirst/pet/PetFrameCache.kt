package com.aicompanion.localfirst.pet

import android.content.res.AssetManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.Handler
import android.os.Looper
import android.util.LruCache
import android.util.Log
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream

class PetFrameCache(
    private val assets: AssetManager,
    private val root: String = PetSkinManifest.SOURCE_ROOT,
    maxBytes: Int = 24 * 1024 * 1024,
) {
    private data class Colors(val gamma: Float, val saturation: Float, val black: Int, val white: Int)
    private var colors = Colors(0.95f, 1.10f, 0, 230)
    private val main = Handler(Looper.getMainLooper())
    private val gate = PetFrameGate()
    private val failed = mutableSetOf<String>()
    @Volatile private var released = false
    var revision = 0L
        private set

    companion object {
        // Shared across the overlay, preview and calibration. No permanent idle thread.
        private val decoder = ThreadPoolExecutor(
            0, 1, 5L, TimeUnit.SECONDS, LinkedBlockingQueue<Runnable>(),
            java.util.concurrent.ThreadFactory { task -> Thread(task, "pet-frame-decoder") },
        )
    }
    // A full set is roughly 190 MiB compressed. Keep only a few active clips.
    private val packedFrames = object : LruCache<String, List<ByteArray>>(16 * 1024) {
        override fun sizeOf(key: String, value: List<ByteArray>): Int =
            (value.sumOf { it.size } / 1024).coerceAtLeast(1)
    }
    private val experimentalPath = Regex(
        """runtime_overrides/experimental/([a-z0-9_]+)/(\d{3})\.webp""",
    )
    private val cache = object : LruCache<String, Bitmap>((maxBytes / 1024).coerceAtLeast(1024)) {
        override fun sizeOf(key: String, value: Bitmap): Int =
            (value.allocationByteCount / 1024).coerceAtLeast(1)
    }

    /** Main thread only. Misses keep the displayed frame while the clock continues. */
    fun request(relativePath: String, mask: Boolean = false, ready: (Bitmap) -> Unit) {
        if (released || relativePath in failed) return
        cache.get(relativePath)?.let { ready(it); return }
        gate.begin(mask) {
            // A resize may have requested this mask while the player was decoding it.
            val cached = cache.get(relativePath)
            if (cached != null) {
                gate.complete()
                ready(cached)
                return@begin
            }
            val selected = colors
            decoder.execute {
                if (released) return@execute
                val bitmap = try {
                    decode(relativePath, selected)
                } catch (error: Exception) {
                    Log.w("PetFrameCache", "Frame unavailable: $relativePath", error)
                    null
                }
                main.post {
                    if (released) return@post
                    try {
                        if (selected !== colors) {
                            if (mask) gate.retryMaskIfCurrent { request(relativePath, true, ready) }
                            return@post
                        }
                        if (bitmap == null) {
                            failed.add(relativePath)
                        } else {
                            cache.put(relativePath, bitmap)
                            ready(bitmap)
                        }
                    } finally {
                        gate.complete()
                    }
                }
            }
        }
    }

    private fun decode(relativePath: String, selected: Colors): Bitmap {
        val experimental = experimentalPath.matchEntire(relativePath)
        val decoded = if (experimental != null) {
            val folder = experimental.groupValues[1]
            val index = experimental.groupValues[2].toInt()
            val frames = packedFrames.get(folder) ?: loadPackedFrames(folder).also {
                if (!released) packedFrames.put(folder, it)
            }
            val bytes = frames.getOrNull(index)
                ?: throw PetSkinFormatException("Missing experimental frame: $relativePath")
            BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
        } else assets.open("$root/$relativePath").use { stream ->
            BitmapFactory.decodeStream(stream)
        } ?: throw PetSkinFormatException("Cannot decode frame: $relativePath")
        val bitmap = if (experimental != null) {
            PetExperimentalCurve.apply(decoded, selected.gamma, selected.saturation, selected.black, selected.white).also {
                if (it !== decoded) decoded.recycle()
            }
        } else decoded
        return bitmap
    }

    private fun loadPackedFrames(folder: String): List<ByteArray> {
        val directory = "$root/runtime_overrides/experimental/$folder/packed"
        val names = assets.list(directory)?.sorted().orEmpty()
        if (names.isEmpty()) throw PetSkinFormatException("Missing experimental pack: $folder")
        val bytes = ByteArrayOutputStream()
        names.forEachIndexed { index, name ->
            if (name != "${index.toString().padStart(3, '0')}.bin") {
                throw PetSkinFormatException("Experimental pack order changed: $folder")
            }
            assets.open("$directory/$name").use { it.copyTo(bytes) }
        }
        val input = DataInputStream(ByteArrayInputStream(bytes.toByteArray()))
        val signature = ByteArray(7)
        input.readFully(signature)
        val legacy = signature.contentEquals("PET241\u0000".toByteArray(Charsets.US_ASCII))
        val full = signature.contentEquals("PETCLIP".toByteArray(Charsets.US_ASCII))
        if (!legacy && !full) {
            throw PetSkinFormatException("Invalid experimental pack: $folder")
        }
        val frameCount = if (legacy) PetExperimentalClips.FRAME_COUNT else input.readInt()
        if (frameCount != PetExperimentalClips.frameCountFor(folder) &&
            !(legacy && frameCount == PetExperimentalClips.FRAME_COUNT)) {
            throw PetSkinFormatException("Frame count changed: $folder")
        }
        val frames = List(frameCount) {
            val size = input.readInt()
            if (size !in 16..250_000) throw PetSkinFormatException("Invalid frame size: $folder")
            ByteArray(size).also { input.readFully(it) }
        }
        if (input.available() != 0) throw PetSkinFormatException("Extra experimental data: $folder")
        return frames
    }

    fun setExperimentalColors(gamma: Float, saturation: Float, blackPoint: Int, whitePoint: Int) {
        val boundedGamma = gamma.coerceIn(0.5f, 1.25f)
        val boundedSaturation = saturation.coerceIn(0.5f, 2f)
        val black = blackPoint.coerceIn(0, 100)
        val white = whitePoint.coerceIn(150, 255)
        val updated = Colors(boundedGamma, boundedSaturation, black, white)
        if (colors == updated) return
        colors = updated
        revision++
        cache.evictAll()
    }

    fun clear() {
        released = true
        gate.release()
        cache.evictAll()
        packedFrames.evictAll()
    }
}
