package com.aicompanion.localfirst.singing

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Looper
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.MessageDigest
import java.util.concurrent.Executor
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.LooperMode

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [28])
@LooperMode(LooperMode.Mode.PAUSED)
class SingingWavExportTest {
    private val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
    private val recording = File(activity.filesDir, "singing/songs/job.wav")
    private val target = Uri.parse("content://test/selected-wav")
    private var work: Runnable? = null
    private val export = SingingWavExport(activity, Executor { work = it })
    private val replies = mutableListOf<Any?>()
    private val reply = object : MethodChannel.Result {
        override fun success(value: Any?) { replies.add(value) }
        override fun error(code: String, message: String?, details: Any?) { replies.add(code) }
        override fun notImplemented() = error("Unexpected call")
    }

    @Before fun prepare() {
        recording.parentFile!!.mkdirs()
        recording.writeBytes(ByteArray(1024))
    }

    private fun start(): Int {
        export.start(recording.path, "小酒狐/月亮代表我的心", reply)
        val request = shadowOf(activity).nextStartedActivityForResult
        assertEquals(Intent.ACTION_CREATE_DOCUMENT, request.intent.action)
        assertEquals("audio/wav", request.intent.type)
        assertEquals("小酒狐_月亮代表我的心.wav", request.intent.getStringExtra(Intent.EXTRA_TITLE))
        return request.requestCode
    }

    private fun runWriter() {
        requireNotNull(work).run()
        shadowOf(Looper.getMainLooper()).idle()
    }

    @Test fun streamsLongRecordingByteForByteAndKeepsTheSource() {
        val block = ByteArray(65536) { (it % 241).toByte() }
        recording.outputStream().use { out -> repeat(300) { out.write(block) } }
        val out = File(activity.cacheDir, "copy.wav")
        shadowOf(activity.contentResolver).registerOutputStream(target, out.outputStream())
        val code = start()
        assertTrue(export.handleResult(code, Activity.RESULT_OK, Intent().setData(target)))
        assertTrue(replies.isEmpty())
        assertTrue(export.busy)
        runWriter()
        assertEquals(listOf(true), replies)
        assertFalse(export.busy)
        assertEquals(recording.length(), out.length())
        assertTrue(recording.length() > 16 * 1024 * 1024)
        fun digest(file: File): ByteArray {
            val digest = MessageDigest.getInstance("SHA-256")
            file.inputStream().buffered().use { stream ->
                val buffer = ByteArray(65536)
                while (true) {
                    val count = stream.read(buffer)
                    if (count < 0) break
                    digest.update(buffer, 0, count)
                }
            }
            return digest.digest()
        }
        assertArrayEquals(digest(recording), digest(out))
    }

    @Test fun cancelsWithoutOpeningAnOutputAndRejectsOtherLocalFiles() {
        assertThrows(IllegalArgumentException::class.java) {
            export.start(File(activity.cacheDir, "private.wav").apply { writeBytes(ByteArray(99)) }.path,
                "other", reply)
        }
        val code = start()
        assertThrows(IllegalStateException::class.java) { start() }
        assertTrue(export.handleResult(code, Activity.RESULT_CANCELED, null))
        assertEquals(listOf(false), replies)
        assertNull(work)
        assertFalse(export.busy)
        assertTrue(recording.exists())
        val next = start()
        export.dispose()
        export.handleResult(next, Activity.RESULT_OK, Intent().setData(target))
        assertEquals(listOf(false, false), replies)
        assertNull(work)
    }

    @Test fun sourceRemovedDuringSelectionReturnsFailureWithoutOverwritingDestination() {
        val out = File(activity.cacheDir, "existing.wav").apply { writeText("existing") }
        shadowOf(activity.contentResolver).registerOutputStreamSupplier(target) { out.outputStream() }
        val code = start()
        recording.delete()
        export.handleResult(code, Activity.RESULT_OK, Intent().setData(target))
        runWriter()
        assertEquals(listOf("singing_export"), replies)
        assertEquals("existing", out.readText())
        assertFalse(export.busy)
    }
}
