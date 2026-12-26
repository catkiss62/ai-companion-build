package com.aicompanion.localfirst

import android.content.Context
import com.catkiss62.geniettsbenchmark.SystemAudioPolicy
import java.io.File
import java.security.MessageDigest

/** Process-scoped bridge to the isolated Genie/Jiuhu runtime plus main-process playback. */
class NativeTtsEngine private constructor(context: Context) {
    private val appContext = context.applicationContext
    private val client = IsolatedGenieTtsClient(appContext)
    private val player = WavAudioPlayer()

    @Volatile private var activeLanguage = "zh"
    @Volatile private var speed = 1.0
    @Volatile private var pitch = 1.0
    @Volatile private var volume = 1.0
    @Volatile private var speechGeneration = 0L
    private val voiceExports = VoiceExportOwnership()

    @Synchronized fun claimVoiceExport(host: String): Long? =
        voiceExports.claim(host, speechGeneration, PlaybackSessionRegistry.snapshot()["phase"] == "idle")

    @Synchronized private fun exportCurrent(host: String, id: Long): Boolean =
        voiceExports.current(host, id, speechGeneration) &&
            PlaybackSessionRegistry.snapshot()["phase"] == "idle"

    fun generateVoiceExport(host: String, id: Long, text: String, language: String, voice: String): ByteArray {
        check(text.isNotBlank() && text.length <= 120) { "voice_export_text" }
        check(language in setOf("zh", "ja", "en")) { "voice_export_language" }
        check(exportCurrent(host, id)) { "voice_export_preempted" }
        // Capture the CHILD generation before the final main-process check.
        // A late request after App Stop cannot start with a newer child token.
        val childGeneration = client.currentGeneration()
        check(exportCurrent(host, id)) { "voice_export_preempted" }
        val path = client.generateToFileAtGeneration(text, language, normalizeVoice(voice), 1.0, childGeneration)
        check(path.isNotBlank()) { "voice_export_preempted" }
        val output = File(path)
        return try {
            check(exportCurrent(host, id)) { "voice_export_preempted" }
            check(output.isFile && output.length() in 44L..8_388_608L) { "voice_export_audio" }
            output.readBytes()
        } finally { output.delete() }
    }

    fun tuneVoiceExport(host: String, id: Long, wav: ByteArray, exportPitch: Double): ByteArray {
        check(exportCurrent(host, id)) { "voice_export_preempted" }
        val output = VoiceExportPcmTuning.apply(wav, exportPitch) { !exportCurrent(host, id) }
        check(exportCurrent(host, id)) { "voice_export_preempted" }
        return output
    }

    @Synchronized fun endVoiceExport(host: String, id: Long, cancel: Boolean) {
        // A delayed cancellation cannot stop a newer App playback or export.
        if (voiceExports.finish(host, id, speechGeneration) && cancel) client.stop()
    }

    @Synchronized fun cancelVoiceExports(host: String) {
        voiceExports.owned(host)?.let { endVoiceExport(host, it, true) }
    }

    fun requirePlaybackOwner(lease: Long?) {
        if (lease != null) check(lease == generationToken()) { "stale_playback_owner" }
    }
    @Synchronized fun claimPlayback(host: String, messageId: String): Long {
        stop()
        PlaybackSessionRegistry.claim(speechGeneration, host, messageId)
        return speechGeneration
    }
    @Synchronized fun stopPlayback(lease: Long?) {
        if (lease != null && lease != speechGeneration) return
        stop()
    }
    // A button may belong to a foreground or background FlutterEngine.
    // Check inside the same lock that transfers playback to the next owner.
    @Synchronized fun stopOverlaySpeech(lease: Long, messageId: String) {
        if (lease == speechGeneration && PlaybackSessionRegistry.ownsSpeech(lease, messageId)) stop()
    }
    @Synchronized fun controlPlayback(lease: Long?, action: () -> Unit) {
        requirePlaybackOwner(lease)
        action()
    }

    fun status(): Map<String, Any> = try {
        client.status().toMutableMap().apply {
            this["processIsolation"] = "private_process"
            val checkpoint = TtsProcessCheckpoint.read(appContext)
            if (checkpoint.isNotEmpty()) this["lastProcessCheckpoint"] = checkpoint
        }
    } catch (error: Throwable) {
        failureStatus(error)
    }

    /** Main-process packaged-resource probe. No child bind or model preparation. */
    fun localStatus(): Map<String, Any> {
        val packaged = runCatching {
            appContext.assets.open("benchmark/manifest.json").use { true }
        }.getOrDefault(false)
        return mapOf(
            "available" to packaged,
            "initialized" to false,
            "engine" to "Genie-TTS v0.7.6 core · 小酒狐 · isolated ONNX Runtime",
            "integrity" to "unchecked",
            "diagnosticStage" to "packaged_asset_check",
            "runtimeProfile" to "not_started",
            "detail" to if (packaged) "APK 资源已找到；语音进程尚未校验"
                else "APK 中没有 Genie TTS 资源",
        )
    }

    fun verifyArtifacts(): Map<String, Any> = client.verifyArtifacts()

    fun initialize(language: String = "zh"): Map<String, Any> {
        activeLanguage = normalizeLanguage(language)
        return client.initialize(activeLanguage).also {
            recordUnreadyStatus(it, "initialize_failed", activeLanguage)
        }
    }

    fun prepareLanguage(language: String): Map<String, Any> {
        activeLanguage = normalizeLanguage(language)
        return client.prepareLanguage(activeLanguage).also {
            recordUnreadyStatus(it, "frontend_switch_failed", activeLanguage)
        }
    }

    fun configureAutoAffinity(enabled: Boolean, generation: Long? = null): Map<String, Any> {
        val current = runCatching { client.status() }.getOrNull()
        if (current?.get("autoAffinityEnabled") == enabled) return current
        synchronized(this) {
            requirePlaybackOwner(generation)
            if (generation == null) stop() else player.stop()
        }
        return client.configureAutoAffinity(enabled)
    }

    fun importChineseRoberta(path: String): Map<String, Any> = client.importChineseRoberta(path)

    fun diagnose(language: String = "zh"): Map<String, Any> {
        val normalized = normalizeLanguage(language)
        val text = when (normalized) {
            "en" -> "I am right here with you."
            "ja" -> "ここにいるよ。"
            else -> "你好，我在这里。"
        }
        return try {
            val wav = generate(text, normalized, "daily")
            status().toMutableMap().apply {
                this["diagnosticOk"] = wav != null && wav.size >= 44
                this["wavBytes"] = wav?.size ?: 0
            }
        } catch (_: Throwable) {
            status().toMutableMap().apply { this["diagnosticOk"] = false }
        }
    }

    fun isSilentOrVibrate(): Boolean = SystemAudioPolicy.isSilentOrVibrate(appContext)

    fun generationToken(): Long = synchronized(this) { speechGeneration }

    fun generate(
        text: String,
        language: String = activeLanguage,
        voice: String = "daily",
        segmentIndex: Int = -1,
        generation: Long = generationToken(),
    ): ByteArray? {
        if (text.isBlank() || generation != generationToken()) return null
        val nextLanguage = normalizeLanguage(language)
        activeLanguage = nextLanguage
        val normalizedVoice = normalizeVoice(voice)
        val textHash = sha256(text.trim())
        val path = try {
            client.generateToFile(
                text = text,
                language = nextLanguage,
                voice = normalizedVoice,
                speed = speed,
            )
        } catch (error: Throwable) {
            if (generation != generationToken() && error is Exception) return null
            val checkpoint = TtsProcessCheckpoint.read(appContext)
            RuntimeDiagnosticStore.record(
                appContext,
                category = "tts",
                phase = "generation_failed",
                severity = "error",
                code = error.javaClass.simpleName,
                metadata = mapOf(
                    "failureType" to TtsFailureCategory.of(error),
                    "language" to nextLanguage,
                    "voice" to normalizedVoice,
                    "segmentIndex" to segmentIndex,
                    "inputChars" to text.length,
                    "textSha256" to textHash,
                    "stage" to checkpoint["stage"],
                    "runtimeProfile" to checkpoint["runtimeProfile"],
                    "phoneCount" to checkpoint["phoneCount"],
                    "phoneMin" to checkpoint["phoneMin"],
                    "phoneMax" to checkpoint["phoneMax"],
                    "phoneHash" to checkpoint["phoneHash"],
                    "semanticCount" to checkpoint["semanticCount"],
                    "semanticHash" to checkpoint["semanticHash"],
                    "referenceCaseId" to checkpoint["referenceCaseId"],
                    "inputCharacterClasses" to checkpoint["inputCharacterClasses"],
                    "normalizedCharacterClasses" to checkpoint["normalizedCharacterClasses"],
                    "validPhoneCount" to checkpoint["validPhoneCount"],
                    "decoderIterations" to checkpoint["decoderIterations"],
                    "immediateStop" to checkpoint["immediateStop"],
                    "pcmDurationMs" to checkpoint["pcmDurationMs"],
                    "pcmHash" to checkpoint["pcmHash"],
                    "referenceEchoSuspected" to checkpoint["referenceEchoSuspected"],
                    "referenceEchoReason" to checkpoint["referenceEchoReason"],
                    "referenceEchoScore" to checkpoint["referenceEchoScore"],
                ),
                durable = true,
            )
            throw error
        }
        if (path.isBlank() || generation != generationToken()) {
            if (path.isNotBlank()) File(path).delete()
            return null
        }
        val output = File(path)
        return try {
            check(output.isFile) { "Genie TTS 子进程未返回音频文件" }
            output.readBytes().also {
                check(it.size >= 44) { "Genie TTS returned invalid WAV data" }
                val checkpoint = TtsProcessCheckpoint.read(appContext)
                RuntimeDiagnosticStore.record(
                    appContext,
                    category = "tts",
                    phase = "generation_ready",
                    metadata = mapOf(
                        "language" to nextLanguage,
                        "voice" to normalizedVoice,
                        "segmentIndex" to segmentIndex,
                        "inputChars" to text.length,
                        "textSha256" to textHash,
                        "wavBytes" to it.size,
                        "stage" to checkpoint["stage"],
                        "runtimeProfile" to checkpoint["runtimeProfile"],
                        "phoneCount" to checkpoint["phoneCount"],
                        "phoneMin" to checkpoint["phoneMin"],
                        "phoneMax" to checkpoint["phoneMax"],
                        "phoneHash" to checkpoint["phoneHash"],
                        "semanticCount" to checkpoint["semanticCount"],
                        "semanticHash" to checkpoint["semanticHash"],
                        "referenceCaseId" to checkpoint["referenceCaseId"],
                        "inputCharacterClasses" to checkpoint["inputCharacterClasses"],
                        "normalizedCharacterClasses" to checkpoint["normalizedCharacterClasses"],
                        "validPhoneCount" to checkpoint["validPhoneCount"],
                        "decoderIterations" to checkpoint["decoderIterations"],
                        "immediateStop" to checkpoint["immediateStop"],
                        "pcmDurationMs" to checkpoint["pcmDurationMs"],
                        "pcmHash" to checkpoint["pcmHash"],
                        "referenceEchoSuspected" to checkpoint["referenceEchoSuspected"],
                        "referenceEchoReason" to checkpoint["referenceEchoReason"],
                        "referenceEchoScore" to checkpoint["referenceEchoScore"],
                    ),
                )
            }
        } finally {
            output.delete()
        }
    }

    @Synchronized fun beginAudioStream(generation: Long = generationToken()): Boolean {
        if (generation != generationToken()) return false
        if (SystemAudioPolicy.isSilentOrVibrate(appContext)) {
            player.stop()
            return false
        }
        player.setSpeed(speed.toFloat())
        player.setPitch(pitch.toFloat())
        player.setVolume(volume.toFloat())
        player.beginStream(owner = generation) {
            if (generation != generationToken()) return@beginStream
            PlaybackSessionRegistry.phase(generation, "playing")
            RuntimeDiagnosticStore.record(
                appContext,
                category = "tts",
                phase = "audio_playback",
                metadata = mapOf("stage" to "audio_playback"),
                durable = true,
            )
        }
        return true
    }

    fun enqueueAudio(
        wav: ByteArray,
        speedMultiplier: Double = 1.0,
        generation: Long = generationToken(),
        presentation: Map<*, *>? = null,
    ): Boolean {
        if (wav.isEmpty() || generation != generationToken()) return false
        return player.enqueueStream(
            wav,
            (speed * speedMultiplier).coerceIn(0.5, 2.0).toFloat(),
            owner = generation,
            presentation = presentation,
        )
    }

    fun playbackSnapshot(): Map<String, Any> {
        val identity = PlaybackSessionRegistry.snapshot()
        val progress = player.presentationSnapshot()
        val current = PlaybackSessionRegistry.snapshot()
        if (identity["version"] != current["version"] ||
            progress["playback_lease"] != current["lease"]) return current
        val media = appContext.getSystemService(android.media.AudioManager::class.java)
        val audible = progress["audible"] == true &&
            media.getStreamVolume(android.media.AudioManager.STREAM_MUSIC) > 0 &&
            !media.isStreamMute(android.media.AudioManager.STREAM_MUSIC)
        return current + progress + mapOf("audible" to audible)
    }

    fun finishAudioStream(generation: Long = generationToken()): Boolean {
        if (generation != generationToken()) return false
        val played = player.finishStream(owner = generation)
        if (!played || generation != generationToken()) return false
        RuntimeDiagnosticStore.record(
            appContext,
            category = "tts",
            phase = "audio_complete",
            metadata = mapOf("stage" to "audio_complete"),
        )
        PlaybackSessionRegistry.phase(generation, "idle")
        return true
    }

    fun speak(text: String) {
        stop()
        val generation = generationToken()
        val audio = generate(text, generation = generation) ?: return
        beginAudioStream(generation)
        enqueueAudio(audio, generation = generation)
        finishAudioStream(generation)
    }

    @Synchronized fun stop() {
        voiceExports.invalidate()
        PlaybackSessionRegistry.invalidate(speechGeneration)
        speechGeneration += 1L
        client.stop()
        player.stop()
    }

    fun pause() = player.pause()
    fun resume() = player.resume()
    fun setSpeed(value: Double) {
        speed = value.coerceIn(0.5, 2.0)
        player.setSpeed(speed.toFloat())
    }
    fun setPitch(value: Double) {
        pitch = value.coerceIn(0.5, 2.0)
        player.setPitch(pitch.toFloat())
    }
    fun setVolume(value: Double) {
        volume = value.coerceIn(0.0, 2.0)
        player.setVolume(volume.toFloat())
    }

    fun release() {
        stop()
        client.releaseRuntime()
    }

    private fun failureStatus(error: Throwable): Map<String, Any> = mapOf(
        "available" to false,
        "initialized" to false,
        "engine" to "Genie-TTS v0.7.6 core · 小酒狐 · isolated ONNX Runtime",
        "integrity" to "unknown",
        "artifactCount" to 0,
        "goldenReference" to "918a26bf55d7e06dffd08277c6a4bcb703f5b17b",
        "diagnosticStage" to "child_process_unavailable",
        "diagnosticTrace" to listOf("private_process", "child_process_unavailable"),
        "runtimeProfile" to "unknown",
        "autoAffinityEnabled" to false,
        "detail" to (error.message ?: error.javaClass.simpleName),
        "processIsolation" to "private_process",
        "lastProcessCheckpoint" to TtsProcessCheckpoint.read(appContext),
    )

    private fun recordUnreadyStatus(
        status: Map<String, Any>,
        phase: String,
        language: String,
    ) {
        if (status["initialized"] == true) return
        RuntimeDiagnosticStore.record(
            appContext,
            category = "tts",
            phase = phase,
            severity = "error",
            code = status["diagnosticCode"]?.toString()?.ifBlank {
                "not_initialized"
            } ?: "not_initialized",
            metadata = mapOf(
                "language" to language,
                "stage" to status["diagnosticStage"],
            ),
            durable = true,
        )
    }

    private fun normalizeLanguage(value: String) =
        value.takeIf { it == "zh" || it == "ja" || it == "en" } ?: "zh"

    private fun normalizeVoice(value: String) =
        value.takeIf { it == "daily" || it == "gentle" || it == "lively" || it == "cute" }
            ?: "daily"

    private fun sha256(value: String): String = MessageDigest
        .getInstance("SHA-256")
        .digest(value.toByteArray(Charsets.UTF_8))
        .joinToString("") { byte -> "%02x".format(byte) }

    companion object {
        @Volatile private var instance: NativeTtsEngine? = null

        fun shared(context: Context): NativeTtsEngine =
            instance ?: synchronized(this) {
                instance ?: NativeTtsEngine(context.applicationContext).also { instance = it }
            }
    }
}
