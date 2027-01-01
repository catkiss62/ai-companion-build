package com.aicompanion.localfirst

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

/**
 * Small bounded, redacted native diagnostic ring.
 *
 * This store must never contain relationship/chat/reference plaintext, API
 * secrets, raw notification/accessibility text, full device ids, endpoint ids,
 * snapshot ids, lineages or filesystem paths. It exists only to explain real
 * Android/TTS failures during the first device checkpoint.
 */
object RuntimeDiagnosticStore {
    private const val PREFS = "companion_runtime_diagnostics"
    private const val KEY_EVENTS = "events_v1"
    private const val MAX_EVENTS = 160
    private const val MAX_AGE_MS = 30L * 24L * 60L * 60L * 1000L
    @Volatile private var generation = 0L
    private val valleyWriter = ThreadPoolExecutor(
        0, 1, 30L, TimeUnit.SECONDS, ArrayBlockingQueue<Runnable>(64),
        ThreadPoolExecutor.DiscardPolicy(),
    )

    internal fun recordValleyAsync(
        app: Context, phase: String, code: String, fields: Map<String, Any?>,
    ) {
        val captured = generation
        valleyWriter.execute {
            synchronized(this) {
                // Do not restore queued events after the user clears diagnostics.
                if (generation == captured) {
                    record(app, "valley_decision", phase, code = code, metadata = fields)
                }
            }
        }
    }

    @Synchronized
    fun record(
        context: Context,
        category: String,
        phase: String,
        severity: String = "info",
        code: String = "",
        detail: String = "",
        metadata: Map<String, Any?> = emptyMap(),
        durable: Boolean = false,
    ) {
        runCatching {
            val now = System.currentTimeMillis()
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            val existing = runCatching { JSONArray(prefs.getString(KEY_EVENTS, "[]") ?: "[]") }
                .getOrDefault(JSONArray())
            val kept = JSONArray()
            val minTime = now - MAX_AGE_MS
            val start = (existing.length() - (MAX_EVENTS - 1)).coerceAtLeast(0)
            for (i in start until existing.length()) {
                val item = existing.optJSONObject(i) ?: continue
                if (item.optLong("at", 0L) >= minTime) kept.put(item)
            }
            val safeMetadata = JSONObject()
            metadata.forEach { (key, value) ->
                if (category == "valley_decision") {
                    ValleyDecisionPolicy.field(key, value)?.let { safeMetadata.put(key, it) }
                    return@forEach
                }
                when (key) {
                    "generation", "sourceGeneration", "targetActivationGeneration",
                    "payloadBytes", "totalBytes", "sdk", "count", "inputChars",
                    "windowAgeMs", "inputAgeMs", "afterStopMs",
                    "pssKb", "rssKb", "threads", "segmentIndex", "wavBytes",
                    "phoneCount", "phoneMin", "phoneMax", "semanticCount",
                    "validPhoneCount", "decoderIterations", "pcmDurationMs" ->
                        if (value is Number) safeMetadata.put(key, value)
                    "modelsReady", "immediateStop", "referenceEchoSuspected" ->
                        if (value is Boolean) safeMetadata.put(key, value)
                    "direction", "operation", "transport", "state", "language",
                    "runtimeProfile" ->
                        safeMetadata.put(key, DiagnosticRedaction.safeToken(value?.toString().orEmpty(), 48))
                    "stage", "loaderPolicy", "failureType", "failureTarget",
                    "inputCharacterClasses", "normalizedCharacterClasses",
                    "referenceEchoReason" ->
                        safeMetadata.put(key, DiagnosticRedaction.safeToken(value?.toString().orEmpty(), 160))
                    "voice", "referenceCaseId", "stackFp", "textSha256", "phoneHash", "semanticHash", "pcmHash" ->
                        safeMetadata.put(key, DiagnosticRedaction.safeToken(value?.toString().orEmpty(), 96))
                    "referenceEchoScore" ->
                        if (value is Number) safeMetadata.put(key, value.toDouble().coerceIn(-1.0, 1.0))
                    "endpointId", "snapshotId", "lineageId", "sourceDeviceId", "targetDeviceId", "stateSha256" -> {
                        if (!value?.toString().isNullOrBlank()) safeMetadata.put("${key}Fp", DiagnosticRedaction.fingerprint(value.toString()))
                    }
                }
            }
            kept.put(
                JSONObject()
                    .put("at", now)
                    .put("category", DiagnosticRedaction.safeToken(category, 32))
                    .put("phase", DiagnosticRedaction.safeToken(phase, 64))
                    .put("severity", DiagnosticRedaction.safeToken(severity, 16))
                    .put("code", DiagnosticRedaction.safeToken(code, 80))
                    .put("detail", DiagnosticRedaction.sanitizeDetail(detail))
                    .put("metadata", safeMetadata),
            )
            while (kept.length() > MAX_EVENTS) kept.remove(0)
            val editor = prefs.edit().putString(KEY_EVENTS, kept.toString())
            if (durable) editor.commit() else editor.apply()
        }
    }

    fun recordDartError(context: Context, runtime: String, source: String,
                        errorType: String, stackFp: String, frame: String) {
        if (runtime !in setOf("foreground", "background") ||
            source !in setOf("flutter", "platform") ||
            !stackFp.matches(Regex("[a-f0-9]{64}"))) return
        record(context, category = "dart", phase = source, severity = "error",
            code = DiagnosticRedaction.safeToken(errorType, 80),
            metadata = mapOf("runtimeProfile" to runtime, "stackFp" to stackFp,
                "failureTarget" to DiagnosticRedaction.safeToken(frame, 120)), durable = true)
    }

    @Synchronized
    fun snapshot(context: Context, limit: Int = 120): List<Map<String, Any?>> {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val array = runCatching { JSONArray(prefs.getString(KEY_EVENTS, "[]") ?: "[]") }
            .getOrDefault(JSONArray())
        val safeLimit = limit.coerceIn(1, MAX_EVENTS)
        val start = (array.length() - safeLimit).coerceAtLeast(0)
        val minTime = System.currentTimeMillis() - MAX_AGE_MS
        val result = ArrayList<Map<String, Any?>>()
        for (i in start until array.length()) {
            val obj = array.optJSONObject(i) ?: continue
            if (obj.optLong("at", 0L) < minTime) continue
            val metaObj = obj.optJSONObject("metadata") ?: JSONObject()
            val meta = HashMap<String, Any?>()
            val keys = metaObj.keys()
            while (keys.hasNext()) {
                val key = keys.next()
                meta[key] = metaObj.opt(key)?.takeUnless { it == JSONObject.NULL }
            }
            result += mapOf(
                "at" to obj.optLong("at", 0L),
                "category" to obj.optString("category"),
                "phase" to obj.optString("phase"),
                "severity" to obj.optString("severity"),
                "code" to obj.optString("code"),
                "detail" to obj.optString("detail"),
                "metadata" to meta,
            )
        }
        return result
    }

    @Synchronized
    fun clear(context: Context) {
        generation++
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().remove(KEY_EVENTS).apply()
    }

}
