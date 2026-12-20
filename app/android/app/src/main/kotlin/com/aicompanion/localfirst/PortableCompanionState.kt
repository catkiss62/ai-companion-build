package com.aicompanion.localfirst

import android.content.Context
import android.content.SharedPreferences
import com.catkiss.senlive2dcompanion.Live2DProfiles
import com.catkiss.senlive2dcompanion.CaicaiModelRepository
import java.io.File
import java.io.IOException

/** Portable user preferences only. Runtime receipts, unread counters and leases stay local. */
class PortableCompanionState(
    private val context: Context,
    private val models: CaicaiModelRepository,
    private val refreshPreferences: () -> Unit = {},
    private val releaseModel: () -> Unit,
) {
    private var token: String? = null
    private var previous = emptyMap<String, Map<String, Any?>>()
    private var previousIndex = emptyMap<String, Any?>()
    private var applied = false
    private var modelsTouched = false
    val busy: Boolean get() = token != null

    fun begin(exporting: Boolean = false): Map<String, Any> {
        check(!busy) { "存档操作正在进行" }
        val lease = models.beginPortableSnapshot(exporting = exporting)
        try {
            val deepseek = CaicaiModelRepository(context, Live2DProfiles.DEEPSEEK)
            if (!exporting) {
                require(!Live2DProfiles.selectionPending ||
                    !CaicaiModelRepository(context, Live2DProfiles.selected(context)).currentModels().available) {
                    "模型切换尚未显示确认，请先打开聊天后再恢复"
                }
                require(!deepseek.isPending()) { "DeepSeek导入尚未完成渲染确认，请先打开聊天" }
            }
            // "active" is the persisted last confirmed profile. The requested
            // selection lives in memory only. A ZIP fingerprint, on the other
            // hand, can be written before the first frame; don't export it yet.
            val pendingFingerprints = buildSet {
                if (exporting && models.isPending()) add("caicaiFingerprint")
                if (exporting && deepseek.isPending()) add("deepseekFingerprint")
            }
            previous = allFields.mapValues { (group, keys) ->
                val all = prefs(group).all
                keys.keys.filter { all.containsKey(it) &&
                    (group != Live2DProfiles.REGISTRY || it !in pendingFingerprints)
                }.associateWith { all[it] }
            }
            previousIndex = if (exporting) emptyMap() else prefs("caicai_live2d").all.toMap()
            token = lease
            applied = false
            modelsTouched = false
            // New exports read preferences only. Legacy restore validates its
            // incoming model tree separately; neither needs the old tree valid.
            return mapOf("token" to lease, "live2dDirectory" to models.portableDirectory(lease, validateInstalled = false).path,
                "preferences" to previous, "recoveryState" to mapOf("index" to encodeIndex(previousIndex)))
        } catch (error: Throwable) {
            models.endPortableSnapshot(lease)
            token = null; applied = false; previous = emptyMap(); previousIndex = emptyMap()
            throw error
        }
    }

    fun validate(lease: String, directory: String) {
        requireToken(lease)
        require(!models.isPortableExport(lease)) { "只读备份不能导入模型" }
        val file = File(directory).canonicalFile
        require(file.path.startsWith(context.filesDir.canonicalPath + File.separator) ||
            file.path.startsWith(context.cacheDir.canonicalPath + File.separator)) { "模型暂存路径无效" }
        models.validatePortableDirectory(file)
    }

    fun apply(lease: String, raw: Map<*, *>, restoreModels: Boolean = true) {
        requireToken(lease)
        require(!models.isPortableExport(lease)) { "只读备份不能恢复设置" }
        val values = validatedPreferences(raw) // Validate the entire input before any write.
        if (restoreModels) releaseModel()
        applied = true // Partial preference/index writes must also roll back.
        for ((group, keys) in allFields) {
            val incoming = values[group] ?: continue
            val target = prefs(group)
            // Compare only portable keys. Missing portable keys must still
            // remove old values; unrelated local fields must survive.
            if (!restoreModels) {
                val current = target.all
                if (keys.keys.all { current.containsKey(it) == incoming.containsKey(it) &&
                        current[it] == incoming[it] }) continue
            }
            replace(target, keys.keys, incoming)
        }
        if(!values.containsKey(Live2DProfiles.REGISTRY) && !prefs(Live2DProfiles.REGISTRY).edit().putString("active",Live2DProfiles.CAICAI).commit()) throw IOException("无法保存恢复后的模型选择")
        if (restoreModels) {
            modelsTouched = true
            models.installPortableIndex(lease)
        }
    }

    fun finish(lease: String, commit: Boolean) {
        requireToken(lease)
        var failure: Throwable? = null
        try {
            if (applied && !commit) {
                for ((group, keys) in allFields) replace(prefs(group), keys.keys, previous.getValue(group))
                if (modelsTouched) replace(prefs("caicai_live2d"), prefs("caicai_live2d").all.keys.union(previousIndex.keys), previousIndex)
            }
            if (modelsTouched && commit) models.finishPortableInstall(lease)
        } catch (error: Throwable) {
            failure = error
            throw error
        } finally {
            try {
                // Read final committed/rolled-back values, never the temporary apply.
                if (applied) Live2DProfiles.restored(context)
                if (applied && !modelsTouched) refreshPreferences()
            } catch (error: Throwable) {
                if (failure != null) failure.addSuppressed(error) else throw error
            } finally {
                try { models.endPortableSnapshot(lease) } finally {
                    token = null; applied = false; modelsTouched = false; previous = emptyMap(); previousIndex = emptyMap()
                }
            }
        }
    }

    private fun avatarFields(profile: String): Map<String, Map<String, Any>> {
        val groups = when (profile) {
            Live2DProfiles.CAICAI -> listOf("caicai_stage", "caicai_appearance")
            Live2DProfiles.DEEPSEEK -> listOf("deepseek_stage", "deepseek_appearance", "deepseek_motion")
            else -> throw IOException("未知 Live2D 模型")
        }
        return groups.associateWith { group -> allFields.getValue(group).filterKeys { !it.startsWith("rightEar") } }
    }

    fun captureAvatar(profile: String): Map<String, Map<String, *>> =
        avatarFields(profile).mapValues { (group, fields) -> prefs(group).all.filterKeys { it in fields } }

    fun validateAvatar(profile: String, raw: Map<*, *>): Map<String, Map<String, Any?>> {
        val schema = avatarFields(profile)
        require(raw.keys == schema.keys)
        return validateGroups(raw, schema)
    }

    fun applyAvatar(profile: String, raw: Map<*, *>) {
        val schema = avatarFields(profile)
        val checked = validateAvatar(profile, raw)
        val previous = captureAvatar(profile)
        try {
            for ((group, fields) in schema) replace(prefs(group), fields.keys, checked.getValue(group))
            refreshPreferences()
        } catch (e: Exception) {
            for ((group, fields) in schema) replace(prefs(group), fields.keys, previous.getValue(group))
            refreshPreferences()
            throw e
        }
    }

    fun dispose() { token?.let { runCatching { finish(it, false) } } }
    private fun requireToken(lease: String) { require(token == lease && lease.isNotEmpty()) { "存档租约失效" } }
    private fun prefs(group: String) = context.getSharedPreferences(group, Context.MODE_PRIVATE)

    companion object {
    private fun replace(prefs: SharedPreferences, keys: Set<String>, values: Map<String, Any?>) {
        val edit = prefs.edit()
        keys.forEach { edit.remove(it) }
        values.forEach { (key, value) -> when (value) {
            is Float -> edit.putFloat(key, value)
            is Int -> edit.putInt(key, value)
            is Long -> edit.putLong(key, value)
            is Boolean -> edit.putBoolean(key, value)
            is String -> edit.putString(key, value)
            is Set<*> -> edit.putStringSet(key, value.map { it as String }.toSet())
            null -> edit.remove(key)
            else -> throw IOException("不支持的存档设置类型")
        } }
        if (!edit.commit()) throw IOException("无法写入存档设置")
    }

        private fun encodeIndex(index: Map<String, Any?>): Map<String, Any> = index.mapValues { (_, value) ->
            val type = when (value) {
                is Float -> "float"; is Int -> "int"; is Long -> "long"
                is Boolean -> "boolean"; is String -> "string"; is Set<*> -> "set"
                else -> throw IOException("模型索引包含未知类型")
            }
            mapOf("type" to type, "value" to if (value is Set<*>) value.toList() else value)
        }

        /** Restart recovery uses the same private journal as SQLite/files. No Activity needed. */
        fun recover(context: Context, raw: Map<*, *>, localState: Map<*, *>,
                    restoreModels: Boolean, committed: Boolean,
                    releaseModel: () -> Unit = {}, refreshPreferences: () -> Unit = {}) {
            val values = validatedPreferences(raw)
            if (restoreModels) releaseModel()
            for ((group, keys) in allFields) {
                if(values.containsKey(group)) replace(context.getSharedPreferences(group, Context.MODE_PRIVATE), keys.keys, values.getValue(group))
            }
            if(!values.containsKey(Live2DProfiles.REGISTRY) && !context.getSharedPreferences(Live2DProfiles.REGISTRY,Context.MODE_PRIVATE).edit().putString("active",Live2DProfiles.CAICAI).commit()) throw IOException("无法恢复模型选择")
            Live2DProfiles.restored(context)
            if (restoreModels) {
                if (committed) {
                    val repository = CaicaiModelRepository(context)
                    val lease = repository.beginPortableSnapshot()
                    try { repository.installPortableIndex(lease); repository.finishPortableInstall(lease) }
                    finally { repository.endPortableSnapshot(lease) }
                } else {
                    val encoded = localState["index"] as? Map<*, *>
                        ?: throw IOException("恢复日志缺少原模型索引")
                    val old = encoded.entries.associate { (key, rawValue) ->
                        val item = rawValue as? Map<*, *> ?: throw IOException("模型索引日志无效")
                        val v = item["value"]
                        val value: Any = when (item["type"]) {
                            "float" -> (v as Number).toFloat()
                            "int" -> (v as Number).toInt()
                            "long" -> (v as Number).toLong()
                            "boolean" -> v as Boolean
                            "string" -> v as String
                            "set" -> (v as List<*>).map { it as String }.toSet()
                            else -> throw IOException("模型索引类型无效")
                        }
                        key as String to value
                    }
                    val prefs = context.getSharedPreferences("caicai_live2d", Context.MODE_PRIVATE)
                    replace(prefs, prefs.all.keys.union(old.keys), old)
                }
            } else {
                // Settings-only recovery never destroys/recreates a live model.
                refreshPreferences()
            }
        }

        // Ranges mirror the existing stage/pet controls; no permission or identity is portable.
        private val fields: Map<String, Map<String, Any>> = mapOf(
            "caicai_stage" to mapOf("motionGain" to .5f..1.5f, "motionSpeed" to .65f..1.6f,
                "legPivot" to .65f.. .98f, "scale" to .01f..100f, "x" to -100f..100f, "y" to -100f..100f,
                "headLeft" to -100f..100f, "headTop" to -100f..100f, "headRight" to -100f..100f, "headBottom" to -100f..100f,
                "rightEarX" to -1f..1f, "rightEarY" to -1f..1f, "rightEarRotation" to -45f..45f),
            "overlay_state" to mapOf("entry_mode" to setOf("bubble", "pet"),
                "dialogue_color" to setOf("purple", "gold", "pink"),
                "pet_size" to setOf("small", "medium", "large"),
                "pet_motion_mode" to setOf("free", "edge", "half_top", "half_bottom", "half_left", "half_right"),
                "pet_mobility_mode" to setOf("mobile", "stationary"), "pet_dock_edge" to setOf("", "left", "right", "top", "bottom"),
                "bubble_x" to -100000..100000, "bubble_y" to -100000..100000,
                "pet_x" to -100000..100000, "pet_y" to -100000..100000,
                "bubble_retracted_left" to true,
                "pet_wide_window_position_migrated" to true, "pet_visual_width_restored_v278" to true,
                "pet_standing_touch_window_v280" to true, "pet_alpha_wide_window_v281" to true,
                "pet_square_window_position_restored" to true,
                "pet_experimental_scale" to .5f..2.5f, "pet_experimental_width_scale" to .5f..1.5f,
                "pet_experimental_x_dp" to -80f..80f, "pet_experimental_y_dp" to -80f..80f,
                "pet_experimental_gamma" to .5f..1.25f, "pet_experimental_levels_black" to 0..100,
                "pet_experimental_levels_white" to 150..255, "pet_experimental_saturation" to .5f..2f),
            "companion_runtime" to mapOf("overlay_user_enabled" to true, "word_slice_best" to 0..Int.MAX_VALUE),
        )
        private val profileFields: Map<String,Map<String,Any>> = mapOf(
            "deepseek_stage" to (fields.getValue("caicai_stage").filterKeys { !it.startsWith("rightEar") } +
                mapOf("anchorX" to 0f..1f, "anchorY" to 0f..1f)),
            "deepseek_appearance" to mapOf("key11" to 0f..1f,"key12" to 0f..1f,"Clothes1" to .5f..1f,
                "Clothes4" to 0f..1f,"MouthPressLipOpen" to -1f..1f,"smallForm" to 0f..1f),
            "deepseek_motion" to mapOf("jevEnabled" to true, "strongExpression" to true, "continuousSpeech" to true, "expressiveSpeech" to true, "speechIdlePercent" to 0..100),
            "caicai_appearance" to mapOf("1白袜" to true,"丝袜带子" to true,"双马尾" to true,"发带" to true),
            Live2DProfiles.REGISTRY to mapOf("active" to setOf(Live2DProfiles.CAICAI,Live2DProfiles.DEEPSEEK),
                "caicaiFingerprint" to Regex("[0-9a-f]{64}|"),"deepseekFingerprint" to Regex("[0-9a-f]{64}|")),
        )
        private val allFields = fields + profileFields

        fun validatedPreferences(raw: Map<*, *>): Map<String, Map<String, Any?>> {
            require(raw.keys == fields.keys || raw.keys == allFields.keys) { "存档缺少本机显示设置或模型配置版本不受支持" }
            return validateGroups(raw, allFields.filterKeys { it in raw })
        }

        private fun validateGroups(raw: Map<*, *>, schema: Map<String, Map<String, Any>>): Map<String, Map<String, Any?>> {
            return schema.mapValues { (group, keys) ->
                val values = raw[group] as? Map<*, *> ?: throw IOException("存档设置格式无效")
                require(values.keys.all { it in keys }) { "存档包含未知本机设置" }
                values.entries.associate { (name, value) ->
                    val key = name as String
                    val rule = keys.getValue(key)
                    val converted: Any = when (rule) {
                        is IntRange -> {
                            val n = value as? Number ?: throw IOException("设置必须为整数")
                            require(n.toDouble().isFinite() && n.toDouble() == n.toInt().toDouble() && n.toInt() in rule)
                            n.toInt()
                        }
                        is ClosedFloatingPointRange<*> -> {
                            val n = (value as? Number)?.toFloat() ?: throw IOException("设置必须为数值")
                            @Suppress("UNCHECKED_CAST") val range = rule as ClosedFloatingPointRange<Float>
                            require(n.isFinite() && n in range)
                            if(group=="deepseek_appearance" && key in setOf("key11","key12","Clothes4")) require(n==0f || n==1f)
                            if(group=="deepseek_appearance" && key=="Clothes1") require(n==.5f || n==1f)
                            n
                        }
                        is Regex -> { require(value is String && rule.matches(value)); value }
                        is Set<*> -> { require(value is String && value in rule); value }
                        else -> { require(value is Boolean); value }
                    }
                    key to converted
                }
            }
        }
    }
}
