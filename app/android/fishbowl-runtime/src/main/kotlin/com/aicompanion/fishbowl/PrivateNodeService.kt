package com.aicompanion.fishbowl

import android.app.Service
import android.content.Intent
import android.content.res.AssetManager
import android.os.Binder
import android.os.IBinder
import android.os.Parcel
import android.os.ParcelFileDescriptor
import android.os.Process
import java.io.File
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicBoolean

private fun sha256(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes)
    .joinToString("") { "%02x".format(it) }

// IPC transfers only an anonymous socket and an opaque state directory label.
// All requests, including large tool results, bypass Binder's transaction buffer.
class PrivateNodeService : Service() {
    companion object {
        private const val DESCRIPTOR = "com.aicompanion.fishbowl.PrivateNodeService"
        private const val OPEN = IBinder.FIRST_CALL_TRANSACTION
        private const val STOP = OPEN + 1

        private fun call(remote: IBinder, code: Int, write: (Parcel) -> Unit) {
            val data = Parcel.obtain()
            val reply = Parcel.obtain()
            try {
                data.writeInterfaceToken(DESCRIPTOR)
                write(data)
                check(remote.transact(code, data, reply, 0))
                reply.readException()
            } finally {
                data.recycle()
                reply.recycle()
            }
        }

        fun connect(remote: IBinder, key: String): ParcelFileDescriptor {
            val (local, child) = ParcelFileDescriptor.createSocketPair()
            try {
                child.use {
                    call(remote, OPEN) { data ->
                        data.writeString(sha256(key.toByteArray()))
                        it.writeToParcel(data, 0)
                    }
                }
                return local
            } catch (e: Exception) {
                local.close()
                throw e
            }
        }

        // Synchronous stop, off the UI thread. A dead binder is expected.
        fun terminate(remote: IBinder) {
            runCatching { call(remote, STOP) {} }
        }
    }

    private val started = AtomicBoolean()
    private val endpoint = object : Binder() {
        override fun onTransact(code: Int, data: Parcel, reply: Parcel?, flags: Int): Boolean {
            if (code != OPEN && code != STOP) return super.onTransact(code, data, reply, flags)
            data.enforceInterface(DESCRIPTOR)
            check(Binder.getCallingUid() == Process.myUid() && Binder.getCallingPid() != Process.myPid())
            if (code == STOP) {
                if (started.get()) Process.killProcess(Process.myPid())
            } else {
                val label = requireNotNull(data.readString())
                require(label.matches(Regex("[0-9a-f]{64}")))
                val child = ParcelFileDescriptor.CREATOR.createFromParcel(data)
                if (!started.compareAndSet(false, true)) {
                    child.close()
                    error("Private host already running")
                }
                // Android's default Java thread stack is smaller than Node's usual stack.
                Thread(null, { runHost(child, label) }, "fishbowl-node", 8L shl 20).start()
            }
            reply?.writeNoException()
            return true
        }
    }

    override fun onBind(intent: Intent) = endpoint as IBinder

    override fun onDestroy() {
        super.onDestroy()
        if (started.get()) Process.killProcess(Process.myPid())
    }

    private fun runHost(child: ParcelFileDescriptor, label: String) {
        try {
            val root = noBackupFilesDir.resolve("fishbowl")
            val home = root.resolve("state/$label")
            check(home.mkdirs() || home.isDirectory)
            val entry = ScriptAssets.install(assets, root)
            System.loadLibrary("fishbowl_node")
            runNode(entry.absolutePath, child.detachFd(), home.absolutePath)
        } catch (_: Exception) {
            // Close the socket without logging RPC contents, credentials or private paths.
        } catch (_: LinkageError) {
            // Native load failures are reported as host loss, never a Dart fallback.
        } finally {
            runCatching { child.close() }
            // node::Start may only be used once in a process. Never leave the
            // service cached for a different generation or terminate the UI.
            Process.killProcess(Process.myPid())
        }
    }

    private external fun runNode(entry: String, socketFd: Int, home: String): Int
}

internal object ScriptAssets {
    fun install(assets: AssetManager, root: File): File =
        install(root) { name -> assets.open("fishbowl/$name").use { it.readBytes() } }

    // Reinstall the small signed script tree for each process. No external or
    // downloaded code, and no stale JS can remain after an upstream file removal.
    internal fun install(root: File, read: (String) -> ByteArray): File {
        val code = root.resolve("code")
        check(!code.exists() || code.deleteRecursively())
        check(code.mkdirs())
        val prefix = code.canonicalPath + File.separator
        read("manifest.sha256").decodeToString().lineSequence().filter { it.isNotBlank() }.forEach {
            val name = it.substringAfter("  ")
            val output = code.resolve(name)
            require(output.canonicalPath.startsWith(prefix))
            val bytes = read(name)
            check(sha256(bytes) == it.substringBefore("  "))
            output.parentFile?.mkdirs()
            output.writeBytes(bytes)
            check(output.setReadOnly())
        }
        return code.resolve("island_host/entry.mjs").also { check(it.isFile) }
    }
}
