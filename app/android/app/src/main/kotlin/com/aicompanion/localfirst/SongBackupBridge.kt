package com.aicompanion.localfirst

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Handler
import android.os.Looper
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileNotFoundException
import java.security.KeyStore
import java.util.concurrent.Executors
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Device-local only. Neither the credential nor the upload policy belongs to a save. */
internal class SongBackupBridge(private val app: Context, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "little_whale/song_backup")
    private val main = Handler(Looper.getMainLooper())
    private val connectivity = app.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
    private var disposed = false
    private val callback = object : ConnectivityManager.NetworkCallback() {
        private fun changed() {
            // Ask Dart to re-check the current default route, never bind outside the VPN.
            main.post { if (!disposed) channel.invokeMethod("networkChanged", null) }
        }

        override fun onAvailable(network: Network) = changed()
        override fun onLost(network: Network) = changed()
        override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) = changed()
    }

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "online", "wifi" -> result.success(connected(call.method == "wifi"))
                "readToken", "saveToken", "auto", "wifiOnly", "saveAuto", "saveWifiOnly" -> {
                    serial.execute {
                        try {
                            val value = deviceSetting(call.method, call.arguments)
                            main.post { if (!disposed) result.success(value) }
                        } catch (_: Exception) {
                            // Do not serialize exception text, arguments, or stack traces.
                            main.post {
                                if (!disposed) result.error("song_storage", "歌曲备份设置读写失败", null)
                            }
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
        // Registration can fail on ROMs with a callback quota. Explicit checks still work.
        runCatching { connectivity?.registerDefaultNetworkCallback(callback) }
    }

    fun dispose() {
        disposed = true
        channel.setMethodCallHandler(null)
        runCatching { connectivity?.unregisterNetworkCallback(callback) }
    }

    private fun connected(wifiOnly: Boolean): Boolean = runCatching {
        val manager = connectivity ?: return false
        val network = manager.activeNetwork ?: return false
        val caps = manager.getNetworkCapabilities(network) ?: return false
        val online = caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
            caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
        // A VPN may advertise both VPN and its underlying transport. Reject ambiguous
        // mobile/Wi-Fi routes and VPNs that don't identify the underlying Wi-Fi.
        val wifi = caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
            !caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) &&
            !caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) &&
            !caps.hasTransport(NetworkCapabilities.TRANSPORT_BLUETOOTH)
        online && (!wifiOnly || wifi) && network == manager.activeNetwork
    }.getOrDefault(false)

    private fun deviceSetting(method: String, argument: Any?): Any? {
        if (method == "readToken") return readToken()
        if (method == "saveToken") {
            saveToken((argument as String).trim())
            return null
        }
        val prefs = app.getSharedPreferences("song_backup_policy", Context.MODE_PRIVATE)
        if (method == "auto" || method == "wifiOnly") return prefs.getBoolean(method, true)
        val name = if (method == "saveAuto") "auto" else "wifiOnly"
        check(prefs.edit().putBoolean(name, argument as Boolean).commit())
        return null
    }

    private fun tokenFile() = AtomicFile(File(app.noBackupFilesDir, "song_backup_token"))

    private fun tokenKey(create: Boolean): SecretKey {
        val store = KeyStore.getInstance(KEYSTORE).apply { load(null) }
        val key = store.getKey(ALIAS, null) as? SecretKey
        if (key != null) return key
        check(create)
        val purposes = KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
        val params = KeyGenParameterSpec.Builder(ALIAS, purposes)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build()
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE).apply {
            init(params)
        }.generateKey()
    }

    private fun readToken(): String {
        val bytes = try {
            tokenFile().readFully()
        } catch (_: FileNotFoundException) {
            return ""
        }
        check(bytes.size > IV_BYTES + 16)
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.DECRYPT_MODE, tokenKey(false), GCMParameterSpec(128, bytes, 0, IV_BYTES))
        return String(cipher.doFinal(bytes, IV_BYTES, bytes.size - IV_BYTES), Charsets.UTF_8)
    }

    private fun saveToken(token: String) {
        val file = tokenFile()
        if (token.isEmpty()) {
            file.delete()
            check(!file.baseFile.exists())
            return
        }
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, tokenKey(true))
        val iv = cipher.iv
        check(iv.size == IV_BYTES)
        val encrypted = cipher.doFinal(token.toByteArray(Charsets.UTF_8))
        val output = file.startWrite()
        try {
            output.write(iv)
            output.write(encrypted)
            file.finishWrite(output)
        } catch (e: Exception) {
            file.failWrite(output)
            throw e
        }
    }

    private companion object {
        // Serialize across Flutter engine recreation. Keystore work must stay off the UI thread.
        val serial = Executors.newSingleThreadExecutor()
        const val KEYSTORE = "AndroidKeyStore"
        const val ALIAS = "little_whale.song_backup.v1"
        const val TRANSFORMATION = "AES/GCM/NoPadding"
        const val IV_BYTES = 12
    }
}
