package com.aicompanion.fishbowl

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.Handler
import android.os.IBinder
import android.os.ParcelFileDescriptor
import android.system.Os
import android.system.OsConstants
import java.io.ByteArrayOutputStream
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.InputStream
import java.util.concurrent.Executors

internal const val MAX_BYTES = 16 * 1024 * 1024

// Bound UTF-8 bytes before decoding, even for a missing newline. Handles
// multiple packets or a split multibyte character in a single socket read.
internal fun readFrames(input: InputStream, consume: (String) -> Unit) {
    val line = ByteArrayOutputStream()
    val buf = ByteArray(32768)
    while (true) {
        val n = input.read(buf)
        if (n < 0) return
        var start = 0
        for (i in 0 until n) {
            if (buf[i] != 10.toByte()) continue
            check(line.size() + i - start < MAX_BYTES)
            line.write(buf, start, i - start)
            consume(line.toString("UTF-8"))
            line.reset()
            start = i + 1
        }
        check(line.size() + n - start < MAX_BYTES)
        line.write(buf, start, n - start)
    }
}

/** A single-use pipe. State and callbacks are serialized on the coordinator
 * handler. Neither blocking socket I/O nor Binder setup runs on Flutter's UI. */
class NodeConnection(
    private val app: Context,
    private val key: String,
    private val loop: Handler,
    private val message: (String) -> Unit,
    private val disconnected: () -> Unit,
) : ServiceConnection {
    private val writer = Executors.newSingleThreadExecutor { Thread(it, "fishbowl-write") }
    private val waiting = linkedMapOf<String, ByteArray>()
    private var bound = false
    private var closed = false
    private var remote: IBinder? = null
    private var socket: ParcelFileDescriptor? = null
    private var output: FileOutputStream? = null
    private val failure = Runnable { if (!closed) disconnected() }

    fun bind() {
        val intent = Intent(app, PrivateNodeService::class.java)
        bound = app.bindService(intent, this, Context.BIND_AUTO_CREATE)
        check(bound)
        loop.postDelayed(failure, 30_000)
    }

    override fun onServiceConnected(name: ComponentName, service: IBinder) {
        loop.post {
            if (closed) return@post
            loop.removeCallbacks(failure)
            // Never silently acquire a replacement process or replay writes.
            if (remote != null) return@post disconnected()
            remote = service
            try {
                val descriptor = PrivateNodeService.connect(service, key)
                socket = descriptor
                output = FileOutputStream(descriptor.fileDescriptor)
                val input = FileInputStream(descriptor.fileDescriptor)
                Thread({
                    try {
                        readFrames(input) { text -> loop.post { if (!closed) message(text) } }
                    } catch (_: Exception) {
                        // EOF, framing error and remote death share one teardown.
                    } finally {
                        loop.post(failure)
                    }
                }, "fishbowl-read").start()
                waiting.values.forEach(::write)
                waiting.clear()
            } catch (_: Exception) {
                disconnected()
            }
        }
    }

    override fun onNullBinding(name: ComponentName) { loop.post(failure) }
    override fun onBindingDied(name: ComponentName) { loop.post(failure) }
    override fun onServiceDisconnected(name: ComponentName) { loop.post(failure) }

    fun send(id: String, text: String, cancel: Boolean = false) {
        check(!closed)
        if (cancel && waiting.remove(id) != null) return
        require('\n' !in text)
        val bytes = (text + "\n").toByteArray()
        require(bytes.size <= MAX_BYTES)
        if (output == null) waiting[id] = bytes else write(bytes)
    }

    private fun write(bytes: ByteArray) {
        val socketOutput = requireNotNull(output)
        writer.execute {
            try {
                socketOutput.write(bytes)
            } catch (_: Exception) {
                loop.post(failure)
            }
        }
    }

    fun close() {
        if (closed) return
        closed = true
        loop.removeCallbacks(failure)
        writer.shutdownNow()
        waiting.clear()
        socket?.let {
            runCatching { Os.shutdown(it.fileDescriptor, OsConstants.SHUT_RDWR) }
            runCatching { it.close() }
        }
        if (bound) runCatching { app.unbindService(this) }
        remote?.let(PrivateNodeService::terminate)
    }
}
