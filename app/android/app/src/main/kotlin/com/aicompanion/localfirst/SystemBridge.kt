package com.aicompanion.localfirst

import android.Manifest
import android.app.ActivityManager
import android.app.AppOpsManager
import android.app.ApplicationExitInfo
import android.app.KeyguardManager
import android.app.usage.UsageEvents
import android.app.usage.UsageStatsManager
import android.content.ComponentName
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.app.Activity
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.os.Process
import android.os.Handler
import android.os.Looper
import android.os.Environment
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.Settings
import io.flutter.embedding.engine.FlutterEngine
import com.aicompanion.localfirst.pet.PetPreviewActivity
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.security.MessageDigest

class SystemBridge(
    private val activity: android.app.Activity,
    flutterEngine: FlutterEngine,
) {
    private val methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, METHOD_CHANNEL)
    private val commissionDocuments = CommissionDocuments(activity)
    private val workQuiz = WorkQuizBrowser(activity)
    private val attentionListener: () -> Unit = { methodChannel.invokeMethod("chatAttentionChanged", null) }
    private val replyListener: () -> Unit = { methodChannel.invokeMethod("notificationRepliesChanged", null) }
    private val reminderListener: () -> Unit = { methodChannel.invokeMethod("calendarReminderChanged", null) }
    private var permissionResult: MethodChannel.Result? = null
    private var permissionRequestCode: Int? = null
    private var manualDocumentResult: MethodChannel.Result? = null
    private var manualPassphrase: CharArray? = null
    private var manualSourcePath: String? = null
    private var manualOperation: String? = null
    private var manualSuggestedName: String? = null
    private var reportDocumentResult: MethodChannel.Result? = null
    private var reportSourcePath: String? = null
    private var promptDocumentResult: MethodChannel.Result? = null
    private var promptDocumentOperation: String? = null
    private var promptDocumentSaveLimit = MAX_PROMPT_PACK_BYTES
    private var promptDocumentContent: String? = null
    private var ttsModelDocumentResult: MethodChannel.Result? = null
    private var directPickerGuardDepth = 0

    init {
        CompanionNotification.attentionListeners.add(attentionListener)
        InlineReplyStore.listeners.add(replyListener)
        CalendarReminderAlarm.addListener(reminderListener)
        SnapshotCacheCleaner.clean(activity)
        methodChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "workPageOpen", "workPageRead", "workPageAct", "workPageFrame", "workPageResult",
                "workQuizOpen", "workQuizChoose", "workQuizCapture", "workQuizClose" -> workQuiz.handle(
                    call.method, call.arguments as? Map<*, *> ?: emptyMap<Any,Any>(), object : WorkQuizBrowser.Reply {
                        override fun success(value: String?) = result.success(value)
                        override fun error(code: String, message: String) = result.error(code,message,null)
                    })
                "workTreeCurrent", "workTreeDefault", "workTreeChoose", "workTreeList",
                "workReferenceChoose", "workReferenceRead", "workReferenceForget", "workReferenceApply",
                "workTreeOpen", "workTreeCreate", "workTreeRead", "workTreeWrite", "workTreeDelete" -> commissionDocuments.handle(call, result)
                "recoverPortablePreferences" -> {
                    try {
                        PortableCompanionState.recover(activity,
                            call.argument<Map<*, *>>("preferences") ?: emptyMap<Any, Any>(),
                            call.argument<Map<*, *>>("localState") ?: emptyMap<Any, Any>(),
                            call.argument<Boolean>("restoreModels") == true,
                            call.argument<Boolean>("committed") == true,
                            releaseModel = { com.catkiss.senlive2dcompanion.CaicaiRuntime.releaseModel() },
                            refreshPreferences = { com.catkiss.senlive2dcompanion.CaicaiRuntime.refreshPreferences() })
                        result.success(null)
                    } catch (error: Exception) {
                        result.error("snapshot_recovery_failed", "恢复本机设置未完成", null)
                    }
                }
                "noteLeaseRecovery" -> {
                    CompanionRuntimeState.noteLeaseRecovery(activity, call.arguments)
                    result.success(null)
                }
                "recordDartRuntimeError" -> {
                    RuntimeDiagnosticStore.recordDartError(activity,
                        call.argument<String>("runtime").orEmpty(),
                        call.argument<String>("source").orEmpty(),
                        call.argument<String>("errorType").orEmpty(),
                        call.argument<String>("stackFp").orEmpty(),
                        call.argument<String>("frame").orEmpty())
                    result.success(null)
                }
                "syncCalendarReminders" -> {
                    try {
                        val raw = call.argument<List<Map<String, Any?>>>("entries") ?: emptyList()
                        result.success(CalendarReminderAlarm.replaceAll(activity, raw,
                            call.argument<String>("revision").orEmpty()))
                    } catch (error: Exception) {
                        result.error("calendar_sync_failed", "本机提醒同步未完成", null)
                    }
                }
                "canScheduleExactReminders" ->
                    result.success(CalendarReminderAlarm.canScheduleExact(activity))
                "openExactReminderSettings" -> {
                    CalendarReminderAlarm.openExactSettings(activity)
                    result.success(null)
                }
                "openReminderSoundSettings" -> {
                    CalendarReminderAlarm.openSoundSettings(activity)
                    result.success(null)
                }
                "calendarReminderState" -> result.success(CalendarReminderAlarm.state(activity))
                "markCalendarReminderDelivery" -> {
                    CalendarReminderRuntime.markDelivery(activity, call.argument<String>("occurrence").orEmpty(),call.argument<String>("outcome").orEmpty(),call.argument<String>("revision").orEmpty())
                    result.success(null)
                }
                "confirmCalendarReminder" -> {
                    CalendarReminderAlarm.confirm(activity,call.argument<String>("occurrence").orEmpty());result.success(null)
                }
                "openCalendarReminderCard" -> {
                    CalendarReminderAlarm.openCard(activity,call.argument<String>("occurrence").orEmpty());result.success(null)
                }
                "calendarReminderPresentationStatus" -> result.success(CalendarReminderAlarm.presentationStatus(activity))
                "openCalendarReminderPresentationSettings" -> {
                    CalendarReminderAlarm.openPresentationSettings(activity,call.argument<String>("kind").orEmpty());result.success(null)
                }
                "pendingStoppedReminders" ->
                    result.success(CalendarReminderAlarm.pendingStops(activity))
                "acknowledgeStoppedReminder" -> {
                    CalendarReminderAlarm.acknowledgeStop(
                        activity,
                        call.argument<String>("occurrence").orEmpty(),
                    )
                    result.success(null)
                }
                "setImmersiveChatPageVisible" -> {
                    CompanionRuntimeState.setImmersiveChatPageVisible(
                        call.argument<Boolean>("visible") == true,
                    )
                    result.success(null)
                }
                "isImmersiveChatPageVisible" ->
                    result.success(CompanionRuntimeState.immersiveChatPageVisible)
                "pendingNotificationReplies" -> {
                    InlineReplyStore.run(activity, { forMain() }) { pending ->
                        if (pending.isSuccess) result.success(pending.getOrNull())
                        else result.error("reply_read_failed", "暂时无法读取待处理的通知回复。", null)
                    }
                }
                "finishNotificationReply" -> {
                    val id = call.argument<String>("replyId").orEmpty()
                    val scope = call.argument<String>("replyScope").orEmpty()
                    val status = call.argument<String>("status").orEmpty()
                    val text = call.argument<String>("text")
                    InlineReplyStore.run(activity, { finishMain(id, scope, status, text) }) { saved ->
                        result.success(saved.getOrDefault(false))
                    }
                }
                "consumeOpenChatLaunch" -> {
                    val requested = activity.intent?.getBooleanExtra(
                        MainActivity.EXTRA_OPEN_CHAT,
                        false,
                    ) == true
                    activity.intent?.removeExtra(MainActivity.EXTRA_OPEN_CHAT)
                    result.success(requested)
                }
                "capabilityStatus" -> result.success(capabilityStatus())
                "preflightStatus" -> preflightStatus(call.argument<Boolean>("quick") == true, result)
                "runtimeDiagnostics" -> result.success(
                    RuntimeDiagnosticStore.snapshot(activity, call.argument<Int>("limit") ?: 120),
                )
                "clearRuntimeDiagnostics" -> {
                    RuntimeDiagnosticStore.clear(activity)
                    CompanionRuntimeState.clearLeaseRecovery(activity)
                    result.success(null)
                }
                "recordTtsClientFailure" -> {
                    RuntimeDiagnosticStore.record(
                        activity,
                        category = "tts",
                        phase = call.argument<String>("phase").orEmpty().ifBlank { "client_failure" },
                        severity = "error",
                        code = call.argument<String>("code").orEmpty().ifBlank { "unknown" },
                        metadata = mapOf(
                            "language" to call.argument<String>("language").orEmpty(),
                        ),
                        durable = true,
                    )
                    result.success(null)
                }
                "openDesktopPetPreview" -> {
                    PetPreviewActivity.launch(activity)
                    result.success(null)
                }
                "openExternalHttpsUrl" -> {
                    val uri = Uri.parse(call.argument<String>("url") ?: "")
                    if (uri.scheme != "https" || uri.host.isNullOrBlank()) {
                        result.success(false)
                    } else {
                        val intent = Intent(Intent.ACTION_VIEW, uri).apply {
                            addCategory(Intent.CATEGORY_BROWSABLE)
                        }
                        if (intent.resolveActivity(activity.packageManager) == null) {
                            result.success(false)
                        } else {
                            activity.startActivity(intent)
                            result.success(true)
                        }
                    }
                }
                "saveImageToGallery" -> saveImageToGallery(
                    sourcePath = call.argument<String>("sourcePath") ?: "",
                    suggestedName = call.argument<String>("suggestedName") ?: "AI_Companion_Image",
                    mimeType = call.argument<String>("mimeType") ?: "image/jpeg",
                    requestAccess = call.argument<Boolean>("requestAccess") != false,
                    result = result,
                )
                "openOverlaySettings" -> {
                    activity.startActivity(
                        Intent(
                            Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                            Uri.parse("package:${activity.packageName}"),
                        ),
                    )
                    result.success(null)
                }
                "openUsageSettings" -> {
                    activity.startActivity(Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS))
                    result.success(null)
                }
                "openAccessibilitySettings" -> {
                    activity.startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
                    result.success(null)
                }
                "openNotificationListenerSettings" -> {
                    activity.startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))
                    result.success(null)
                }
                "openCompanionNotificationSettings" -> {
                    CompanionNotification.openMessageChannelSettings(
                        activity,
                        call.argument<String>("soundKey") ?: "chime",
                    )
                    result.success(null)
                }
                "requestNotificationPermission" -> requestNotifications(result)
                "startOverlay" -> {
                    OverlayBubbleService.startUserEnabled(activity)
                    result.success(null)
                }
                "stopOverlay" -> {
                    OverlayBubbleService.stopUserEnabled(activity)
                    result.success(null)
                }
                "setOverlayEntryMode" -> {
                    OverlayBubbleService.setEntryMode(
                        activity,
                        call.argument<String>("mode") ?: OverlayBubbleService.ENTRY_MODE_BUBBLE,
                    )
                    result.success(null)
                }
                "setPetOverlaySize" -> {
                    OverlayBubbleService.setPetSize(
                        activity,
                        call.argument<String>("size") ?: "medium",
                    )
                    result.success(null)
                }
                "setOverlayDialogueColor" -> {
                    OverlayBubbleService.setDialogueColor(
                        activity,
                        call.argument<String>("color") ?: "purple",
                    )
                    result.success(null)
                }
                "suspendOverlayForStandby" -> {
                    OverlayBubbleService.stopForStandby(activity)
                    result.success(null)
                }
                "reconcileOverlayAfterTakeover" -> {
                    OverlayBubbleService.reconcileFromVisibleActivity(activity)
                    result.success(null)
                }
                "beginSystemPickerOverlayGuard" -> {
                    result.success(
                        beginDirectPickerOverlayGuard(
                            call.argument<String>("reason") ?: "flutter_system_picker",
                        ),
                    )
                }
                "endSystemPickerOverlayGuard" -> {
                    result.success(
                        endDirectPickerOverlayGuard(
                            call.argument<String>("reason") ?: "flutter_system_picker_returned",
                        ),
                    )
                }
                "wakeBackgroundBrain" -> {
                    result.success(
                        OverlayBubbleService.requestBrainWake(
                            activity,
                            call.argument<String>("reason") ?: "full_app_wake",
                        ),
                    )
                }
                "setOverlayUnread" -> {
                    setOverlayUnread(call.argument<Int>("count") ?: 0)
                    result.success(null)
                }
                "incrementOverlayUnread" -> {
                    val prefs = activity.getSharedPreferences(OverlayBubbleService.PREFS, Context.MODE_PRIVATE)
                    setOverlayUnread(prefs.getInt(OverlayBubbleService.KEY_UNREAD, 0) + 1,
                        call.argument<String>("messageId"))
                    result.success(null)
                }
                "acknowledgePresentedChat" -> {
                    val ids = call.argument<List<String>>("messageIds").orEmpty().toSet()
                    if (CompanionNotification.acknowledgePresented(activity, ids,
                            call.argument<String>("replyScope"))) setOverlayUnread(0)
                    result.success(null)
                }
                "clearOverlayUnread" -> {
                    setOverlayUnread(0)
                    result.success(null)
                }
                "acknowledgeCompanionNotifications" -> {
                    CompanionNotification.acknowledgeMessages(
                        activity,
                        call.argument<String>("reason") ?: "full_chat_visible",
                    )
                    result.success(null)
                }
                "setPetConversationState" -> {
                    setPetConversationState(
                        generationActive = call.argument<Boolean>("generationActive") == true,
                        generationPhase = call.argument<String>("generationPhase") ?: "idle",
                        ttsPhase = call.argument<String>("ttsPhase") ?: "idle",
                    )
                    result.success(null)
                }
                "postCompanionNotification" -> {
                    CompanionNotification.postMessage(
                        activity,
                        call.argument<String>("title") ?: "AI Companion",
                        call.argument<String>("body") ?: "",
                        call.argument<String>("messageId") ?: System.currentTimeMillis().toString(),
                        call.argument<String>("intentKind") ?: "",
                        call.argument<String>("deliveryStyle") ?: "normal",
                        call.argument<String>("soundKey") ?: "chime",
                        replyScope = call.argument<String>("replyScope"),
                    )
                    result.success(null)
                }
                "testCompanionNotification" -> {
                    result.success(
                        CompanionNotification.postMessage(
                            activity,
                            "主动消息弹窗测试",
                            "如果你看到了这条横幅，跨 App 联系和当前提示音可以工作。（不写入聊天和记忆）",
                            "notification-test-${System.currentTimeMillis()}",
                            "diagnostic_test",
                            "normal",
                            call.argument<String>("soundKey") ?: "chime",
                        ),
                    )
                }
                "previewCompanionNotificationSound" -> {
                    result.success(
                        NotificationSoundPreview.play(
                            activity,
                            call.argument<String>("soundKey") ?: "chime",
                        ),
                    )
                }
                "scheduleDelayedProactiveTest" -> {
                    result.success(
                        DelayedProactiveTestReceiver.schedule(
                            activity,
                            (call.argument<Number>("delayMs")?.toLong()
                                ?: 5 * 60_000L),
                            call.argument<String>("soundKey") ?: "chime",
                        ),
                    )
                }
                "delayedProactiveTestStatus" ->
                    result.success(DelayedProactiveTestReceiver.status(activity))
                "cancelDelayedProactiveTest" ->
                    result.success(
                        DelayedProactiveTestReceiver.cancel(
                            activity,
                            call.argument<Number>("expectedDueAt")?.toLong() ?: 0L,
                            call.argument<String>("reason") ?: "unknown_ui",
                        ),
                    )
                "deviceLabel" -> result.success(deviceLabel())
                "runtimeProcessEpoch" -> result.success(CompanionRuntimeState.runtimeProcessEpoch)
                "getPerceptionState" -> result.success(perceptionState())
                "getRecentUsage" -> result.success(
                    CurrentAppResolver.recentUsage(
                        activity,
                        call.argument<Int>("minutes") ?: 60,
                    ),
                )
                "resolveCurrentAppWithRetries" -> Thread {
                    val resolved = CurrentAppResolver.resolveCurrentForProactiveWithRetries(activity)
                        ?.asUsageEvent()
                    Handler(Looper.getMainLooper()).post { result.success(resolved) }
                }.start()
                "saveManualSnapshot" -> startManualSave(
                    sourcePath = call.argument<String>("sourcePath") ?: "",
                    passphrase = call.argument<String>("passphrase") ?: "",
                    suggestedName = call.argument<String>("suggestedName") ?: "ai_companion_transfer.aicomp",
                    result = result,
                )
                "openManualSnapshot" -> startManualOpen(
                    passphrase = call.argument<String>("passphrase") ?: "",
                    result = result,
                )
                "savePlainBackup", "saveCollectedStickerZip" -> startPlainBackupSave(
                    stickerZip = call.method == "saveCollectedStickerZip",
                    sourcePath = call.argument<String>("sourcePath") ?: "",
                    suggestedName = call.argument<String>("suggestedName")
                        ?: "AI_Companion_Backup.aibackup",
                    result = result,
                )
                "backupRestoreStage" -> {
                    val attempt = call.argument<String>("attempt")
                    val stage = call.argument<String>("stage").orEmpty()
                    BackupRestoreTrace.mark(activity, attempt, stage, call.argument<String>("writer"))
                    // The Dart caller awaits freeze before replacing state. Invalidate
                    // pending old callbacks and let the in-flight write finish off UI.
                    if (!attempt.isNullOrBlank() && stage == "freeze") {
                        NotificationBridgeService.events.freeze(attempt) {
                            Handler(Looper.getMainLooper()).post { result.success(null) }
                        }
                    } else {
                        if (!attempt.isNullOrBlank() && stage in setOf("success", "failed", "canceled", "recovery_pending")) {
                            NotificationBridgeService.events.release(attempt)
                        }
                        result.success(null)
                    }
                }
                "snapshotAvailableBytes" -> result.success(snapshotFreeBytes(activity.filesDir))
                "backupRestoreRecent" -> result.success(BackupRestoreTrace.diagnostic(activity))
                "openPlainBackup" -> startPlainBackupOpen(call.argument<String>("attempt"), result)
                "saveMultipartBackup" -> startMultipartBackupSave(
                    sourcePath = call.argument<String>("sourcePath") ?: "",
                    suggestedStem = call.argument<String>("suggestedStem")
                        ?: "ai_companion_backup",
                    result = result,
                )
                "openMultipartBackup" -> startMultipartBackupOpen(call.argument<String>("attempt"), result)
                "saveDiagnosticReport" -> startDiagnosticReportSave(
                    sourcePath = call.argument<String>("sourcePath") ?: "",
                    suggestedName = call.argument<String>("suggestedName") ?: "ai_companion_diagnostics.txt",
                    result = result,
                )
                "savePromptPack" -> startPromptPackSave(
                    content = call.argument<String>("content") ?: "",
                    suggestedName = call.argument<String>("suggestedName")
                        ?: "ai_companion_six_rules.json",
                    result = result,
                )
                "openPromptPack" -> startPromptPackOpen(result)
                "openTtsRoberta" -> startTtsRobertaOpen(result)
                else -> result.notImplemented()
            }
        }
    }

    private fun saveImageToGallery(
        sourcePath: String,
        suggestedName: String,
        mimeType: String,
        requestAccess: Boolean,
        result: MethodChannel.Result,
    ) {
        val source = File(sourcePath)
        if (!source.exists() || !source.isFile || source.length() <= 0L) {
            result.error("image_source_missing", "Album original is missing", null)
            return
        }
        if (GalleryImageWriter.needsWritePermission(activity)) {
            if (requestAccess) {
                requestPermissions(
                    arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE), REQUEST_GALLERY_WRITE, result,
                )
            } else {
                result.success(mapOf("saved" to false))
            }
            return
        }
        val safeMime = if (mimeType.startsWith("image/")) mimeType else "image/jpeg"
        val extension = when (safeMime.lowercase()) {
            "image/png" -> ".png"
            "image/webp" -> ".webp"
            "image/gif" -> ".gif"
            "image/bmp" -> ".bmp"
            "image/heic", "image/heif" -> ".heic"
            else -> ".jpg"
        }
        val stem = suggestedName
            .replace(Regex("[\\\\/:*?\"<>|\\p{Cntrl}]"), "_")
            .removeSuffix(extension)
            .take(80)
            .ifBlank { "AI_Companion_Image" }
        val displayName = "${stem}_${System.currentTimeMillis()}$extension"
        Thread {
            var inserted: Uri? = null
            runCatching {
                val resolver = activity.contentResolver
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
                    @Suppress("DEPRECATION")
                    val pictures = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES)
                    val uri = GalleryImageWriter.saveLegacy(source, stem, extension, safeMime, pictures) {
                        resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, it)
                    }
                    return@runCatching mapOf("saved" to true, "uri" to uri.toString())
                }
                val collection = MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
                val values = ContentValues().apply {
                    put(MediaStore.Images.Media.DISPLAY_NAME, displayName)
                    put(MediaStore.Images.Media.MIME_TYPE, safeMime)
                    put(MediaStore.Images.Media.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/AI Companion")
                    put(MediaStore.Images.Media.IS_PENDING, 1)
                }
                inserted = requireNotNull(resolver.insert(collection, values)) {
                    "mediastore_insert_failed"
                }
                requireNotNull(resolver.openOutputStream(inserted!!, "w")).use { output ->
                    source.inputStream().use { input -> input.copyTo(output) }
                }
                val published = resolver.update(
                    inserted!!,
                    ContentValues().apply { put(MediaStore.Images.Media.IS_PENDING, 0) },
                    null,
                    null,
                )
                check(published == 1) { "mediastore_publish_failed" }
                mapOf("saved" to true, "uri" to inserted.toString())
            }.onSuccess { payload ->
                activity.runOnUiThread { result.success(payload) }
            }.onFailure { error ->
                inserted?.let { runCatching { activity.contentResolver.delete(it, null, null) } }
                activity.runOnUiThread {
                    result.error(
                        "image_gallery_save_failed",
                        error.message ?: error.javaClass.simpleName,
                        null,
                    )
                }
            }
        }.start()
    }

    fun notifyOpenChatLaunch(intent: Intent?) {
        if (intent?.getBooleanExtra(MainActivity.EXTRA_OPEN_CHAT, false) == true) {
            methodChannel.invokeMethod("openChatLaunch", null)
        }
    }

    fun dispose() {
        workQuiz.close()
        CompanionNotification.attentionListeners.remove(attentionListener)
        InlineReplyStore.listeners.remove(replyListener)
        CalendarReminderAlarm.removeListener(reminderListener)
        methodChannel.setMethodCallHandler(null)
        permissionResult?.error("activity_disposed", "Activity was destroyed during permission request", null)
        permissionResult = null
        permissionRequestCode = null
        manualDocumentResult?.error("activity_disposed", "Activity was destroyed during manual transfer", null)
        clearManualDocumentState()
        reportDocumentResult?.error("activity_disposed", "Activity was destroyed during diagnostic export", null)
        reportDocumentResult = null
        reportSourcePath = null
        promptDocumentResult?.error("activity_disposed", "Activity was destroyed during prompt import/export", null)
        clearPromptDocumentState()
        ttsModelDocumentResult?.error("activity_disposed", "Activity was destroyed during TTS model import", null)
        ttsModelDocumentResult = null
        if (directPickerGuardDepth > 0) {
            directPickerGuardDepth = 1
            endDirectPickerOverlayGuard("system_bridge_disposed")
        }
    }

    fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (permissionRequestCode != requestCode) return
        val ok = grantResults.isNotEmpty() && grantResults.all { it == PackageManager.PERMISSION_GRANTED }
        val pending = permissionResult
        permissionResult = null
        permissionRequestCode = null
        if (requestCode == REQUEST_GALLERY_WRITE) {
            // Dart must recheck the selected archive after the system dialog.
            val granted = ok && !activity.isFinishing && !activity.isDestroyed &&
                !GalleryImageWriter.needsWritePermission(activity)
            pending?.success(mapOf("saved" to false, "galleryPermissionGranted" to granted))
        } else {
            pending?.success(ok)
        }
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (commissionDocuments.result(requestCode, resultCode, data)) return
        if (requestCode == REQUEST_TTS_ROBERTA_OPEN) {
            endDirectPickerOverlayGuard("tts_roberta_picker_returned")
            val result = ttsModelDocumentResult ?: return
            ttsModelDocumentResult = null
            val uri = data?.data
            if (resultCode != Activity.RESULT_OK || uri == null) {
                result.success(null)
                return
            }
            Thread {
                val cached = File(
                    activity.cacheDir,
                    "genie_chinese_roberta_${System.currentTimeMillis()}.onnx",
                )
                runCatching {
                    val input = requireNotNull(activity.contentResolver.openInputStream(uri))
                    input.use { source ->
                        FileOutputStream(cached).use { output ->
                            val buffer = ByteArray(1024 * 1024)
                            var copied = 0L
                            while (true) {
                                val count = source.read(buffer)
                                if (count < 0) break
                                copied += count
                                require(copied <= MAX_TTS_MODEL_BYTES) {
                                    "tts_roberta_size_invalid"
                                }
                                output.write(buffer, 0, count)
                            }
                            require(copied > 0L) { "tts_roberta_size_invalid" }
                        }
                    }
                    cached.absolutePath
                }.onSuccess { path ->
                    activity.runOnUiThread { result.success(path) }
                }.onFailure { error ->
                    runCatching { cached.delete() }
                    activity.runOnUiThread {
                        result.error(
                            "tts_roberta_open_failed",
                            error.message ?: error.javaClass.simpleName,
                            null,
                        )
                    }
                }
            }.start()
            return
        }
        if (requestCode == REQUEST_PROMPT_SAVE || requestCode == REQUEST_PROMPT_OPEN) {
            endDirectPickerOverlayGuard(
                if (requestCode == REQUEST_PROMPT_SAVE) {
                    "prompt_pack_save_picker_returned"
                } else {
                    "prompt_pack_open_picker_returned"
                },
            )
            val result = promptDocumentResult ?: return
            val operation = promptDocumentOperation
            val content = promptDocumentContent
            val saveLimit = promptDocumentSaveLimit
            val uri = data?.data
            clearPromptDocumentState()
            if (resultCode != Activity.RESULT_OK || uri == null) {
                result.success(null)
                return
            }
            Thread {
                runCatching {
                    when (operation) {
                        "save" -> {
                            val bytes = requireNotNull(content).toByteArray(Charsets.UTF_8)
                            require(bytes.size <= saveLimit) { "prompt_pack_too_large" }
                            activity.contentResolver.openOutputStream(uri, "w").use { output ->
                                requireNotNull(output).write(bytes)
                            }
                            true
                        }
                        "open" -> activity.contentResolver.openInputStream(uri).use { input ->
                            requireNotNull(input)
                            val output = ByteArrayOutputStream()
                            val buffer = ByteArray(16 * 1024)
                            while (true) {
                                val count = input.read(buffer)
                                if (count < 0) break
                                output.write(buffer, 0, count)
                                require(output.size() <= MAX_PROMPT_PACK_BYTES) {
                                    "prompt_pack_too_large"
                                }
                            }
                            output.toString(Charsets.UTF_8.name())
                        }
                        else -> error("prompt_pack_unknown_operation")
                    }
                }.onSuccess { value ->
                    activity.runOnUiThread { result.success(value) }
                }.onFailure { error ->
                    activity.runOnUiThread {
                        result.error(
                            "prompt_pack_failed",
                            error.message ?: error.javaClass.simpleName,
                            null,
                        )
                    }
                }
            }.start()
            return
        }
        if (requestCode == REQUEST_DIAGNOSTIC_SAVE) {
            endDirectPickerOverlayGuard("diagnostic_export_picker_returned")
            val result = reportDocumentResult ?: return
            val sourcePath = reportSourcePath
            reportDocumentResult = null
            reportSourcePath = null
            val uri = data?.data
            if (resultCode != Activity.RESULT_OK || uri == null || sourcePath.isNullOrBlank()) {
                result.success(false)
                return
            }
            Thread {
                runCatching {
                    val source = File(sourcePath)
                    require(source.exists() && source.isFile) { "diagnostic_source_missing" }
                    activity.contentResolver.openOutputStream(uri, "w").use { output ->
                        requireNotNull(output)
                        FileInputStream(source).use { input -> input.copyTo(output) }
                    }
                    true
                }.onSuccess { saved -> activity.runOnUiThread { result.success(saved) } }
                    .onFailure { error ->
                        activity.runOnUiThread {
                            result.error("diagnostic_export_failed", error.javaClass.simpleName, null)
                        }
                    }
            }.start()
            return
        }
        if (requestCode == REQUEST_PLAIN_BACKUP_SAVE ||
            requestCode == REQUEST_PLAIN_BACKUP_OPEN) {
            endDirectPickerOverlayGuard(
                if (requestCode == REQUEST_PLAIN_BACKUP_SAVE) {
                    "plain_backup_save_picker_returned"
                } else {
                    "plain_backup_open_picker_returned"
                },
            )
            val result = manualDocumentResult ?: return
            val operation = manualOperation
            val sourcePath = manualSourcePath
            val uri = data?.data
            if (resultCode != Activity.RESULT_OK || uri == null) {
                result.success(null)
                clearManualDocumentState()
                return
            }
            if (operation == "plain_backup_open") reportBackupCopy()
            manualDocumentResult = null
            manualPassphrase = null
            manualSourcePath = null
            manualOperation = null
            manualSuggestedName = null
            Thread {
                runCatching {
                    when (operation) {
                        "plain_backup_save", "sticker_zip_save" -> {
                            if (operation == "plain_backup_save") {
                                checkSnapshotCopySpace(uri, File(requireNotNull(sourcePath)).length())
                            }
                            try {
                                val source = File(requireNotNull(sourcePath))
                                require(source.isFile) { "plain_backup_source_missing" }
                                require(source.length() in 1..MAX_PLAIN_BACKUP_BYTES) {
                                    "plain_backup_source_size_invalid"
                                }
                                val portable = if (operation == "plain_backup_save") PortableBackupZipVerifier.verify(source) else null
                                val output = requireNotNull(
                                    activity.contentResolver.openOutputStream(uri, "w"),
                                ) { "plain_backup_output_open_failed" }
                                val sourceDigest = try {
                                    copyWithDigest(
                                        input = source.inputStream(),
                                        output = output,
                                        maxBytes = MAX_PLAIN_BACKUP_BYTES,
                                    )
                                } catch (error: Throwable) {
                                    runCatching { output.close() }
                                    throw error
                                }
                                val savedDigest = activity.contentResolver.openInputStream(uri).use { input ->
                                    digestStream(
                                        requireNotNull(input) { "plain_backup_verify_open_failed" },
                                        MAX_PLAIN_BACKUP_BYTES,
                                    )
                                }
                                require(savedDigest == sourceDigest) {
                                    "plain_backup_saved_hash_mismatch"
                                }
                                mapOf(
                                    "saved" to true,
                                    "bytes" to sourceDigest.first,
                                    "sha256" to sourceDigest.second,
                                    "uri" to uri.toString(),
                                    "verified" to true,
                                    "zipVerified" to (portable != null),
                                    "zipEntryCount" to portable?.entryCount,
                                    "zipExpandedBytes" to portable?.expandedBytes,
                                )
                            } catch (error: Throwable) {
                                runCatching {
                                    DocumentsContract.deleteDocument(activity.contentResolver, uri)
                                }
                                throw error
                            }
                        }
                        "plain_backup_open" -> {
                            checkSnapshotCopySpace(uri)
                            val destination = File(
                                activity.cacheDir,
                                "ai_companion_backup_file_${System.currentTimeMillis()}.aibackup",
                            )
                            try {
                                val copied = activity.contentResolver.openInputStream(uri).use { input ->
                                    requireNotNull(input) { "plain_backup_input_open_failed" }
                                    copyWithDigest(
                                        input = input,
                                        output = FileOutputStream(destination),
                                        maxBytes = MAX_PLAIN_BACKUP_BYTES,
                                    )
                                }
                                require(destination.length() == copied.first) {
                                    "plain_backup_copy_size_mismatch"
                                }
                                mapOf(
                                    "filePath" to destination.absolutePath,
                                    "bytes" to copied.first,
                                    "sha256" to copied.second,
                                )
                            } catch (error: Throwable) {
                                runCatching { destination.delete() }
                                throw error
                            }
                        }
                        else -> error("plain_backup_unknown_operation")
                    }
                }.onSuccess { value ->
                    activity.runOnUiThread { result.success(value) }
                }.onFailure { error ->
                    activity.runOnUiThread {
                        result.error(
                            "plain_backup_failed",
                            error.message ?: error.javaClass.simpleName,
                            null,
                        )
                    }
                }
            }.start()
            return
        }
        if (requestCode == REQUEST_BACKUP_SAVE || requestCode == REQUEST_BACKUP_OPEN) {
            endDirectPickerOverlayGuard(
                if (requestCode == REQUEST_BACKUP_SAVE) {
                    "multipart_backup_save_picker_returned"
                } else {
                    "multipart_backup_open_picker_returned"
                },
            )
            val result = manualDocumentResult ?: return
            val operation = manualOperation
            val sourcePath = manualSourcePath
            val suggestedName = manualSuggestedName
            val treeUri = data?.data
            if (resultCode != Activity.RESULT_OK || treeUri == null) {
                result.success(null)
                clearManualDocumentState()
                return
            }
            if (operation == "backup_open") reportBackupCopy()
            manualDocumentResult = null
            manualPassphrase = null
            manualSourcePath = null
            manualOperation = null
            manualSuggestedName = null
            Thread {
                runCatching {
                    SnapshotCacheCleaner.clean(
                        activity,
                        activePaths = sourcePath?.let { setOf(it) } ?: emptySet(),
                    )
                    when (operation) {
                        "backup_save" -> MultipartBackupArchive.export(
                            resolver = activity.contentResolver,
                            parentTreeUri = treeUri,
                            sourceZip = File(requireNotNull(sourcePath)),
                            suggestedStem = suggestedName
                                ?: File(sourcePath).nameWithoutExtension,
                        )
                        "backup_open" -> MultipartBackupArchive.restore(
                            resolver = activity.contentResolver,
                            backupTreeUri = treeUri,
                            destinationZip = File(
                                activity.cacheDir,
                                "ai_companion_backup_${System.currentTimeMillis()}.zip",
                            ),
                        )
                        else -> error("multipart_backup_unknown_operation")
                    }
                }.onSuccess { value ->
                    activity.runOnUiThread { result.success(value) }
                }.onFailure { error ->
                    activity.runOnUiThread {
                        result.error(
                            "multipart_backup_failed",
                            error.message ?: error.javaClass.simpleName,
                            null,
                        )
                    }
                }
            }.start()
            return
        }
        if (requestCode != REQUEST_MANUAL_SAVE && requestCode != REQUEST_MANUAL_OPEN) return
        endDirectPickerOverlayGuard(
            if (requestCode == REQUEST_MANUAL_SAVE) {
                "manual_snapshot_save_picker_returned"
            } else {
                "manual_snapshot_open_picker_returned"
            },
        )
        val result = manualDocumentResult ?: return
        val operation = manualOperation
        val passphrase = manualPassphrase
        val sourcePath = manualSourcePath
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null || passphrase == null) {
            result.success(null)
            clearManualDocumentState()
            return
        }

        // Detach the one-shot state before background crypto so an Activity
        // callback cannot accidentally reuse the password/result a second time.
        manualDocumentResult = null
        manualPassphrase = null
        manualSourcePath = null
        manualOperation = null
        manualSuggestedName = null
        Thread {
            runCatching {
                when (operation) {
                    "save" -> {
                        val source = File(requireNotNull(sourcePath))
                        require(source.exists() && source.isFile) { "manual_snapshot_source_missing" }
                        checkSnapshotCopySpace(uri, source.length())
                        val output = requireNotNull(activity.contentResolver.openOutputStream(uri, "w"))
                        ManualSnapshotCrypto.encrypt(source.inputStream(), output, passphrase)
                        mapOf("saved" to true, "uri" to uri.toString())
                    }
                    "open" -> {
                        checkSnapshotCopySpace(uri)
                        val input = requireNotNull(activity.contentResolver.openInputStream(uri))
                        val destination = File(
                            activity.cacheDir,
                            "ai_companion_manual_${System.currentTimeMillis()}.zip",
                        )
                        try {
                            ManualSnapshotCrypto.decrypt(input, FileOutputStream(destination), passphrase)
                        } catch (e: Throwable) {
                            runCatching { destination.delete() }
                            throw e
                        }
                        mapOf("filePath" to destination.absolutePath)
                    }
                    else -> error("manual_snapshot_unknown_operation")
                }
            }.onSuccess { value ->
                activity.runOnUiThread { result.success(value) }
            }.onFailure { error ->
                activity.runOnUiThread {
                    result.error(
                        if (operation == "save" && error is SnapshotSpaceUnavailable)
                            "manual_snapshot_no_space_before_write"
                        else "manual_snapshot_failed",
                        error.message ?: error.javaClass.simpleName,
                        null,
                    )
                }
            }
        }.start()
    }

    private fun startManualSave(
        sourcePath: String,
        passphrase: String,
        suggestedName: String,
        result: MethodChannel.Result,
    ) {
        if (!beginManualOperation("save", sourcePath, passphrase, result)) return
        val safeName = suggestedName
            .replace(Regex("[^A-Za-z0-9._-]"), "_")
            .take(96)
            .ifBlank { "ai_companion_transfer.aicomp" }
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "application/octet-stream"
            putExtra(Intent.EXTRA_TITLE, if (safeName.endsWith(".aicomp")) safeName else "$safeName.aicomp")
        }
        beginDirectPickerOverlayGuard("manual_snapshot_save_picker")
        runCatching { activity.startActivityForResult(intent, REQUEST_MANUAL_SAVE) }
            .onFailure { error ->
                endDirectPickerOverlayGuard("manual_snapshot_save_picker_launch_failed")
                clearManualDocumentState()
                result.error("manual_snapshot_picker", error.message ?: error.javaClass.simpleName, null)
            }
    }

    private fun startManualOpen(
        passphrase: String,
        result: MethodChannel.Result,
    ) {
        if (!beginManualOperation("open", null, passphrase, result)) return
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "application/octet-stream"
        }
        beginDirectPickerOverlayGuard("manual_snapshot_open_picker")
        runCatching { activity.startActivityForResult(intent, REQUEST_MANUAL_OPEN) }
            .onFailure { error ->
                endDirectPickerOverlayGuard("manual_snapshot_open_picker_launch_failed")
                clearManualDocumentState()
                result.error("manual_snapshot_picker", error.message ?: error.javaClass.simpleName, null)
            }
    }

    private fun startPlainBackupSave(
        stickerZip: Boolean,
        sourcePath: String,
        suggestedName: String,
        result: MethodChannel.Result,
    ) {
        if (!beginPlainBackupOperation(if (stickerZip) "sticker_zip_save" else "plain_backup_save", sourcePath, result)) return
        val safeName = suggestedName
            .replace(Regex("[\\\\/:*?\"<>|\\p{Cntrl}]"), "_")
            .take(120)
            .ifBlank { "AI_Companion_Backup.aibackup" }
        val fileName = if (stickerZip) safeName.removeSuffix(".zip") + ".zip" else if (safeName.endsWith(".aibackup", ignoreCase = true)) {
            safeName
        } else {
            "$safeName.aibackup"
        }
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
            type = if (stickerZip) "application/zip" else "application/octet-stream"
            putExtra(Intent.EXTRA_TITLE, fileName)
        }
        beginDirectPickerOverlayGuard("plain_backup_save_picker")
        runCatching { activity.startActivityForResult(intent, REQUEST_PLAIN_BACKUP_SAVE) }
            .onFailure { error ->
                endDirectPickerOverlayGuard("plain_backup_save_picker_launch_failed")
                clearManualDocumentState()
                result.error("plain_backup_picker", error.message ?: error.javaClass.simpleName, null)
            }
    }

    private fun startPlainBackupOpen(attempt: String?, result: MethodChannel.Result) {
        if (!beginPlainBackupOperation("plain_backup_open", null, result)) return
        backupTraceId = attempt
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            type = "*/*"
        }
        beginDirectPickerOverlayGuard("plain_backup_open_picker")
        runCatching { activity.startActivityForResult(intent, REQUEST_PLAIN_BACKUP_OPEN) }
            .onFailure { error ->
                endDirectPickerOverlayGuard("plain_backup_open_picker_launch_failed")
                clearManualDocumentState()
                result.error("plain_backup_picker", error.message ?: error.javaClass.simpleName, null)
            }
    }

    private fun startMultipartBackupSave(
        sourcePath: String,
        suggestedStem: String,
        result: MethodChannel.Result,
    ) {
        if (!beginMultipartBackupOperation("backup_save", sourcePath, result)) return
        val safeStem = suggestedStem
            .replace(Regex("[^A-Za-z0-9._-]"), "_")
            .take(80)
            .ifBlank { "ai_companion_backup" }
        manualSuggestedName = safeStem
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
        }
        beginDirectPickerOverlayGuard("multipart_backup_save_picker")
        runCatching { activity.startActivityForResult(intent, REQUEST_BACKUP_SAVE) }
            .onFailure { error ->
                endDirectPickerOverlayGuard("multipart_backup_save_picker_launch_failed")
                clearManualDocumentState()
                result.error("multipart_backup_picker", error.message ?: error.javaClass.simpleName, null)
            }
    }

    private fun startMultipartBackupOpen(
        attempt: String?,
        result: MethodChannel.Result,
    ) {
        if (!beginMultipartBackupOperation("backup_open", null, result)) return
        backupTraceId = attempt
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        beginDirectPickerOverlayGuard("multipart_backup_open_picker")
        runCatching { activity.startActivityForResult(intent, REQUEST_BACKUP_OPEN) }
            .onFailure { error ->
                endDirectPickerOverlayGuard("multipart_backup_open_picker_launch_failed")
                clearManualDocumentState()
                result.error("multipart_backup_picker", error.message ?: error.javaClass.simpleName, null)
            }
    }

    private fun startDiagnosticReportSave(
        sourcePath: String,
        suggestedName: String,
        result: MethodChannel.Result,
    ) {
        if (reportDocumentResult != null) {
            result.error("diagnostic_export_busy", "A diagnostic export picker is already open", null)
            return
        }
        val source = File(sourcePath)
        if (!source.exists() || !source.isFile) {
            result.error("diagnostic_source_missing", "Diagnostic report file is missing", null)
            return
        }
        val maxDiagnosticBytes = 16L * 1024L * 1024L
        if (source.length() > maxDiagnosticBytes) {
            result.error("diagnostic_source_too_large", "Diagnostic report is ${source.length()} bytes; limit is $maxDiagnosticBytes bytes", null)
            return
        }
        val safeName = suggestedName
            .replace(Regex("[^A-Za-z0-9._-]"), "_")
            .take(96)
            .ifBlank { "ai_companion_diagnostics.txt" }
        reportDocumentResult = result
        reportSourcePath = source.absolutePath
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            val json = safeName.endsWith(".json")
            val compressed = safeName.endsWith(".json.gz")
            type = if (compressed) "application/gzip" else if (json) "application/json" else "text/plain"
            putExtra(Intent.EXTRA_TITLE, if (json || compressed || safeName.endsWith(".txt")) safeName else "$safeName.txt")
        }
        beginDirectPickerOverlayGuard("diagnostic_export_picker")
        runCatching { activity.startActivityForResult(intent, REQUEST_DIAGNOSTIC_SAVE) }
            .onFailure { error ->
                endDirectPickerOverlayGuard("diagnostic_export_picker_launch_failed")
                reportDocumentResult = null
                reportSourcePath = null
                result.error("diagnostic_export_picker", error.javaClass.simpleName, null)
            }
    }

    private fun startPromptPackSave(
        content: String,
        suggestedName: String,
        result: MethodChannel.Result,
    ) {
        val htmlSource = suggestedName.endsWith(".html")
        val limit = if (htmlSource) MAX_WORK_EXPORT_BYTES else MAX_PROMPT_PACK_BYTES
        if (!beginPromptDocumentOperation("save", content, result, limit)) return
        val safeStem = suggestedName
            .removeSuffix(".json").removeSuffix(".html")
            .replace(Regex("[^A-Za-z0-9._-]"), "_")
            .take(88)
            .ifBlank { "ai_companion_six_rules" }
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = if (htmlSource) "text/html" else "application/json"
            putExtra(Intent.EXTRA_TITLE, safeStem + if (htmlSource) ".html" else ".json")
        }
        beginDirectPickerOverlayGuard("prompt_pack_save_picker")
        runCatching { activity.startActivityForResult(intent, REQUEST_PROMPT_SAVE) }
            .onFailure { error ->
                endDirectPickerOverlayGuard("prompt_pack_save_picker_launch_failed")
                clearPromptDocumentState()
                result.error("prompt_pack_picker", error.javaClass.simpleName, null)
            }
    }

    private fun startPromptPackOpen(result: MethodChannel.Result) {
        if (!beginPromptDocumentOperation("open", null, result)) return
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            putExtra(
                Intent.EXTRA_MIME_TYPES,
                arrayOf("application/json", "text/json", "text/plain", "application/octet-stream"),
            )
        }
        beginDirectPickerOverlayGuard("prompt_pack_open_picker")
        runCatching { activity.startActivityForResult(intent, REQUEST_PROMPT_OPEN) }
            .onFailure { error ->
                endDirectPickerOverlayGuard("prompt_pack_open_picker_launch_failed")
                clearPromptDocumentState()
                result.error("prompt_pack_picker", error.javaClass.simpleName, null)
            }
    }

    private fun startTtsRobertaOpen(result: MethodChannel.Result) {
        if (ttsModelDocumentResult != null) {
            result.error("tts_roberta_picker_busy", "TTS model picker is already open", null)
            return
        }
        ttsModelDocumentResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "application/octet-stream"
            putExtra(
                Intent.EXTRA_MIME_TYPES,
                arrayOf("application/octet-stream", "application/x-onnx", "*/*"),
            )
        }
        beginDirectPickerOverlayGuard("tts_roberta_picker")
        runCatching { activity.startActivityForResult(intent, REQUEST_TTS_ROBERTA_OPEN) }
            .onFailure { error ->
                endDirectPickerOverlayGuard("tts_roberta_picker_launch_failed")
                ttsModelDocumentResult = null
                result.error("tts_roberta_picker", error.javaClass.simpleName, null)
            }
    }

    private fun beginPromptDocumentOperation(
        operation: String,
        content: String?,
        result: MethodChannel.Result,
        saveLimit: Int = MAX_PROMPT_PACK_BYTES,
    ): Boolean {
        if (promptDocumentResult != null) {
            result.error("prompt_pack_busy", "Another prompt import/export picker is already open", null)
            return false
        }
        if (operation == "save" && (content.isNullOrBlank() ||
                    content.toByteArray(Charsets.UTF_8).size > saveLimit)) {
            result.error("prompt_pack_invalid", "Prompt pack is empty or too large", null)
            return false
        }
        promptDocumentResult = result
        promptDocumentOperation = operation
        promptDocumentSaveLimit = saveLimit
        promptDocumentContent = content
        return true
    }

    private fun clearPromptDocumentState() {
        promptDocumentResult = null
        promptDocumentOperation = null
        promptDocumentContent = null
    }

    private fun beginManualOperation(
        operation: String,
        sourcePath: String?,
        passphrase: String,
        result: MethodChannel.Result,
    ): Boolean {
        if (manualDocumentResult != null) {
            result.error("manual_snapshot_busy", "Another manual transfer picker is already open", null)
            return false
        }
        if (passphrase.length !in 8..128) {
            result.error("manual_snapshot_passphrase", "Passphrase must be 8..128 characters", null)
            return false
        }
        if (operation == "save") {
            val file = File(sourcePath.orEmpty())
            if (!file.exists() || !file.isFile) {
                result.error("manual_snapshot_source_missing", "Snapshot ZIP does not exist", null)
                return false
            }
        }
        manualDocumentResult = result
        manualPassphrase = passphrase.toCharArray()
        manualSourcePath = sourcePath
        manualOperation = operation
        return true
    }

    private fun beginMultipartBackupOperation(
        operation: String,
        sourcePath: String?,
        result: MethodChannel.Result,
    ): Boolean {
        if (manualDocumentResult != null) {
            result.error("multipart_backup_busy", "Another backup picker is already open", null)
            return false
        }
        if (operation == "backup_save") {
            val file = File(sourcePath.orEmpty())
            if (!file.exists() || !file.isFile) {
                result.error("multipart_backup_source_missing", "Snapshot ZIP does not exist", null)
                return false
            }
        }
        manualDocumentResult = result
        manualPassphrase = null
        manualSourcePath = sourcePath
        manualOperation = operation
        return true
    }

    private fun beginPlainBackupOperation(
        operation: String,
        sourcePath: String?,
        result: MethodChannel.Result,
    ): Boolean {
        if (manualDocumentResult != null) {
            result.error("plain_backup_busy", "Another backup picker is already open", null)
            return false
        }
        if (operation == "plain_backup_save") {
            val file = File(sourcePath.orEmpty())
            if (!file.isFile || file.length() !in 1..MAX_PLAIN_BACKUP_BYTES) {
                result.error(
                    "plain_backup_source_missing",
                    "Snapshot backup file does not exist or is too large",
                    null,
                )
                return false
            }
        }
        manualDocumentResult = result
        manualPassphrase = null
        manualSourcePath = sourcePath
        manualOperation = operation
        return true
    }

    private fun snapshotFreeBytes(directory: File): Long? = runCatching {
        android.os.StatFs(directory.absolutePath).availableBytes
    }.getOrNull()

    // Only thrown by preflight, before opening any output. An I/O exception
    // after the provider has opened the destination cannot make this claim.
    private class SnapshotSpaceUnavailable(message: String) : java.io.IOException(message)

    // The cache ZIP still exists while saving. Query the selected volume only
    // when the provider identifies local primary storage. Never block a remote
    // or removable destination just because internal storage is low.
    private fun checkSnapshotCopySpace(uri: Uri, outputBytes: Long? = null) {
        val destination: File
        val bytes: Long
        if (outputBytes == null) {
            destination = activity.cacheDir
            val size = android.provider.OpenableColumns.SIZE
            bytes = runCatching {
                activity.contentResolver.query(uri, arrayOf(size), null, null, null)?.use { cursor ->
                    val index = cursor.getColumnIndex(size)
                    if (index >= 0 && cursor.moveToFirst() && !cursor.isNull(index)) {
                        cursor.getLong(index)
                    } else null
                }
            }.getOrNull() ?: return
        } else {
            val primary = when (uri.authority) {
                "com.android.externalstorage.documents" -> runCatching {
                    DocumentsContract.getDocumentId(uri).startsWith("primary:", ignoreCase = true)
                }.getOrDefault(false)
                "com.android.providers.downloads.documents" -> true
                else -> false
            }
            if (!primary) return
            destination = runCatching { activity.getExternalFilesDir(null) }.getOrNull() ?: return
            bytes = outputBytes
        }
        if (bytes <= 0L) return
        val free = snapshotFreeBytes(destination) ?: return
        val mib = 1024L * 1024L
        if (bytes > free - 64L * mib) {
            throw SnapshotSpaceUnavailable("可用空间不足，备份文件约 ${bytes / mib} MiB，剩余 ${free / mib} MiB，请预留 64 MiB 后重试。")
        }
    }

    private fun digestStream(input: InputStream, maxBytes: Long): Pair<Long, String> {
        val digest = MessageDigest.getInstance("SHA-256")
        var total = 0L
        input.use { source ->
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val count = source.read(buffer)
                if (count < 0) break
                total += count
                require(total <= maxBytes) { "plain_backup_file_too_large" }
                digest.update(buffer, 0, count)
            }
        }
        require(total > 0L) { "plain_backup_file_empty" }
        return total to digest.digest().joinToString("") { "%02x".format(it) }
    }

    private fun copyWithDigest(
        input: InputStream,
        output: OutputStream,
        maxBytes: Long,
    ): Pair<Long, String> {
        val digest = MessageDigest.getInstance("SHA-256")
        var total = 0L
        input.use { source ->
            output.use { target ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    val count = source.read(buffer)
                    if (count < 0) break
                    total += count
                    require(total <= maxBytes) { "plain_backup_file_too_large" }
                    target.write(buffer, 0, count)
                    digest.update(buffer, 0, count)
                }
                target.flush()
            }
        }
        require(total > 0L) { "plain_backup_file_empty" }
        return total to digest.digest().joinToString("") { "%02x".format(it) }
    }

    private var backupTraceId: String? = null
    private fun reportBackupCopy() {
        val id = backupTraceId ?: return
        backupTraceId = null
        BackupRestoreTrace.mark(activity, id, "copy")
        methodChannel.invokeMethod("backupRestoreCopying", id)
    }

    private fun clearManualDocumentState() {
        backupTraceId = null
        manualPassphrase?.fill('\u0000')
        manualPassphrase = null
        manualSourcePath = null
        manualOperation = null
        manualSuggestedName = null
        manualDocumentResult = null
    }

    private fun beginDirectPickerOverlayGuard(reason: String): Boolean {
        directPickerGuardDepth += 1
        if (directPickerGuardDepth > 1) return true
        val entered = OverlayBubbleService.notifySystemCoverEntered(
            activity,
            "direct_picker:${reason.take(80)}",
        )
        if (!entered) directPickerGuardDepth = 0
        return entered
    }

    private fun endDirectPickerOverlayGuard(reason: String): Boolean {
        if (directPickerGuardDepth <= 0) return false
        directPickerGuardDepth -= 1
        if (directPickerGuardDepth > 0) return true
        return OverlayBubbleService.notifySystemCoverExited(
            activity,
            "direct_picker:${reason.take(80)}",
        )
    }

    private fun preflightStatus(quick: Boolean, result: MethodChannel.Result) {
        val context = activity.applicationContext
        val capabilities = if (quick) emptyMap() else capabilityStatus()
        // The quick result only needs the app version. Binder history and
        // bounded ANR/tombstone reads belong exclusively to a full report.
        Thread({
            val snapshot = runCatching {
                if (quick) {
                    mapOf("app" to NativePreflightProbe.appInfo(context))
                } else {
                    val exits = runCatching { historicalExitReason(context) }
                        .getOrDefault(emptyMap())
                    NativePreflightProbe.collect(context, capabilities + exits)
                }
            }
            Handler(Looper.getMainLooper()).post {
                snapshot.fold(
                    onSuccess = { result.success(it) },
                    onFailure = { result.error("preflight_status", it.javaClass.simpleName, null) },
                )
            }
        }, "companion-preflight").start()
    }

    private fun capabilityStatus(): Map<String, Any> {
        val accessibilityStatus = accessibilityServiceStatus()
        val runtime = CompanionRuntimeState.runtimeInfo(activity)
        val power = activity.getSystemService(PowerManager::class.java)
        val keyguard = activity.getSystemService(KeyguardManager::class.java)
        return HashMap<String, Any>().apply {
            put("overlay", Settings.canDrawOverlays(activity))
            put("usage", hasUsageAccess())
            val accessibilityAuthorized =
                accessibilityStatus["accessibilityComponentMatch"] == true
            put("accessibility", accessibilityAuthorized)
            put("accessibilityAuthorized", accessibilityAuthorized)
            putAll(accessibilityStatus)
            put("notificationListener", isNotificationListenerEnabled())
            put("postNotifications", hasNotificationPermission())
            put("overlayRunning", OverlayBubbleService.running)
            put("overlayEntryMode", OverlayBubbleService.entryMode(activity))
            put("overlayPetSize", OverlayBubbleService.petSize(activity))
            put("overlayPetTouchSupported", Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU)
            put("backgroundBrainReady", OverlayBubbleService.backgroundBrainReady)
            put("screenInteractive", power.isInteractive)
            put("deviceLocked", keyguard.isDeviceLocked)
            putAll(runtime)
            putAll(CurrentAppResolver.diagnosticStatus(activity))
            putAll(CompanionNotification.diagnosticStatus(activity))
            putAll(DelayedProactiveTestReceiver.diagnosticStatus(activity))
        }
    }

    private fun historicalExitReason(context: Context): Map<String, Any> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return emptyMap()
        val manager = context.getSystemService(ActivityManager::class.java)
        val exits = manager.getHistoricalProcessExitReasons(context.packageName, 0, 32)
        return HistoricalProcessExits.summarize(context.packageName, exits.map { info ->
            HistoricalProcessExits.Exit(
                process = info.processName,
                reason = exitReasonKey(info.reason),
                at = info.timestamp,
                status = info.status,
                importance = info.importance,
                pssKb = info.pss,
                rssKb = info.rss,
            ) {
                val anr = if (info.reason == ApplicationExitInfo.REASON_ANR) {
                    runCatching { info.traceInputStream }.getOrNull()
                } else null
                val native = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                    info.reason == ApplicationExitInfo.REASON_CRASH_NATIVE) {
                    runCatching { info.traceInputStream }.getOrNull()
                } else null
                HistoricalAnrTraceSanitizer.summarize(anr) +
                    HistoricalNativeTombstoneSanitizer.summarize(native)
            }
        })
    }

    private fun exitReasonKey(reason: Int): String = when (reason) {
        ApplicationExitInfo.REASON_EXIT_SELF -> "exit_self"
        ApplicationExitInfo.REASON_SIGNALED -> "signaled"
        ApplicationExitInfo.REASON_LOW_MEMORY -> "low_memory"
        ApplicationExitInfo.REASON_CRASH -> "crash"
        ApplicationExitInfo.REASON_CRASH_NATIVE -> "native_crash"
        ApplicationExitInfo.REASON_ANR -> "anr"
        ApplicationExitInfo.REASON_INITIALIZATION_FAILURE -> "initialization_failure"
        ApplicationExitInfo.REASON_PERMISSION_CHANGE -> "permission_change"
        ApplicationExitInfo.REASON_EXCESSIVE_RESOURCE_USAGE -> "excessive_resource"
        ApplicationExitInfo.REASON_USER_REQUESTED -> "user_requested"
        ApplicationExitInfo.REASON_USER_STOPPED -> "user_stopped"
        ApplicationExitInfo.REASON_DEPENDENCY_DIED -> "dependency_died"
        ApplicationExitInfo.REASON_OTHER -> "other"
        ApplicationExitInfo.REASON_FREEZER -> "freezer"
        ApplicationExitInfo.REASON_PACKAGE_STATE_CHANGE -> "package_state_change"
        ApplicationExitInfo.REASON_PACKAGE_UPDATED -> "package_updated"
        else -> "unknown_$reason"
    }

    private fun hasNotificationPermission(): Boolean =
        Build.VERSION.SDK_INT < 33 ||
            activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED

    private fun requestNotifications(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < 33 || hasNotificationPermission()) {
            result.success(true)
            return
        }
        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQUEST_NOTIFICATIONS, result)
    }

    private fun requestPermissions(
        permissions: Array<String>,
        requestCode: Int,
        result: MethodChannel.Result,
    ) {
        if (permissionResult != null) {
            result.error("permission_busy", "Another permission request is active", null)
            return
        }
        permissionResult = result
        permissionRequestCode = requestCode
        try {
            activity.requestPermissions(permissions, requestCode)
        } catch (_: RuntimeException) {
            permissionResult = null
            permissionRequestCode = null
            result.error("permission_unavailable", "Unable to request permission", null)
        }
    }

    private fun setOverlayUnread(count: Int, messageId: String? = null) {
        val safe = count.coerceAtLeast(0)
        activity.getSharedPreferences(OverlayBubbleService.PREFS, Context.MODE_PRIVATE)
            .edit().putInt(OverlayBubbleService.KEY_UNREAD, safe)
            .putString(OverlayBubbleService.KEY_UNREAD_OWNER, messageId).apply()
        if (safe > 0) CompanionNotification.attentionChanged()
        if (OverlayBubbleService.running) {
            runCatching {
                activity.startService(
                    Intent(activity, OverlayBubbleService::class.java).apply {
                        action = OverlayBubbleService.ACTION_SET_UNREAD
                        putExtra(OverlayBubbleService.EXTRA_COUNT, safe)
                    },
                )
            }
        }
    }

    private fun setPetConversationState(
        generationActive: Boolean,
        generationPhase: String,
        ttsPhase: String,
    ) {
        if (!OverlayBubbleService.running) return
        runCatching {
            activity.startService(
                Intent(activity, OverlayBubbleService::class.java).apply {
                    action = OverlayBubbleService.ACTION_SET_PET_CONVERSATION
                    putExtra(OverlayBubbleService.EXTRA_GENERATION_ACTIVE, generationActive)
                    putExtra(OverlayBubbleService.EXTRA_GENERATION_PHASE, generationPhase)
                    putExtra(OverlayBubbleService.EXTRA_TTS_PHASE, ttsPhase)
                },
            )
        }
    }

    private fun hasUsageAccess(): Boolean {
        val appOps = activity.getSystemService(AppOpsManager::class.java)
        val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            appOps.unsafeCheckOpNoThrow(
                AppOpsManager.OPSTR_GET_USAGE_STATS,
                Process.myUid(),
                activity.packageName,
            )
        } else {
            @Suppress("DEPRECATION")
            appOps.checkOpNoThrow(
                AppOpsManager.OPSTR_GET_USAGE_STATS,
                Process.myUid(),
                activity.packageName,
            )
        }
        return mode == AppOpsManager.MODE_ALLOWED
    }

    private fun accessibilityServiceStatus(): Map<String, Any> {
        val enabled = Settings.Secure.getString(
            activity.contentResolver,
            Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
        ).orEmpty()
        val expected = ComponentName(activity, AccessibilityBridgeService::class.java)
        val components = enabled
            .split(':')
            .mapNotNull { item ->
                val trimmed = item.trim()
                if (trimmed.isEmpty()) null else ComponentName.unflattenFromString(trimmed)
            }
        val componentMatch = components.any { component ->
            component.packageName.equals(expected.packageName, ignoreCase = true) &&
                component.className.equals(expected.className, ignoreCase = true)
        }
        val packageEntryCount = components.count { component ->
            component.packageName.equals(activity.packageName, ignoreCase = true)
        }
        CompanionRuntimeState.noteAccessibilityStatusProbe(
            activity,
            componentMatch,
        )
        return mapOf(
            "accessibilityComponentMatch" to componentMatch,
            "accessibilityEnabledEntryCount" to components.size,
            "accessibilityPackageEntryCount" to packageEntryCount,
            "accessibilityStatusProbeAt" to System.currentTimeMillis(),
        )
    }

    private fun isAccessibilityEnabled(): Boolean =
        accessibilityServiceStatus()["accessibilityComponentMatch"] == true

    private fun isNotificationListenerEnabled(): Boolean {
        val enabled = Settings.Secure.getString(
            activity.contentResolver,
            "enabled_notification_listeners",
        ).orEmpty()
        return enabled.split(':').any { item ->
            runCatching { ComponentName.unflattenFromString(item)?.packageName == activity.packageName }
                .getOrDefault(false)
        }
    }

    private fun deviceLabel(): String = "${Build.MANUFACTURER} ${Build.MODEL}"
        .trim()
        .ifBlank { "Android device" }
        .take(80)

    private fun perceptionState(): Map<String, Any> {
        val power = activity.getSystemService(PowerManager::class.java)
        val keyguard = activity.getSystemService(KeyguardManager::class.java)
        return mapOf(
            "usageAccess" to hasUsageAccess(),
            "screenInteractive" to power.isInteractive,
            "deviceLocked" to keyguard.isDeviceLocked,
            "notificationListenerConnected" to CompanionRuntimeState.notificationListenerConnected,
            "accessibilityConnected" to CompanionRuntimeState.accessibilityConnected,
        )
    }

    @Suppress("DEPRECATION")
    private fun appLabel(packageName: String): String {
        val info = runCatching {
            if (Build.VERSION.SDK_INT >= 33) {
                activity.packageManager.getApplicationInfo(
                    packageName,
                    PackageManager.ApplicationInfoFlags.of(0),
                )
            } else {
                activity.packageManager.getApplicationInfo(packageName, 0)
            }
        }.getOrNull() ?: return ""
        return runCatching {
            activity.packageManager.getApplicationLabel(info)
                .toString()
                .replace(Regex("\\s+"), " ")
                .trim()
                .take(80)
        }.getOrDefault("")
    }

    @Suppress("DEPRECATION")
    private fun appCategory(packageName: String): String {
        val info = runCatching {
            if (Build.VERSION.SDK_INT >= 33) {
                activity.packageManager.getApplicationInfo(
                    packageName,
                    PackageManager.ApplicationInfoFlags.of(0),
                )
            } else {
                activity.packageManager.getApplicationInfo(packageName, 0)
            }
        }.getOrNull() ?: return "unknown"
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            return when (info.category) {
                ApplicationInfo.CATEGORY_GAME -> "game"
                ApplicationInfo.CATEGORY_AUDIO -> "audio"
                ApplicationInfo.CATEGORY_VIDEO -> "video"
                ApplicationInfo.CATEGORY_IMAGE -> "image"
                ApplicationInfo.CATEGORY_SOCIAL -> "social"
                ApplicationInfo.CATEGORY_NEWS -> "news"
                ApplicationInfo.CATEGORY_MAPS -> "maps"
                ApplicationInfo.CATEGORY_PRODUCTIVITY -> "productivity"
                else -> if ((info.flags and ApplicationInfo.FLAG_IS_GAME) != 0) "game" else "unknown"
            }
        }
        return if ((info.flags and ApplicationInfo.FLAG_IS_GAME) != 0) "game" else "unknown"
    }

    private fun recentUsage(minutes: Int): List<Map<String, Any>> {
        val manager = activity.getSystemService(UsageStatsManager::class.java)
        val power = activity.getSystemService(PowerManager::class.java)
        val end = System.currentTimeMillis()
        val start = end - minutes.coerceIn(1, 24 * 60) * 60_000L
        val output = ArrayList<Map<String, Any>>()
        val categoryCache = HashMap<String, String>()
        val labelCache = HashMap<String, String>()
        var usageEventCount = 0
        var eventCurrentPackage = ""
        var eventCurrentObservedAt = 0L

        if (hasUsageAccess()) {
            val events = manager.queryEvents(start, end)
            val event = UsageEvents.Event()
            while (events.hasNextEvent()) {
                events.getNextEvent(event)
                val eventPackage = event.packageName ?: continue
                if (eventPackage == activity.packageName) continue
                val label = when (event.eventType) {
                    UsageEvents.Event.ACTIVITY_RESUMED -> {
                        eventCurrentPackage = eventPackage
                        eventCurrentObservedAt = event.timeStamp
                        "foreground"
                    }
                    UsageEvents.Event.ACTIVITY_PAUSED -> {
                        if (eventCurrentPackage == eventPackage) {
                            eventCurrentPackage = ""
                            eventCurrentObservedAt = 0L
                        }
                        "background"
                    }
                    UsageEvents.Event.USER_INTERACTION -> "interaction"
                    else -> null
                } ?: continue
                usageEventCount += 1
                output += mapOf(
                    "packageName" to eventPackage,
                    "timestamp" to event.timeStamp,
                    "eventType" to label,
                    "appCategory" to categoryCache.getOrPut(eventPackage) {
                        appCategory(eventPackage)
                    },
                    "appLabel" to labelCache.getOrPut(eventPackage) {
                        appLabel(eventPackage)
                    },
                    "contextSource" to "usage_events",
                )
                if (output.size > 200) output.removeAt(0)
            }
        }

        var currentPackage = ""
        var currentSource = "none"
        var currentObservedAt = 0L
        if (power.isInteractive) {
            val accessibility = CompanionRuntimeState.foregroundWindowSnapshot()
            val accessibilityAge = accessibility
                ?.let { (end - it.observedAt).coerceAtLeast(0L) }
                ?: Long.MAX_VALUE
            if (accessibility != null && accessibilityAge <= 30 * 60_000L) {
                if (accessibility.packageName != activity.packageName) {
                    currentPackage = accessibility.packageName
                    currentSource = "accessibility_window"
                    currentObservedAt = accessibility.observedAt
                } else {
                    currentSource = "self_window"
                    currentObservedAt = accessibility.observedAt
                }
            } else if (eventCurrentPackage.isNotBlank()) {
                currentPackage = eventCurrentPackage
                currentSource = "usage_events"
                currentObservedAt = eventCurrentObservedAt
            } else if (hasUsageAccess()) {
                val fallback = runCatching {
                    manager.queryUsageStats(
                        UsageStatsManager.INTERVAL_DAILY,
                        (end - 10 * 60_000L).coerceAtLeast(0L),
                        end,
                    ).filter {
                        it.packageName != activity.packageName && it.lastTimeUsed > 0L
                    }.maxByOrNull { it.lastTimeUsed }
                }.getOrNull()
                if (fallback != null && end - fallback.lastTimeUsed <= 2 * 60_000L) {
                    currentPackage = fallback.packageName
                    currentSource = "usage_stats_fallback"
                    currentObservedAt = fallback.lastTimeUsed
                }
            }
        }

        if (currentPackage.isNotBlank()) {
            val resolvedLabel = labelCache.getOrPut(currentPackage) {
                appLabel(currentPackage)
            }
            output += mapOf(
                "packageName" to currentPackage,
                "timestamp" to end,
                "eventType" to "foreground",
                "appCategory" to categoryCache.getOrPut(currentPackage) {
                    appCategory(currentPackage)
                },
                "appLabel" to resolvedLabel,
                "contextSource" to currentSource,
            )
            CompanionRuntimeState.noteCurrentAppFusion(
                source = currentSource,
                ageMs = (end - currentObservedAt).coerceAtLeast(0L),
                usageEventCount = usageEventCount,
                labelResolved = resolvedLabel.isNotBlank(),
            )
        } else {
            CompanionRuntimeState.noteCurrentAppFusion(
                source = currentSource,
                ageMs = currentObservedAt.takeIf { it > 0L }
                    ?.let { (end - it).coerceAtLeast(0L) } ?: -1L,
                usageEventCount = usageEventCount,
                labelResolved = false,
            )
        }
        return output
    }

    companion object {
        private const val METHOD_CHANNEL = "ai_companion/system"
        private const val REQUEST_NOTIFICATIONS = 4201
        private const val REQUEST_MANUAL_SAVE = 4203
        private const val REQUEST_MANUAL_OPEN = 4204
        private const val REQUEST_DIAGNOSTIC_SAVE = 4205
        private const val REQUEST_PROMPT_SAVE = 4206
        private const val REQUEST_PROMPT_OPEN = 4207
        private const val REQUEST_BACKUP_SAVE = 4208
        private const val REQUEST_BACKUP_OPEN = 4209
        private const val REQUEST_PLAIN_BACKUP_SAVE = 4210
        private const val REQUEST_PLAIN_BACKUP_OPEN = 4211
        private const val REQUEST_TTS_ROBERTA_OPEN = 4212
        private const val REQUEST_GALLERY_WRITE = 4213
        private const val MAX_PLAIN_BACKUP_BYTES = 8L * 1024L * 1024L * 1024L
        private const val MAX_PROMPT_PACK_BYTES = 2 * 1024 * 1024
        private const val MAX_WORK_EXPORT_BYTES = 18 * 1024 * 1024
        private const val MAX_TTS_MODEL_BYTES = 1024L * 1024L * 1024L
    }
}
