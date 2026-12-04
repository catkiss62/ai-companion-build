package com.aicompanion.localfirst.singing

import android.app.Activity
import android.content.ComponentName
import android.content.Intent
import android.content.ServiceConnection
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.Messenger
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.FlutterException
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.StandardMethodCodec
import java.nio.ByteBuffer
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.LooperMode

class SongBridgeActivity : Activity() {
    val requests = mutableListOf<Bundle>()
    var errorCode: String? = null
    val serviceName by lazy { ComponentName(this, SingingService::class.java) }
    private val worker = Messenger(Handler(Looper.getMainLooper()) { message ->
        requests.add(Bundle(message.data))
        val outcome = Bundle().apply {
            if (errorCode != null) {
                putString("error", "所选时段超出实际歌曲长度")
                putString("errorCode", errorCode)
            } else {
                putInt("pitchSemitones", 12)
            }
        }
        SongIpc.reply(message.replyTo, message.arg1, outcome)
        true
    })

    override fun startForegroundService(service: Intent): ComponentName = serviceName
    override fun bindService(service: Intent, conn: ServiceConnection, flags: Int): Boolean {
        Handler(mainLooper).post { conn.onServiceConnected(serviceName, worker.binder) }
        return true
    }
    override fun unbindService(conn: ServiceConnection) {}
}

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [28])
@LooperMode(LooperMode.Mode.PAUSED)
class SingingHostResumeTest {
    private lateinit var activity: SongBridgeActivity
    private lateinit var host: SingingHost
    private lateinit var receive: BinaryMessenger.BinaryMessageHandler
    private val codec = StandardMethodCodec.INSTANCE

    @Before fun setUp() {
        activity = Robolectric.buildActivity(SongBridgeActivity::class.java).setup().get()
        val messenger = object : BinaryMessenger {
            override fun send(channel: String, message: ByteBuffer?) {}
            override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) {}
            override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {
                if (handler != null) receive = handler
            }
        }
        host = SingingHost(activity, messenger)
    }
    @After fun tearDown() = host.dispose()

    private fun call(method: String, arguments: Map<String, Any> = emptyMap()): Any? {
        val packet = codec.encodeMethodCall(MethodCall(method, arguments))
        packet.flip()
        var reply: ByteBuffer? = null
        receive.onMessage(packet) { reply = it }
        shadowOf(Looper.getMainLooper()).idle()
        val envelope = checkNotNull(reply)
        envelope.flip()
        return codec.decodeEnvelope(envelope)
    }

    @Test fun renderingForwardsTheWholeCheckpointIdentityAndClipToTheWorker() {
        val result = call("render", mapOf(
            "jobId" to "attempt", "recordId" to "record", "sourceIdentity" to "sha",
            "checkpointDir" to "/app/cache/example", "pitchMode" to "octave",
            "segmentStartMs" to 30500, "segmentEndMs" to 71500L, "aCappella" to true,
        )) as Map<*, *>
        val args = activity.requests.single()
        assertEquals("attempt", args.getString("jobId"))
        assertEquals("record", args.getString("recordId"))
        assertEquals("sha", args.getString("sourceIdentity"))
        assertEquals("/app/cache/example", args.getString("checkpointDir"))
        assertEquals("octave", args.getString("pitchMode"))
        assertEquals(30500L, args.getLong("segmentStartMs"))
        assertEquals(71500L, args.getLong("segmentEndMs"))
        assertTrue(args.getBoolean("aCappella"))
        assertEquals(12, result["pitchSemitones"])
    }

    @Test fun outOfRangeIsActionableAndFractionalInputNeverReachesTheWorker() {
        activity.errorCode = "segment_range"
        try {
            call("render", mapOf("jobId" to "attempt"))
            fail("worker error was discarded")
        } catch (e: FlutterException) {
            assertEquals("segment_range", e.code)
        }
        try {
            call("render", mapOf("jobId" to "other", "segmentStartMs" to .5))
            fail("fractional milliseconds accepted")
        } catch (e: FlutterException) {
            assertEquals("singing", e.code)
        }
        assertEquals(1, activity.requests.size)
    }

    @Test fun checkingAvailableSpaceNeverStartsTheSingingWorker() {
        assertTrue((call("availableSpace") as Number).toLong() >= 0L)
        assertTrue(activity.requests.isEmpty())
    }
}
