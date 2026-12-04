package com.aicompanion.localfirst.singing

import android.app.Application
import android.media.MediaPlayer
import com.aicompanion.localfirst.CompanionRuntimeState
import com.aicompanion.localfirst.SingingPlayback
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.StandardMethodCodec
import java.io.File
import java.nio.ByteBuffer
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.LooperMode
import org.robolectric.shadows.ShadowMediaPlayer
import org.robolectric.shadows.util.DataSource

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [28])
@LooperMode(LooperMode.Mode.PAUSED)
class SingingPlaybackTest {
    private lateinit var playback: SingingPlayback
    private lateinit var music: File
    private lateinit var player: MediaPlayer
    private lateinit var shadow: ShadowMediaPlayer
    private lateinit var receive: BinaryMessenger.BinaryMessageHandler

    @Before fun setUp() {
        val app = RuntimeEnvironment.getApplication() as Application
        music = File(app.filesDir, "singing/songs/song.wav").canonicalFile
        music.parentFile!!.mkdirs()
        music.writeBytes(byteArrayOf(1))
        ShadowMediaPlayer.addMediaInfo(DataSource.toDataSource(music.path),
            ShadowMediaPlayer.MediaInfo(5000, -1))
        ShadowMediaPlayer.setCreateListener { instance, control ->
            player = instance
            shadow = control
        }
        val messenger = object : BinaryMessenger {
            override fun send(channel: String, message: ByteBuffer?) {}
            override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) {}
            override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {
                if (handler != null) receive = handler
            }
        }
        CompanionRuntimeState.activityStarted()
        playback = SingingPlayback(app, messenger)
    }

    @After fun tearDown() {
        playback.dispose()
        CompanionRuntimeState.activityStopped()
        ShadowMediaPlayer.setCreateListener(null)
    }

    private fun command(method: String, session: String): List<Any?> {
        val replies = mutableListOf<Any?>()
        val codec = StandardMethodCodec.INSTANCE
        val message = codec.encodeMethodCall(MethodCall(method, mapOf("session" to session, "path" to music.path)))
        message.flip()
        receive.onMessage(message) { buffer ->
            checkNotNull(buffer).flip()
            replies.add(codec.decodeEnvelope(buffer))
        }
        return replies
    }

    @Test fun stopBeforePreparedStaysPausedUntilUserResumes() {
        val open = command("open", "current")
        playback.pause() // MainActivity.onStop
        CompanionRuntimeState.activityStopped()
        try {
            shadow.invokePreparedListener()
            assertEquals(false, (open.single() as Map<*, *>)["playing"])
            command("play", "current")
            assertFalse(player.isPlaying)
            // A late open from Dart while the Activity is stopped must also stay paused.
            val late = command("open", "late")
            shadow.invokePreparedListener()
            assertEquals(false, (late.single() as Map<*, *>)["playing"])
        } finally {
            CompanionRuntimeState.activityStarted()
        }
        assertFalse(player.isPlaying)
        command("play", "late")
        assertTrue(player.isPlaying)
        playback.pause()
        assertFalse(player.isPlaying)
    }

    @Test fun returningBeforePreparedDoesNotUndoThePause() {
        val open = command("open", "current")
        playback.pause()
        shadow.invokePreparedListener()
        assertEquals(false, (open.single() as Map<*, *>)["playing"])
    }

    @Test fun replacingOrClosingADialogIgnoresLateCallbacksFromItsPlayer() {
        val firstOpen = command("open", "old")
        val old = player
        val oldReady = shadow.onPreparedListener
        val nextOpen = command("open", "next")
        assertEquals(listOf(null), firstOpen)
        oldReady.onPrepared(old)
        assertTrue(nextOpen.isEmpty())
        command("close", "old")
        shadow.invokePreparedListener()
        assertEquals(true, (nextOpen.single() as Map<*, *>)["playing"])

        val closing = command("open", "closing")
        val closingReady = shadow.onPreparedListener
        val closed = player
        command("close", "closing")
        closingReady.onPrepared(closed)
        assertEquals(listOf(null), closing)
        assertEquals(listOf(null), command("state", "closing"))
    }
}
