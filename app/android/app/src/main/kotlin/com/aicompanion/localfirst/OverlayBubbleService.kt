package com.aicompanion.localfirst

import android.app.KeyguardManager
import android.app.Service
import android.content.BroadcastReceiver
import android.content.ComponentCallbacks2
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.util.LruCache
import android.graphics.Paint
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.provider.Settings
import android.text.InputType
import android.text.SpannableString
import android.text.Spanned
import android.text.style.ForegroundColorSpan
import android.text.style.StyleSpan
import android.view.Gravity
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.ViewConfiguration
import android.view.WindowInsets
import android.view.WindowManager
import android.view.animation.AlphaAnimation
import android.view.animation.Animation
import android.view.inputmethod.InputMethodManager
import android.widget.AbsListView
import android.widget.BaseAdapter
import android.widget.Button
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ListView
import android.widget.ScrollView
import android.widget.TextView
import com.aicompanion.localfirst.pet.PetConversationPolicy
import com.aicompanion.localfirst.pet.PetDisplayPolicy
import com.aicompanion.localfirst.pet.PetOverlayWindow
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.lang.ref.WeakReference
import java.util.concurrent.Executors
import org.json.JSONObject
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale
import kotlin.math.abs
import kotlin.math.hypot

/** One instance per engine. Only forward transitions extend the deadline.
 * Uptime excludes deep sleep. A timeout while Dart may own a media lease is
 * diagnostic only: destroying the isolate cannot cancel native file I/O. */
internal class OverlayStartupWatchdog(
    private val handler: Handler,
    private val expired: (stage: String, mayOwnLease: Boolean) -> Unit,
) {
    private var stage = "launch"
    private val timeout = Runnable { expired(stage, stage == "waiting_media" || stage == "recovering") }

    init { handler.postDelayed(timeout, 12_000L) }

    fun advance(next: String): Boolean {
        val recovery = stage == "waiting_media" || stage == "recovering"
        val delay = when {
            stage == "launch" && next == "waiting_media" -> 45_000L
            stage == "waiting_media" && next == "recovering" -> 120_000L
            recovery && next == "recovery_failed" -> 500L // lease released
            recovery && next == "services" -> 45_000L
            else -> return false
        }
        handler.removeCallbacks(timeout)
        stage = next
        handler.postDelayed(timeout, delay)
        return true
    }

    fun ready(): Boolean {
        if (stage != "services" && stage != "ready") return false
        stage = "ready"
        handler.removeCallbacks(timeout)
        return true
    }
}

/**
 * Foreground companion service hosting two real Android overlay windows:
 *
 * 1. a tiny draggable unread bubble;
 * 2. a native WindowManager chat panel backed by the persistent headless
 *    FlutterEngine.
 *
 * v0.13 intentionally does NOT put a FlutterView directly inside a Service
 * overlay. Flutter's current embedding documents FlutterView as Activity-owned
 * advanced integration. The native panel keeps TYPE_APPLICATION_OVERLAY fully
 * supported while all conversation/memory/Desire logic stays in Dart.
 */
class OverlayBubbleService : Service() {
    private lateinit var windowManager: WindowManager
    private val lifetime = OverlayWindowSession()
    private var chatDiagnostics: OverlayChatDiagnostics? = null
    private val submissions = OverlaySubmissionState()
    private val submissionIo = Executors.newSingleThreadExecutor()
    private var generationPollRequest = 0L
    private var inlineReplyRequest = 0L
    private val submissionPrefs by lazy { applicationContext.getSharedPreferences("overlay_pending_submission_v1", Context.MODE_PRIVATE) }
    private val submissionLogExecutor = ThreadPoolExecutor(1, 1, 0L, TimeUnit.MILLISECONDS,
        ArrayBlockingQueue<Runnable>(16), ThreadPoolExecutor.DiscardPolicy())
    private var chatRemovalPending = false
    private var chatRemovalAttempts = 0
    private var chatHealthRecoveryAttempts = 0
    private var lastRenderedGeneration: List<Any?>? = null
    private val historyRefresh = OverlayHistoryRefreshState()
    private val thumbnailCache = object : LruCache<String, Bitmap>(8 * 1024) {
        override fun sizeOf(key: String, value: Bitmap): Int =
            (value.allocationByteCount / 1024).coerceAtLeast(1)
    }
    private data class ThumbnailTarget(val view: WeakReference<ImageView>, val epoch: Long)
    private val pendingThumbnails = mutableMapOf<String, MutableList<ThumbnailTarget>>()
    private val thumbnailExecutor = ThreadPoolExecutor(1, 1, 0L, TimeUnit.MILLISECONDS,
        ArrayBlockingQueue<Runnable>(24), ThreadPoolExecutor.AbortPolicy())

    private var bubbleRoot: FrameLayout? = null
    private var badge: TextView? = null
    private lateinit var bubbleParams: WindowManager.LayoutParams
    private var petOverlayWindow: PetOverlayWindow? = null
    private var bubbleOptionsRoot: View? = null
    private var bubbleOptionsParams: WindowManager.LayoutParams? = null
    private var bubbleLastTapAtMs = 0L
    private var bubbleLastTapRawX = 0f
    private var bubbleLastTapRawY = 0f
    private var pendingBubbleSingleTap: Runnable? = null

    private var chatRoot: FrameLayout? = null
    private var chatList: ListView? = null
    private var chatAdapter: NativeChatAdapter? = null
    private var chatInput: OverlayEditText? = null
    private var chatSend: Button? = null
    private var chatStatus: TextView? = null
    private var chatLoadOlder: Button? = null
    private var chatLatest: Button? = null
    private var followChatTail = true
    private var readingGesture = false
    private var historyExtended = false
    private var pendingReadReceipt = false
    private var reviewReplies: Button? = null
    private val replyListener: () -> Unit = { updateReplyReview() }
    private var chatParams: WindowManager.LayoutParams? = null
    private var chatExpanded = false
    private var chatInputMode = false
    private var chatSending = false
    private var overlaySubmitCommandPending = false
    private var overlayCancelling = false
    private var overlayGenerationPhase = "idle"
    private var generationPollEpoch = 0
    private var ttsPollEpoch = 0
    private var petAutonomyPollEpoch = 0
    private var overlayTtsPhase = "idle"
    private var overlayTtsMessageId = ""
    private var overlayTtsLease: Long? = null
    private var preparingSpeech: String? = null
    private var speechBeforePreparation: Long? = null
    private var appGenerationActive = false
    private var appGenerationPhase = "idle"
    private var appTtsPhase = "idle"
    private var appTtsUpdatedAtMs = 0L
    private var petTtsDiscoveryUntilMs = 0L
    private var streamingAssistantMessageId = ""
    private var streamingGenerationJobId = ""
    private var pendingShowAfterUnlock = false
    private var loadedMessages = mutableListOf<NativeChatMessage>()

    private var backgroundEngine: FlutterEngine? = null
    private var backgroundSystemBridge: BackgroundSystemBridge? = null
    private var backgroundValleyDecision: ValleyDecisionChannel? = null
    private var backgroundValleyFishing: ValleyFishingChannel? = null
    private var backgroundTtsBridge: NativeTtsBridge? = null
    private var backgroundEmotionSoundBridge: EmotionSoundBridge? = null
    private var startupCommands: MethodChannel? = null
    private var backgroundCommands: MethodChannel? = null
    private var pendingBrainWakeReason: String? = null
    private var brainWakeAttempt = 0
    private var brainWakeRequest = 0L
    private var brainWakeInFlight = false
    private var brainWakeRetryScheduled = false
    private var brainWakeTimeout: Runnable? = null
    private var backgroundWakeRestarts = 0
    private val permissionProbe = OverlayPermissionProbe()
    private var permissionChatWasVisible = false
    private var inlineReplyWake = false
    private var inlineReplyInFlight = false
    private var backgroundEngineStarting = false
    private var backgroundEngineStartAttempts = 0
    private var backgroundEngineRestart: Runnable? = null
    private var nextVisibleBrainProbeAt = 0L
    private var inputRecoveryScheduled = false
    private var inputRecoveryInProgress = false
    private var scheduledRecoverySessionId = 0
    private var scheduledRecoveryAttempt = 0
    private var coverWindowMutationInProgress = false

    private val mainHandler = Handler(Looper.getMainLooper())
    private val playbackChanged: () -> Unit = {
        // Read the latest ownership on the UI thread, never replay a queued
        // event from a previous speaker or a destroyed overlay.
        mainHandler.post {
            if (lifetime.alive && (chatExpanded || petOverlayWindow != null)) {
                syncNativeSpeech()
            }
        }
    }
    private var stateReceiverRegistered = false
    private var destroyReason = "service_destroyed"

    private val permissionWatch = object : Runnable {
        override fun run() {
            if (!lifetime.alive) return
            if (!CompanionRuntimeState.isOverlayUserEnabled(this@OverlayBubbleService)) {
                destroyReason = "user_disabled"
                stopSelf()
                return
            }
            if (!checkOverlayPermission()) return
            if (!CompanionRuntimeState.isOverlaySystemCoverActive()) {
                if (CompanionRuntimeState.overlayInputSuspect) {
                    if (CompanionRuntimeState.overlayCoverState != "failed" &&
                        CompanionRuntimeState.overlayCoverRecoveryAttempt < COVER_RECOVERY_MAX_ATTEMPTS
                    ) {
                        scheduleCoverRecovery(
                            sessionId = CompanionRuntimeState.currentOverlayCoverSessionId(),
                            attempt = (CompanionRuntimeState.overlayCoverRecoveryAttempt + 1)
                                .coerceAtLeast(1),
                            reason = "suspect_watchdog",
                            delayMs = COVER_RECOVERY_WATCHDOG_DELAY_MS,
                        )
                    } else {
                        // A failed bounded session stays observable for manual
                        // diagnostics; permissionWatch must not become an
                        // unbounded fourth/fifth/... recovery loop.
                        updateOverlayTouchHealth()
                    }
                } else {
                    ensureOverlayHealth("permission_watch")
                }
            }
            mainHandler.removeCallbacks(this)
            val delay = if (permissionProbe.checks > 0)
                permissionProbe.delayUntilNext(android.os.SystemClock.uptimeMillis()) else PERMISSION_WATCH_MS
            mainHandler.postDelayed(this, delay)
        }
    }

    private fun checkOverlayPermission(): Boolean {
        val wasSuspect = permissionProbe.checks > 0
        val now = android.os.SystemClock.uptimeMillis()
        when (permissionProbe.observe(Settings.canDrawOverlays(this), now)) {
            OverlayPermissionProbe.Result.GRANTED -> {
                if (wasSuspect) {
                    NativeEventStore.addDeviceEvent(this, source = "system",
                        eventType = "overlay_permission_recovered", appPackage = packageName,
                        summary = "悬浮权限复查恢复，保留原后台引擎。")
                    if (permissionChatWasVisible && chatExpanded &&
                        !CompanionRuntimeState.isOverlaySystemCoverActive() && !CompanionRuntimeState.isAppVisible()) {
                        chatRoot?.visibility = View.VISIBLE
                        CompanionRuntimeState.setOverlayChatExpanded(true)
                    }
                    permissionChatWasVisible = false
                }
                return true
            }
            OverlayPermissionProbe.Result.SUSPECT -> {
                if (!wasSuspect) {
                    // Stop drawing immediately while confirmation is pending; do not recreate windows.
                    permissionChatWasVisible = chatRoot?.visibility == View.VISIBLE
                    chatRoot?.visibility = View.GONE
                    petOverlayWindow?.setVisible(false)
                    bubbleRoot?.visibility = View.GONE
                    CompanionRuntimeState.setOverlayVisible(false)
                    CompanionRuntimeState.setOverlayChatExpanded(false)
                    NativeEventStore.addDeviceEvent(this, source = "system",
                        eventType = "overlay_permission_suspect", appPackage = packageName,
                        summary = "悬浮权限暂不可用，隐藏窗口并有限复查。")
                }
                mainHandler.removeCallbacks(permissionWatch)
                mainHandler.postDelayed(permissionWatch, permissionProbe.delayUntilNext(now))
            }
            OverlayPermissionProbe.Result.CONFIRMED -> {
                mainHandler.removeCallbacks(permissionWatch)
                NativeEventStore.addDeviceEvent(this, source = "system",
                    eventType = "overlay_permission_lost", appPackage = packageName,
                    summary = "悬浮权限在分隔复查中持续不可用，停止常驻服务。",
                    metadata = mapOf("checks" to permissionProbe.checks))
                destroyReason = "overlay_permission_lost"
                stopSelf()
            }
        }
        return false
    }

    private var screenOff = false

    private fun screenReady(): Boolean {
        val keyguard = getSystemService(KeyguardManager::class.java)
        return PetDisplayPolicy.canShow(
            screenOff, getSystemService(PowerManager::class.java).isInteractive,
            keyguard.isDeviceLocked, keyguard.isKeyguardLocked,
        )
    }

    private fun hideEntryForScreen() {
        petOverlayWindow?.setVisible(false) ?: run { bubbleRoot?.visibility = View.GONE }
        CompanionRuntimeState.setOverlayVisible(false)
    }

    private val deviceStateReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            val action = intent?.action ?: return
            val eventType = when (action) {
                Intent.ACTION_SCREEN_ON -> "screen_on"
                Intent.ACTION_SCREEN_OFF -> "screen_off"
                Intent.ACTION_USER_PRESENT -> "user_present"
                Intent.ACTION_POWER_CONNECTED -> "power_connected"
                Intent.ACTION_POWER_DISCONNECTED -> "power_disconnected"
                else -> return
            }
            val power = getSystemService(PowerManager::class.java)
            val keyguard = getSystemService(KeyguardManager::class.java)
            NativeEventStore.addDeviceEvent(
                this@OverlayBubbleService,
                source = "system",
                eventType = eventType,
                appPackage = packageName,
                summary = when (eventType) {
                    "screen_on" -> "屏幕亮起"
                    "screen_off" -> "屏幕熄灭"
                    "user_present" -> "设备已解锁并进入可交互状态"
                    "power_connected" -> "设备开始充电"
                    "power_disconnected" -> "设备停止充电"
                    else -> eventType
                },
                metadata = mapOf(
                    "interactive" to power.isInteractive,
                    "device_locked" to keyguard.isDeviceLocked,
                ),
            )

            when (action) {
                Intent.ACTION_SCREEN_OFF -> {
                    screenOff = true
                    CurrentAppResolver.clearTrackedApp(
                        this@OverlayBubbleService,
                        "screen_off_broadcast",
                    )
                    pendingShowAfterUnlock = false
                    closeBubbleOptions()
                    collapseChatOverlay("screen_off")
                    hideEntryForScreen()
                }
                Intent.ACTION_SCREEN_ON -> {
                    screenOff = false
                    if (!screenReady()) {
                        closeBubbleOptions()
                        hideEntryForScreen()
                    } else if (!CompanionRuntimeState.isOverlaySystemCoverActive() &&
                        permissionProbe.checks == 0 && !chatExpanded) {
                        // Some devices without a lock screen never emit USER_PRESENT.
                        if (pendingShowAfterUnlock) {
                            pendingShowAfterUnlock = false
                            showChatOverlay("screen_on_pending")
                        } else {
                            ensureOverlayHealth("screen_on")
                        }
                    }
                }
                Intent.ACTION_USER_PRESENT -> {
                    if (power.isInteractive) screenOff = false
                    val allowEntry = screenReady() && permissionProbe.checks == 0 &&
                        !CompanionRuntimeState.isOverlaySystemCoverActive()
                    if (allowEntry && pendingShowAfterUnlock) {
                        pendingShowAfterUnlock = false
                        showChatOverlay("unlock_pending")
                    } else if (allowEntry && !chatExpanded) {
                        petOverlayWindow?.setVisible(true) ?: run {
                            bubbleRoot?.visibility = View.VISIBLE
                        }
                        CompanionRuntimeState.setOverlayVisible(bubbleRoot != null)
                        updateOverlayTouchHealth()
                    }
                    if (CompanionRuntimeState.overlayInputSuspect &&
                        !CompanionRuntimeState.isOverlaySystemCoverActive()
                    ) {
                        scheduleCoverRecovery(
                            sessionId = CompanionRuntimeState.currentOverlayCoverSessionId(),
                            attempt = 1,
                            reason = "device_present_after_cover",
                            delayMs = 250L,
                        )
                    }
                    requestSignalBrainWake(this@OverlayBubbleService, "device_present")
                }
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        // Earlier versions could promote an exhausted notification to an
        // unscoped composer draft. Do not reveal such text to a different DB.
        val draftId = submissionPrefs.getString("request_id", "").orEmpty()
        val legacyDraft = draftId.startsWith(PendingInlineReply.ID_PREFIX)
        if (legacyDraft) clearPersistedOverlay()
        else submissions.restore(draftId, submissionPrefs.getString("text", "").orEmpty())
        InlineReplyStore.run(this, { cleanLegacy() }) {
            if (lifetime.alive && (legacyDraft || it.getOrDefault(false))) {
                CompanionReplyReceiver.notifyUnconfirmed(this)
            }
        }
        InlineReplyStore.listeners.add(replyListener)
        if (!CompanionRuntimeState.isOverlayUserEnabled(this) || !Settings.canDrawOverlays(this)) {
            destroyReason = "startup_precondition_failed"
            stopSelf()
            return
        }

        val notification = CompanionNotification.buildOverlayForeground(this)
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(
                CompanionNotification.OVERLAY_FOREGROUND_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE,
            )
        } else {
            startForeground(CompanionNotification.OVERLAY_FOREGROUND_ID, notification)
        }
        running = true
        CompanionRuntimeState.markServiceStarted(this, "service_created")

        windowManager = getSystemService(WindowManager::class.java)
        if (!createBubble()) {
            destroyReason = "overlay_window_create_failed"
            stopSelf()
            return
        }
        PlaybackSessionRegistry.observeSpeech(playbackChanged)
        syncNativeSpeech()
        registerDeviceStateReceiver()
        startBackgroundBrain()
        mainHandler.postDelayed(permissionWatch, PERMISSION_WATCH_MS)

        val power = getSystemService(PowerManager::class.java)
        val keyguard = getSystemService(KeyguardManager::class.java)
        NativeEventStore.addDeviceEvent(
            this,
            source = "system",
            eventType = "companion_service_started",
            appPackage = packageName,
            summary = "常驻陪伴服务已启动。",
            metadata = mapOf(
                "interactive" to power.isInteractive,
                "device_locked" to keyguard.isDeviceLocked,
            ),
        )
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (!CompanionRuntimeState.isOverlayUserEnabled(this) || (!running && !Settings.canDrawOverlays(this))) {
            destroyReason = "start_command_precondition_failed"
            stopSelf(startId)
            return START_NOT_STICKY
        }
        if (!checkOverlayPermission()) {
            if (permissionProbe.checks >= 3) return START_NOT_STICKY
            // While hidden, retain unread/inline-reply/wake delivery; defer visual-only commands.
            if (intent?.action !in setOf(ACTION_SET_UNREAD, ACTION_INCREMENT_UNREAD, ACTION_CLEAR_UNREAD,
                    ACTION_NOTIFICATION_REPLY, ACTION_WAKE_BRAIN)) return START_STICKY
        }
        when (intent?.action) {
            ACTION_SET_UNREAD -> {
                // The bridge already committed the count and owner. A delayed
                // refresh intent must not overwrite a newer message's badge.
                setUnread(readUnread())
                return START_STICKY
            }
            ACTION_INCREMENT_UNREAD -> {
                setUnread(readUnread() + 1)
                return START_STICKY
            }
            ACTION_CLEAR_UNREAD -> {
                setUnread(0)
                return START_STICKY
            }
            ACTION_SET_PET_CONVERSATION -> {
                val generationWasActive = appGenerationActive
                appGenerationActive = intent.getBooleanExtra(EXTRA_GENERATION_ACTIVE, false)
                appGenerationPhase = intent.getStringExtra(EXTRA_GENERATION_PHASE)
                    ?.takeIf { it in setOf("idle", "thinking", "answering", "cancelling") }
                    ?: "idle"
                appTtsPhase = intent.getStringExtra(EXTRA_TTS_PHASE)
                    ?.takeIf { it in setOf("idle", "synthesizing", "playing") }
                    ?: "idle"
                appTtsUpdatedAtMs = SystemClock.uptimeMillis()
                if (appGenerationActive && !generationWasActive &&
                    (chatExpanded || petOverlayWindow != null)) {
                    beginGenerationPolling()
                } else if (!appGenerationActive && generationWasActive && !chatSending) {
                    stopGenerationPolling()
                    removeStreamingMessage(notify = true)
                    if (chatExpanded) {
                        refreshOverlayMessages(opened = false, attempt = 0)
                    }
                }
                updatePetConversationCue()
                if (appTtsPhase == "playing" && petOverlayWindow != null) beginTtsPolling()
                return START_STICKY
            }
            ACTION_SHOW_CHAT -> {
                showChatOverlay(intent.getStringExtra(EXTRA_REASON) ?: "service_action")
                return START_STICKY
            }
            ACTION_COLLAPSE_CHAT -> {
                collapseChatOverlay(intent.getStringExtra(EXTRA_REASON) ?: "service_action")
                return START_STICKY
            }
            ACTION_NOTIFICATION_REPLY -> {
                if (PendingInlineReply.fromService(intent) == null) {
                    CompanionReplyReceiver.notifyUnconfirmed(this)
                    return START_STICKY
                }
                // The receiver has already committed the scoped row. Replaying an
                // old intent must never recreate a retired or manually held reply.
                // Dart wakes the scheduler only after accepting the bound reply.
                // An expired notification must not wake work in the new archive.
                if (backgroundEngine == null) startBackgroundBrain()
                flushInlineReplies()
                return START_STICKY
            }
            ACTION_SET_ENTRY_MODE -> {
                switchEntryMode(
                    normalizeEntryMode(intent.getStringExtra(EXTRA_ENTRY_MODE)),
                    intent.getStringExtra(EXTRA_REASON) ?: "service_action",
                )
                return START_STICKY
            }
            ACTION_SET_PET_SIZE -> {
                val size = PetOverlayWindow.normalizedSize(
                    intent.getStringExtra(EXTRA_PET_SIZE),
                )
                getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
                    .putString(PetOverlayWindow.KEY_PET_SIZE, size)
                    .apply()
                petOverlayWindow?.resize(size)
                return START_STICKY
            }
            ACTION_SET_DIALOGUE_COLOR -> {
                chatAdapter?.notifyDataSetChanged()
                return START_STICKY
            }
            ACTION_RECONCILE -> {
                val reconcileReason = intent.getStringExtra(EXTRA_REASON) ?: "service_reconcile"
                if (reconcileReason == "visible_activity_reconcile" && CompanionRuntimeState.isAppVisible()) {
                    probeMissingBackgroundBrain()
                }
                if (reconcileReason == "visible_activity_reconcile" &&
                    (CompanionRuntimeState.isOverlaySystemCoverActive() ||
                        CompanionRuntimeState.overlayInputSuspect)
                ) {
                    handleSystemCoverExited("visible_activity_reconcile")
                } else if (CompanionRuntimeState.isOverlaySystemCoverActive()) {
                    updateOverlayTouchHealth()
                } else {
                    // A visible Activity is not proof that the overlay input channel
                    // is stale. v0.30.2 rebuilt on every resume and created a
                    // self-heal loop on HyperOS. Rebuild only when a prior cover
                    // transition explicitly marked the channel suspect.
                    ensureOverlayHealth(
                        "reconcile:$reconcileReason",
                        rebuildInputChannel = CompanionRuntimeState.consumeOverlayInputSuspect(),
                    )
                }
                return START_STICKY
            }
            ACTION_SYSTEM_COVER_ENTER -> {
                handleSystemCoverEntered(
                    reason = intent.getStringExtra(EXTRA_REASON) ?: "system_cover_enter",
                    detachBubble = intent.getBooleanExtra(EXTRA_DETACH_BUBBLE, true),
                )
                return START_STICKY
            }
            ACTION_SYSTEM_COVER_EXIT -> {
                handleSystemCoverExited(
                    intent.getStringExtra(EXTRA_REASON) ?: "system_cover_exit",
                )
                return START_STICKY
            }
            ACTION_PET_VISUAL_MANAGER_READY -> {
                // Rebind only a pet that actually started before accessibility.
                // A file picker used to cause this same upgrade accidentally.
                val pet = petOverlayWindow
                if (pet != null &&
                    pet.params?.type != WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY &&
                    AccessibilityBridgeService.petVisualWindowManager() != null &&
                    !CompanionRuntimeState.isOverlaySystemCoverActive() && !chatExpanded) {
                    ensureOverlayHealth("pet_accessibility_wide_window", rebuildInputChannel = true)
                }
                return START_STICKY
            }
            ACTION_WAKE_BRAIN -> {
                val wakeReason = intent.getStringExtra(EXTRA_REASON) ?: "native_wake"
                pendingBrainWakeReason = wakeReason.take(120)
                // Coalesce event storms without resetting an in-flight request's failure budget.
                if (!brainWakeInFlight && !brainWakeRetryScheduled && backgroundEngine == null) brainWakeAttempt = 0
                if (backgroundEngine == null) startBackgroundBrain()
                signalBackgroundBrainWake()
                return START_STICKY
            }
        }
        val reason = intent?.getStringExtra(EXTRA_REASON)
            ?: intent?.action
            ?: if (flags and START_FLAG_RETRY != 0) "system_retry" else "sticky_restart"
        CompanionRuntimeState.noteServiceCommand(this, reason)
        return START_STICKY
    }

    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        if (level >= ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW) thumbnailCache.evictAll()
        CompanionRuntimeState.noteTrimMemory(this, level)
        if (level >= ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW) {
            backgroundEngine?.let { engine ->
                runCatching { engine.systemChannel.sendMemoryPressureWarning() }
                runCatching { engine.dartExecutor.notifyLowMemoryWarning() }
            }
        }
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        petOverlayWindow?.onConfigurationChanged() ?: bubbleRoot?.let { view ->
            restoreNormalizedBubblePosition()
            clampBubbleToSafeArea()
            persistBubblePosition()
            updateBubbleLayout(view)
            if (bubbleOptionsRoot != null) repositionBubbleOptions()
        }
        if (chatExpanded) updateChatLayoutForScreen()
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        CompanionRuntimeState.noteTaskRemoved(this)
        NativeEventStore.addDeviceEvent(
            this,
            source = "system",
            eventType = "app_task_removed",
            appPackage = packageName,
            summary = "完整 App 已从最近任务中移除，常驻陪伴保持开启。",
        )
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        chatDiagnostics?.stopping(destroyReason, chatInputMode, submissionLogExecutor)
        PlaybackSessionRegistry.removeSpeechObserver(playbackChanged)
        lifetime.destroy()
        mainHandler.removeCallbacksAndMessages(null)
        thumbnailExecutor.shutdownNow()
        submissionLogExecutor.shutdown()
        pendingThumbnails.clear()
        thumbnailCache.evictAll()
        mainHandler.removeCallbacks(permissionWatch)
        stopPetAutonomyPolling()
        unregisterDeviceStateReceiver()
        running = false
        InlineReplyStore.listeners.remove(replyListener)
        InlineReplyStore.run(this, { nextOverlay() != null }) {
            if (it.getOrDefault(false)) InlineReplyStore.changed()
        }
        pendingShowAfterUnlock = false
        pendingBrainWakeReason = null
        invalidateBrainWakeRequest()
        brainWakeAttempt = 0
        backgroundEngineStarting = false
        backgroundEngineRestart = null
        inputRecoveryScheduled = false
        inputRecoveryInProgress = false
        scheduledRecoverySessionId = 0
        scheduledRecoveryAttempt = 0
        coverWindowMutationInProgress = false
        CompanionRuntimeState.setOverlayRecoveryInProgress(false)
        CompanionRuntimeState.setOverlayVisible(false)
        CompanionRuntimeState.setOverlayChatExpanded(false)
        CompanionRuntimeState.setOverlayTouchHealth(
            bubbleAttached = false,
            bubbleTouchable = false,
            positionSafe = false,
            chatWindowAttached = false,
        )
        hideKeyboard()
        closeBubbleOptions()
        pendingBubbleSingleTap?.let(mainHandler::removeCallbacks)
        pendingBubbleSingleTap = null
        removeChatWindow()
        val pet = petOverlayWindow
        petOverlayWindow = null
        if (pet != null) {
            pet.release(removeRoot = true)
        } else {
            bubbleRoot?.let { runCatching { windowManager.removeView(it) } }
        }
        bubbleRoot = null
        clearBackgroundCommands()
        backgroundTtsBridge?.dispose()
        backgroundTtsBridge = null
        backgroundEmotionSoundBridge?.dispose()
        backgroundEmotionSoundBridge = null
        backgroundSystemBridge?.dispose()
        backgroundSystemBridge = null
        backgroundValleyDecision?.dispose()
        backgroundValleyDecision = null
        backgroundValleyFishing?.dispose()
        backgroundValleyFishing = null
        backgroundEngine?.destroy()
        backgroundEngine = null
        backgroundBrainReady = false
        CompanionRuntimeState.markServiceStopped(this, destroyReason)
        NativeEventStore.addDeviceEvent(
            this,
            source = "system",
            eventType = "companion_service_stopped",
            appPackage = packageName,
            summary = "常驻陪伴服务已停止：$destroyReason",
        )
        submissionIo.shutdown()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun createBubble(): Boolean {
        if (!lifetime.alive || !Settings.canDrawOverlays(this)) return false
        if (entryMode(this) == ENTRY_MODE_PET) return createPetEntry()
        val size = dp(BUBBLE_AVATAR_DP)
        val container = OverlayBubbleRoot(this).apply {
            clipChildren = false
            clipToPadding = false
        }
        val avatar = ImageView(this).apply {
            setImageResource(R.drawable.companion_bubble_avatar)
            scaleType = ImageView.ScaleType.CENTER_CROP
            background = rounded(CompanionNativeStyle.accent, 999f)
            clipToOutline = true
            elevation = dp(6).toFloat()
            contentDescription = "打开伴侣聊天"
        }
        container.addView(
            avatar,
            FrameLayout.LayoutParams(size, size).apply { gravity = Gravity.CENTER },
        )
        badge = TextView(this).apply {
            textSize = 10f
            gravity = Gravity.CENTER
            setTextColor(Color.WHITE)
            background = rounded(Color.rgb(229, 69, 96), 999f)
            elevation = dp(12).toFloat()
            translationZ = dp(12).toFloat()
            visibility = View.GONE
        }
        container.addView(
            badge,
            FrameLayout.LayoutParams(dp(BUBBLE_BADGE_DP), dp(BUBBLE_BADGE_DP)).apply {
                gravity = Gravity.TOP or Gravity.END
            },
        )
        badge?.bringToFront()

        val prefs = getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val safeArea = bubbleSafeArea()
        val defaultX = (safeArea.right - dp(BUBBLE_WINDOW_DP)).coerceAtLeast(safeArea.left)
        val defaultY = (safeArea.top + (safeArea.height / 3)).coerceAtMost(
            (safeArea.bottom - dp(BUBBLE_WINDOW_DP)).coerceAtLeast(safeArea.top),
        )
        bubbleParams = WindowManager.LayoutParams(
            dp(BUBBLE_WINDOW_DP),
            dp(BUBBLE_WINDOW_DP),
            overlayWindowType(),
            bubbleModeFlags(),
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            x = prefs.getInt(KEY_X, defaultX)
            y = prefs.getInt(KEY_Y, defaultY)
        }
        attachDrag(container)
        restoreNormalizedBubblePosition()
        clampBubbleToSafeArea()
        persistBubblePosition()
        return runCatching {
            bubbleRoot = container
            windowManager.addView(container, bubbleParams)
            container.visibility = if (screenReady()) View.VISIBLE else View.GONE
            CompanionRuntimeState.setOverlayVisible(container.visibility == View.VISIBLE)
            setUnread(readUnread())
            updateOverlayTouchHealth()
            true
        }.getOrElse { error ->
            bubbleRoot = null
            CompanionRuntimeState.setOverlayVisible(false)
            NativeEventStore.addDeviceEvent(
                this,
                source = "system",
                eventType = "overlay_window_create_failed",
                appPackage = packageName,
                summary = "${error.javaClass.simpleName}: ${error.message ?: "unknown"}",
            )
            false
        }
    }

    private fun createPetEntry(): Boolean {
        val host = PetOverlayWindow(
            context = this,
            windowManager = windowManager,
            overlayWindowType = overlayWindowType(),
            // “打开聊天” belongs to the overlay surface: keep the user in the
            // app they are currently using and expand the floating chat.
            onOpenChat = { showChatOverlay("pet_double_tap_menu") },
            onSwitchToBubble = {
                switchEntryMode(ENTRY_MODE_BUBBLE, "pet_double_tap_menu")
            },
            onTouchActivity = CompanionRuntimeState::noteOverlayTouch,
        )
        if (!host.attach()) {
            NativeEventStore.addDeviceEvent(
                this,
                source = "system",
                eventType = "pet_overlay_window_create_failed",
                appPackage = packageName,
                summary = "桌宠悬浮窗口创建失败。",
            )
            return false
        }
        petOverlayWindow = host
        bubbleRoot = host.root
        bubbleParams = requireNotNull(host.params)
        badge = host.badge
        val visible = screenReady()
        host.setVisible(visible)
        updatePetConversationCue()
        if (backgroundBrainReady) beginPetAutonomyPolling()
        CompanionRuntimeState.setOverlayVisible(visible)
        setUnread(readUnread())
        updateOverlayTouchHealth()
        return true
    }

    private fun switchEntryMode(mode: String, reason: String) {
        val normalized = normalizeEntryMode(mode)
        getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putString(KEY_ENTRY_MODE, normalized)
            .apply()
        val alreadyPet = petOverlayWindow != null
        if ((normalized == ENTRY_MODE_PET) == alreadyPet && bubbleRoot?.isAttachedToWindow == true) {
            updateOverlayTouchHealth()
            return
        }

        hideKeyboard()
        closeBubbleOptions()
        removeChatWindow()
        val pet = petOverlayWindow
        stopPetAutonomyPolling()
        petOverlayWindow = null
        if (pet != null) {
            pet.release(removeRoot = true)
        } else {
            bubbleRoot?.let { runCatching { windowManager.removeViewImmediate(it) } }
        }
        bubbleRoot = null
        badge = null

        if (!createBubble()) {
            destroyReason = "entry_mode_switch_failed:$normalized"
            stopSelf()
            return
        }
        NativeEventStore.addDeviceEvent(
            this,
            source = "system",
            eventType = "overlay_entry_mode_changed",
            appPackage = packageName,
            summary = "悬浮入口已切换为${if (normalized == ENTRY_MODE_PET) "桌宠" else "悬浮球"}。",
            metadata = mapOf(
                "mode" to normalized,
                "reason" to reason.take(120),
            ),
        )
    }

    // addView registers the root before the first traversal attaches it.
    // A pending attachment still owns a WindowManager slot and must be removed.
    private fun ownsChatRoot(view: View?): Boolean =
        view != null && (view.isAttachedToWindow || view.parent != null)

    private fun createChatWindow(): Boolean {
        if (!lifetime.alive || !Settings.canDrawOverlays(this)) return false
        chatRoot?.let {
            if (ownsChatRoot(it) && !chatRemovalPending) return true
            if (!removeChatWindow()) return false
        }
        lifetime.invalidateWindow()
        lastRenderedGeneration = null
        val root = FrameLayout(this).apply {
            background = CompanionNativeStyle.panel(this, 22f)
            elevation = dp(16).toFloat()
            setPadding(dp(8), dp(8), dp(8), dp(8))
            setOnTouchListener { _, event ->
                if (event.actionMasked == MotionEvent.ACTION_OUTSIDE && chatInputMode) {
                    hideKeyboard()
                    exitChatInputMode()
                }
                false
            }
        }
        val historyWindowEpoch = lifetime.windowEpoch
        root.addOnAttachStateChangeListener(object : View.OnAttachStateChangeListener {
            override fun onViewAttachedToWindow(view: View) {
                mainHandler.post {
                    if (chatRoot === root && isCurrentChatWindow(historyWindowEpoch)) {
                        refreshOverlayMessages(opened = true, attempt = 0)
                    }
                }
            }
            override fun onViewDetachedFromWindow(view: View) = Unit
        })
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
        }
        root.addView(
            column,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            ),
        )

        column.addView(buildChatTopBar())

        chatLoadOlder = Button(this).apply {
            CompanionNativeStyle.button(this)
            setPadding(dp(6), 0, dp(6), 0)
            text = "更早的消息"
            textSize = 12f
            minHeight = 0
            setOnClickListener { loadOlderMessages() }
        }
        followChatTail = true
        readingGesture = false
        historyExtended = false
        pendingReadReceipt = false
        chatLatest = smallButton("回到底部") { followLatestMessages() }.apply { visibility = View.GONE }
        column.addView(LinearLayout(this).apply {
            addView(chatLoadOlder, LinearLayout.LayoutParams(0, dp(38), 1f))
            addView(chatLatest, LinearLayout.LayoutParams(0, dp(38), 1f))
        })

        val adapter = NativeChatAdapter()
        chatAdapter = adapter
        chatList = ListView(this).apply {
            dividerHeight = dp(4)
            this.adapter = adapter
            // ListView's automatic transcript mode can override a manual scroll
            // as a single, very long streaming bubble grows.
            transcriptMode = AbsListView.TRANSCRIPT_MODE_DISABLED
            setOnScrollListener(object : AbsListView.OnScrollListener {
                override fun onScroll(view: AbsListView, first: Int, visible: Int, total: Int) {
                    if (view === chatList && visible > 0 && first + visible == total) acknowledgeOverlayTail()
                }

                override fun onScrollStateChanged(view: AbsListView, state: Int) {
                    if (view !== chatList) return
                    if (state == AbsListView.OnScrollListener.SCROLL_STATE_TOUCH_SCROLL) {
                        readingGesture = true
                        setTailFollowing(false)
                    } else if (state == AbsListView.OnScrollListener.SCROLL_STATE_IDLE && readingGesture) {
                        readingGesture = false
                        val end = view.getChildAt(view.childCount - 1)?.bottom ?: 0
                        setTailFollowing(view.lastVisiblePosition == loadedMessages.lastIndex &&
                            end <= view.height - view.paddingBottom + dp(2))
                    }
                }
            })
        }
        column.addView(
            chatList,
            LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f),
        )

        chatStatus = TextView(this).apply {
            setTextColor(Color.rgb(192, 180, 212))
            textSize = 12f
            gravity = Gravity.CENTER_VERTICAL
            visibility = View.GONE
            setPadding(dp(8), dp(2), dp(8), dp(2))
        }
        column.addView(
            chatStatus,
            LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(26)),
        )

        reviewReplies = smallButton("到主聊核对通知回复") {
            // Opening the full app collapses this window. Never destroy another
            // unsent composer draft just to recover a notification reply.
            if (chatInput?.text.isNullOrEmpty()) openFullApp(openChat = true)
            else setChatStatus("输入框里还有草稿，请先处理后再打开主聊天。", true)
        }.apply { visibility = View.GONE }
        column.addView(reviewReplies, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(38)))
        column.addView(buildComposer())

        val (screenWidth, screenHeight) = screenBounds()
        chatParams = WindowManager.LayoutParams(
            overlayChatWidth(screenWidth),
            overlayChatHeight(screenHeight),
            overlayWindowType(),
            readModeFlags(),
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL
            x = 0
            y = dp(12)
            softInputMode = WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE or
                WindowManager.LayoutParams.SOFT_INPUT_STATE_ALWAYS_HIDDEN
        }

        return runCatching {
            chatRoot = root
            windowManager.addView(root, chatParams)
            root.visibility = View.GONE
            true
        }.getOrElse { error ->
            logChatWindowFailure("add", error)
            removeChatWindow()
            NativeEventStore.addDeviceEvent(
                this,
                source = "system",
                eventType = "overlay_chat_window_create_failed",
                appPackage = packageName,
                summary = "${error.javaClass.simpleName}: ${error.message ?: "unknown"}",
            )
            false
        }
    }

    private fun buildChatTopBar(): View {
        val bar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(8), 0, dp(2), 0)
        }
        bar.addView(
            TextView(this).apply {
                text = "她"
                textSize = 17f
                gravity = Gravity.CENTER_VERTICAL
                typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
                setTextColor(CompanionNativeStyle.ink)
            },
            LinearLayout.LayoutParams(0, dp(46), 1f).apply { gravity = Gravity.CENTER_VERTICAL },
        )
        bar.addView(smallButton("打开") { openFullApp(openChat = true) })
        bar.addView(smallButton("×") { collapseChatOverlay("user_close") })
        return bar
    }

    private fun buildComposer(): View {
        val row = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.BOTTOM
            setPadding(dp(2), dp(4), dp(2), dp(2))
        }
        chatInput = OverlayEditText(this).apply {
            hint = "和她说点什么…"
            setHintTextColor(CompanionNativeStyle.muted)
            setTextColor(Color.WHITE)
            textSize = 15f
            minLines = 1
            maxLines = 4
            inputType = InputType.TYPE_CLASS_TEXT or
                InputType.TYPE_TEXT_FLAG_MULTI_LINE or
                InputType.TYPE_TEXT_FLAG_CAP_SENTENCES
            backgroundTintList = null
            background = CompanionNativeStyle.field(this)
            setPadding(dp(12), dp(8), dp(12), dp(8))
            setOnTouchListener { _, event ->
                if (event.actionMasked == MotionEvent.ACTION_DOWN && chatInput === this) {
                    enterChatInputMode()
                }
                false
            }
            submissions.retryText?.let { setText(it) }
            onImeBack = {
                val input = this
                if (chatInput === input && chatInputMode) {
                    val ticket = lifetime.invalidateInput()
                    mainHandler.postDelayed({
                        if (lifetime.matchesInput(ticket) && chatInput === input &&
                            input.isAttachedToWindow && chatInputMode) {
                            exitChatInputMode()
                        }
                    }, 80L)
                }
            }
        }
        row.addView(
            chatInput,
            LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f),
        )
        chatSend = Button(this).apply {
            CompanionNativeStyle.button(this, primary = true)
            setPadding(dp(4), dp(8), dp(4), dp(8))
            minHeight = dp(44)
            text = when {
                overlayCancelling -> "停止中"
                chatSending -> "停止"
                else -> "发送"
            }
            isEnabled = !overlayCancelling
            setOnClickListener {
                if (chatSending) cancelGenerationFromOverlay() else sendFromOverlay()
            }
        }
        row.addView(
            chatSend,
            LinearLayout.LayoutParams(dp(74), ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                marginStart = dp(6)
            },
        )
        return row
    }

    private fun smallButton(label: String, onClick: () -> Unit): Button = Button(this).apply {
        CompanionNativeStyle.button(this, compact = true)
        text = label
        textSize = 12f
        minWidth = 0
        minHeight = 0
        setPadding(dp(8), 0, dp(8), 0)
        setOnClickListener { onClick() }
        layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, dp(40))
    }

    private fun showChatOverlay(reason: String) {
        if (!lifetime.alive || !Settings.canDrawOverlays(this)) return
        if (reason != "detached_recovery") {
            chatHealthRecoveryAttempts = 0
            chatRemovalAttempts = 0
        }
        if (!screenReady()) {
            pendingShowAfterUnlock = true
            NativeEventStore.addDeviceEvent(
                this,
                source = "system",
                eventType = "overlay_chat_deferred_until_unlock",
                appPackage = packageName,
                summary = "悬浮聊天请求已收到，设备解锁后显示。",
            )
            return
        }
        val reusing = chatExpanded && !chatRemovalPending && ownsChatRoot(chatRoot)
        if (!createChatWindow()) return
        if (!reusing) chatDiagnostics = OverlayChatDiagnostics.install(this, reason)
        closeBubbleOptions()
        pendingShowAfterUnlock = false
        chatExpanded = true
        updateReplyReview()
        CompanionRuntimeState.setOverlayChatExpanded(true)
        if (petOverlayWindow == null) {
            bubbleRoot?.visibility = View.GONE
        }
        chatRoot?.visibility = View.VISIBLE
        if (!reusing) followLatestMessages()
        // A second notification / pet tap may target an already focused
        // editor. Preserve its IME connection, draft and pet surface.
        if (!reusing) {
            chatInputMode = false
            chatParams?.let { params ->
                params.flags = readModeFlags()
                runCatching { windowManager.updateViewLayout(chatRoot, params) }
                    .onFailure { logChatWindowFailure("show", it) }
            }
            keepPetAboveChat("chat_open")
        }
        CompanionRuntimeState.setOverlayVisible(true)
        updateOverlayTouchHealth()
        refreshOverlayMessages(opened = true, attempt = 0)
        // Opening mid-reply can be the first time a collapsed bubble learns
        // of the foreground job. Never require a previous local submission.
        beginGenerationPolling()
        beginTtsPolling()
        NativeEventStore.addDeviceEvent(
            this,
            source = "system",
            eventType = "overlay_chat_opened",
            appPackage = packageName,
            summary = "真悬浮聊天已展开：$reason",
        )
    }

    private fun collapseChatOverlay(reason: String) {
        if (!chatExpanded && chatRoot == null) {
            ensureOverlayHealth("collapse_no_chat:$reason")
            return
        }
        hideKeyboard()
        exitChatInputMode(updateWindow = false)
        removeChatWindow()
        val visible = screenReady()
        petOverlayWindow?.setVisible(visible) ?: run {
            bubbleRoot?.visibility = if (visible) View.VISIBLE else View.GONE
        }
        CompanionRuntimeState.setOverlayVisible(visible && bubbleRoot != null)
        ensureOverlayHealth("collapse:$reason")
        NativeEventStore.addDeviceEvent(
            this,
            source = "system",
            eventType = "overlay_chat_collapsed",
            appPackage = packageName,
            summary = "真悬浮聊天已收起：$reason",
        )
    }

    private fun enterChatInputMode() {
        if (!lifetime.alive || !chatExpanded || chatRemovalPending) return
        val root = chatRoot ?: return
        val input = chatInput ?: return
        val params = chatParams ?: return
        if (!input.isAttachedToWindow || !root.isAttachedToWindow) return
        // Re-tapping also cancels a delayed back callback on this editor.
        val ticket = lifetime.invalidateInput()
        if (chatInputMode && input.hasFocus()) return
        chatDiagnostics?.stage("ime_enter", true)
        val oldFlags = params.flags
        params.flags = inputModeFlags()
        try {
            windowManager.updateViewLayout(root, params)
        } catch (error: RuntimeException) {
            params.flags = oldFlags
            chatDiagnostics?.stage("layout_failed", false)
            logChatWindowFailure("ime_layout", error)
            return
        }
        chatInputMode = true
        input.post {
            if (!lifetime.matchesInput(ticket) || chatInput !== input || !chatInputMode ||
                !input.isAttachedToWindow || !root.isAttachedToWindow) return@post
            try {
                if (!input.requestFocus()) {
                    exitChatInputMode()
                    return@post
                }
                val shown = getSystemService(InputMethodManager::class.java)
                    .showSoftInput(input, InputMethodManager.SHOW_IMPLICIT)
                chatDiagnostics?.stage(if (shown) "ime_requested" else "ime_unconfirmed", true)
            } catch (error: RuntimeException) {
                logChatWindowFailure("ime_show", error)
                exitChatInputMode()
                return@post
            }
            petOverlayWindow?.setVisible(screenReady())
        }
    }

    private fun clearInputFocus() {
        try {
            chatInput?.clearFocus()
        } catch (error: RuntimeException) {
            logChatWindowFailure("ime_clear_focus", error)
        }
    }

    private fun exitChatInputMode(updateWindow: Boolean = true) {
        if (!chatInputMode && updateWindow) return
        lifetime.invalidateInput()
        chatInputMode = false
        chatDiagnostics?.stage("ime_exit", false)
        clearInputFocus()
        if (updateWindow) {
            val root = chatRoot ?: return
            val params = chatParams ?: return
            params.flags = readModeFlags()
            runCatching { windowManager.updateViewLayout(root, params) }
            .onFailure { logChatWindowFailure("update", it) }
            petOverlayWindow?.setVisible(screenReady())
        }
    }

    private fun keepPetAboveChat(reason: String) {
        val pet = petOverlayWindow ?: return
        pet.setVisible(screenReady())
        if (!pet.bringToFront()) {
            NativeEventStore.addDeviceEvent(
                this,
                source = "system",
                eventType = "pet_overlay_bring_to_front_failed",
                appPackage = packageName,
                summary = "桌宠置顶重挂载失败：${reason.take(80)}。",
            )
        }
        updatePetConversationCue()
    }

    private fun hideKeyboard() {
        val input = chatInput ?: return
        runCatching {
            getSystemService(InputMethodManager::class.java)
                .hideSoftInputFromWindow(input.windowToken, 0)
        }
    }

    /** Read-only transport boundary. Never use this for sending or cancelling
     * messages: a lost reply must not duplicate a side effect. Callers still
     * validate their window/request identity when applying UI results. */
    private fun invokeOverlayRead(
        channel: MethodChannel,
        method: String,
        arguments: Any?,
        callback: MethodChannel.Result,
        timeoutMs: Long = 8_000L,
    ) {
        if (!lifetime.alive) return
        var completed = false
        lateinit var timeout: Runnable
        fun finish(deliver: () -> Unit) {
            mainHandler.post {
                if (completed || !lifetime.alive) return@post
                completed = true
                mainHandler.removeCallbacks(timeout)
                if (backgroundCommands !== channel) {
                    callback.error("overlay_read_channel_changed", "后台连接已更新，请重试。", null)
                } else {
                    deliver()
                }
            }
        }
        fun failure(code: String, message: String) {
            finish {
                // No request arguments, reply bodies or raw exception messages.
                val app = applicationContext
                submissionLogExecutor.execute {
                    runCatching { NativeEventStore.addDeviceEvent(app, source = "system",
                        eventType = "overlay_read_failure", appPackage = app.packageName,
                        summary = "method=$method; category=$code") }
                }
                callback.error(code, message, null)
            }
        }
        timeout = Runnable { failure("overlay_read_timeout", "后台暂未返回，请重试。") }
        mainHandler.postDelayed(timeout, timeoutMs)
        try {
            channel.invokeMethod(method, arguments, object : MethodChannel.Result {
                override fun success(result: Any?) = finish { callback.success(result) }
                override fun error(code: String, message: String?, details: Any?) =
                    finish { callback.error(code, message, details) }
                override fun notImplemented() = finish { callback.notImplemented() }
            })
        } catch (_: Exception) {
            failure("overlay_read_transport", "后台连接暂不可用，请重试。")
        }
    }

    private fun refreshOverlayMessages(opened: Boolean, attempt: Int) {
        val epoch = lifetime.windowEpoch
        if (!lifetime.matches(epoch) || !chatExpanded || chatRemovalPending || chatRoot == null) return
        val showLoading = clearChatHint == null && !chatSending && streamingGenerationJobId.isEmpty()
        if ((chatRoot?.isAttachedToWindow != true || !backgroundBrainReady) && showLoading)
            setChatStatus(HISTORY_LOADING)
        val request = historyRefresh.request(epoch,
            ready = chatRoot?.isAttachedToWindow == true && backgroundBrainReady,
            opened = opened) ?: return
        pendingReadReceipt = false
        val channel = backgroundCommands
        if (channel == null) {
            historyRefresh.finish(request)
            retryRefresh(opened, attempt)
            return
        }
        if (showLoading) setChatStatus(HISTORY_LOADING)
        // An unresponsive isolate must not leave this window permanently busy.
        mainHandler.postDelayed({
            if (isCurrentChatWindow(epoch) && historyRefresh.current(request)) {
                historyRefresh.finish(request)
                if (attempt < 8) retryRefresh(request.opened, attempt)
                else setChatStatus("暂时没能读到聊天记录。", true)
            }
        }, 8_000L)
        invokeOverlayRead(channel,
            if (request.opened) "overlayOpened" else "loadRecentMessages",
            if (request.opened) null else mapOf("limit" to OVERLAY_RECENT_LIMIT),
            object : MethodChannel.Result {
                override fun success(result: Any?) {
                    mainHandler.post {
                        if (backgroundCommands !== channel) {
                            error("overlay_read_channel_changed", "后台连接已更新，请重试。", null)
                            return@post
                        }
                        if (!isCurrentChatWindow(epoch) || !historyRefresh.current(request)) return@post

                        if (!historyRefresh.mayApply(request)) {
                            historyRefresh.finish(request)
                            refreshOverlayMessages(opened = false, attempt = 0)
                            return@post
                        }
                        val parsed = parseMessageList(result)
                        val pending = historyRefresh.finish(request)
                        if (parsed != null) {
                            applyRecentPage(parsed)
                            // The independent snapshot may already have shown a
                            // pending confirmation or failure before this read.
                            if (chatStatus?.text == HISTORY_LOADING) setChatStatus(null)
                            if (pending) refreshOverlayMessages(opened = false, attempt = 0)
                        } else {
                            retryRefresh(opened, attempt)
                        }
                    }
                }

                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                    mainHandler.post {
                        if (!isCurrentChatWindow(epoch) || !historyRefresh.current(request)) return@post
                        historyRefresh.finish(request)

                        if (attempt < 8) retryRefresh(opened, attempt)
                        else setChatStatus("暂时没能读到聊天记录。", true)
                    }
                }

                override fun notImplemented() {
                    mainHandler.post {
                        if (!isCurrentChatWindow(epoch) || !historyRefresh.current(request)) return@post
                        historyRefresh.finish(request)
                        retryRefresh(opened, attempt)
                    }
                }
            },
        )
    }

    private fun retryRefresh(opened: Boolean, attempt: Int) {
        if (!chatExpanded || attempt >= 8) return
        val epoch = lifetime.windowEpoch
        mainHandler.postDelayed(
            { if (isCurrentChatWindow(epoch)) refreshOverlayMessages(opened, attempt + 1) },
            180L + attempt * 120L,
        )
    }

    private fun loadOlderMessages() {
        val epoch = lifetime.windowEpoch
        if (!isCurrentChatWindow(epoch)) return
        if (loadedMessages.isEmpty()) return
        val anchor = loadedMessages.first().id
        val oldest = loadedMessages.first().createdAt
        val channel = backgroundCommands ?: return
        chatLoadOlder?.isEnabled = false
        setTailFollowing(false)
        invokeOverlayRead(channel,
            "loadOlderMessages",
            mapOf("beforeMs" to oldest, "limit" to OVERLAY_OLDER_PAGE_LIMIT),
            object : MethodChannel.Result {
                override fun success(result: Any?) {
                    mainHandler.post {
                        if (backgroundCommands !== channel) {
                            error("overlay_read_channel_changed", "后台连接已更新，请重试。", null)
                            return@post
                        }
                        if (!isCurrentChatWindow(epoch)) return@post

                        // A reset/reload may have replaced the conversation while this
                        // page was in flight. Never resurrect that old history.
                        if (loadedMessages.firstOrNull()?.id != anchor) {
                            chatLoadOlder?.isEnabled = true
                            return@post
                        }
                        val older = parseMessageList(result).orEmpty()
                        if (older.isNotEmpty()) {
                            val position = readingPosition()
                            val seen = loadedMessages.mapTo(mutableSetOf()) { it.id }
                            loadedMessages.addAll(0, older.filter { seen.add(it.id) })
                            historyExtended = true
                            presentMessages(position)
                        }
                        chatLoadOlder?.visibility = if (older.size >= OVERLAY_OLDER_PAGE_LIMIT) View.VISIBLE else View.GONE
                        chatLoadOlder?.isEnabled = true
                    }
                }
                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                    mainHandler.post {
                        if (!isCurrentChatWindow(epoch)) return@post

                        chatLoadOlder?.isEnabled = true
                        setChatStatus("加载更早消息失败。", true)
                    }
                }
                override fun notImplemented() {
                    mainHandler.post {
                        if (!isCurrentChatWindow(epoch)) return@post
                        chatLoadOlder?.isEnabled = true
                    }
                }
            },
        )
    }

    private fun sendFromOverlay() {
        if (chatSending || !isCurrentChatWindow(lifetime.windowEpoch)) return
        val submittedWindowEpoch = lifetime.windowEpoch
        val text = chatInput?.text?.toString()?.trim().orEmpty()
        if (text.isEmpty()) return
        if (!backgroundBrainReady) {
            pendingBrainWakeReason = "overlay_connect"
            brainWakeAttempt = 0
            if (backgroundEngine == null) startBackgroundBrain()
            signalBackgroundBrainWake()
            setChatStatus("正在连接后台大脑…")
            return
        }
        val channel = backgroundCommands ?: run {
            setChatStatus("正在连接后台大脑…")
            return
        }
        val submittedEngine = backgroundEngine ?: return
        val submission = submissions.begin(text)
        noteOverlaySubmission("start", submission.epoch)
        try {
        hideKeyboard()
        exitChatInputMode()
        noteOverlaySubmission("ime_closed", submission.epoch)
        overlaySubmitCommandPending = true
        setComposerGenerationState(sending = true)
        chatInput?.setText("")
        val optimistic = NativeChatMessage(
            id = submission.requestId,
            role = "user",
            content = text,
            reasoning = "",
            createdAt = System.currentTimeMillis(),
            proactive = false,
            proactiveIntent = "",
            proactiveDelivery = "",
        )
        historyRefresh.messagesChanged()
        streamingGenerationJobId = ""
        loadedMessages.add(optimistic)
        chatAdapter?.notifyDataSetChanged()
        followLatestMessages()
        setChatStatus("她正在想…")
        beginGenerationPolling()

        persistOverlayBeforeDispatch(submission, submittedEngine) {
        noteOverlaySubmission("dispatch", submission.epoch)
        channel.invokeMethod(
            "sendMessage",
            mapOf("text" to text, "request_id" to submission.requestId),
            object : MethodChannel.Result {
                override fun success(result: Any?) {
                    mainHandler.post {
                        if (!isCurrentSubmission(submission.epoch, submittedEngine)) return@post
                        val accepted = (result as? Map<*, *>)?.get("accepted") == true
                        submissions.finish(submission, accepted)
                        historyRefresh.messagesChanged()
                        if (accepted) {
                            clearPersistedOverlay()
                        }
                        noteOverlaySubmission(if (accepted) "accepted" else "rejected", submission.epoch)
                        if (!accepted) restoreOverlayDraft()
                        overlaySubmitCommandPending = false
                        stopGenerationPolling()
                        val stillActive = (result as? Map<*, *>)?.get("generation_active") == true
                        setComposerGenerationState(sending = stillActive)
                        if (stillActive) beginGenerationPolling()
                        if (!isCurrentChatWindow(submittedWindowEpoch)) {
                            if (chatExpanded) refreshOverlayMessages(opened = false, attempt = 0)
                            return@post
                        }
                        val map = result as? Map<*, *>
                        val messages = parseMessageList(map?.get("messages"))
                        if (messages != null) {
                            applyRecentPage(messages)
                        } else {
                            refreshOverlayMessages(opened = false, attempt = 0)
                        }
                        val ok = map?.get("ok") == true
                        val cancelled = map?.get("cancelled") == true
                        val error = map?.get("error") as? String ?: ""
                        val notice = map?.get("notice") as? String ?: ""
                        val noticeIsError = map?.get("notice_is_error") == true
                        setChatStatus(
                            when {
                                cancelled -> "已停止这轮回复。"
                                ok -> notice.takeIf { it.isNotBlank() }
                                else -> error.ifBlank { "发送失败。" }
                            },
                            (!ok && !cancelled) || noticeIsError,
                            temporary = cancelled || map?.get("temporary_hint") == true,
                        )
                    }
                }

                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                    mainHandler.post {
                        if (!isCurrentSubmission(submission.epoch, submittedEngine)) return@post
                        submissions.finish(submission, false)
                        restoreOverlayDraft()
                        noteOverlaySubmission("transport_failed", submission.epoch)
                        overlaySubmitCommandPending = false
                        stopGenerationPolling()
                        setComposerGenerationState(sending = false)
                        beginGenerationPolling()
                        if (!isCurrentChatWindow(submittedWindowEpoch)) {
                            if (chatExpanded) refreshOverlayMessages(opened = false, attempt = 0)
                            return@post
                        }
                        setChatStatus("发送失败：${errorMessage ?: errorCode}", true)
                        refreshOverlayMessages(opened = false, attempt = 0)
                    }
                }

                override fun notImplemented() {
                    mainHandler.post {
                        if (!isCurrentSubmission(submission.epoch, submittedEngine)) return@post
                        submissions.finish(submission, false)
                        restoreOverlayDraft()
                        noteOverlaySubmission("transport_failed", submission.epoch)
                        overlaySubmitCommandPending = false
                        stopGenerationPolling()
                        setComposerGenerationState(sending = false)
                        beginGenerationPolling()
                        if (!isCurrentChatWindow(submittedWindowEpoch)) {
                            if (chatExpanded) refreshOverlayMessages(opened = false, attempt = 0)
                            return@post
                        }
                        setChatStatus("她还在重新连接，请稍后再试。", true)
                        refreshOverlayMessages(opened = false, attempt = 0)
                    }
                }
            },
        )
        }
        } catch (error: Exception) {
            if (isCurrentSubmission(submission.epoch, submittedEngine)) {
                submissions.finish(submission, false)
                restoreOverlayDraft()
                overlaySubmitCommandPending = false
                stopGenerationPolling()
                setComposerGenerationState(sending = false)
                noteOverlaySubmission("submit_exception", submission.epoch, error.javaClass.simpleName)
                beginGenerationPolling()
                setChatStatus("发送未确认，草稿已保留，请稍后重试。", true)
            }
        }
    }

    private fun cancelGenerationFromOverlay() {
        if (!chatSending || overlayCancelling) return
        val channel = backgroundCommands ?: run {
            setChatStatus("后台大脑尚未连接，暂时无法停止。", true)
            return
        }
        val submittedEngine = backgroundEngine ?: return
        val commandEpoch = submissions.beginCancel()
        clearPersistedOverlay()
        mainHandler.postDelayed({
            if (isCurrentSubmission(commandEpoch, submittedEngine) && overlayCancelling) {
                submissions.finishCancel(commandEpoch)
                overlaySubmitCommandPending = false
                setComposerGenerationState(sending = true)
                setChatStatus("停止状态尚未确认，正在重新核对…", true)
                beginGenerationPolling()
            }
        }, 15_000L)
        noteOverlaySubmission("cancel", commandEpoch)
        setComposerGenerationState(sending = true, cancelling = true)
        setChatStatus("正在停止…")
        try {
        channel.invokeMethod(
            "cancelGeneration",
            mapOf("generation_job_id" to streamingGenerationJobId),
            object : MethodChannel.Result {
                override fun success(result: Any?) {
                    mainHandler.post {
                        if (!isCurrentSubmission(commandEpoch, submittedEngine)) return@post
                        submissions.finishCancel(commandEpoch)
                        overlaySubmitCommandPending = false
                        stopGenerationPolling()
                        removeStreamingMessage()
                        val map = result as? Map<*, *>
                        val active = map?.get("sending") == true
                        val error = map?.get("error") as? String ?: ""
                        setComposerGenerationState(sending = active || error.isNotBlank())
                        setChatStatus(error.takeIf { it.isNotBlank() } ?:
                            if (active) "原回复已处理，正在同步当前任务…" else "已停止这轮回复。", error.isNotBlank(),
                            temporary = !active && error.isBlank())
                        if (active || error.isNotBlank()) beginGenerationPolling()
                        refreshOverlayMessages(opened = false, attempt = 0)
                    }
                }

                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                    mainHandler.post {
                        if (!isCurrentSubmission(commandEpoch, submittedEngine)) return@post
                        submissions.finishCancel(commandEpoch)
                        overlaySubmitCommandPending = false
                        setComposerGenerationState(sending = true)
                        setChatStatus("停止失败：${errorMessage ?: errorCode}", true)
                        beginGenerationPolling()
                    }
                }

                override fun notImplemented() {
                    mainHandler.post {
                        if (!isCurrentSubmission(commandEpoch, submittedEngine)) return@post
                        submissions.finishCancel(commandEpoch)
                        overlaySubmitCommandPending = false
                        setComposerGenerationState(sending = true)
                        setChatStatus("当前后台还不支持停止，请稍后重试。", true)
                        beginGenerationPolling()
                    }
                }
            },
        )
        } catch (error: Exception) {
            if (isCurrentSubmission(commandEpoch, submittedEngine)) {
                submissions.finishCancel(commandEpoch)
                overlaySubmitCommandPending = false
                setComposerGenerationState(sending = true)
                noteOverlaySubmission("cancel_exception", commandEpoch, error.javaClass.simpleName)
                setChatStatus("停止请求未确认，请稍后重试。", true)
                beginGenerationPolling()
            }
        }
    }

    private fun setComposerGenerationState(sending: Boolean, cancelling: Boolean = false) {
        val wasSending = chatSending
        chatSending = sending
        overlayCancelling = cancelling
        overlayGenerationPhase = when {
            !sending -> "idle"
            cancelling -> "cancelling"
            !wasSending || overlayGenerationPhase in setOf("idle", "cancelling") -> "thinking"
            else -> overlayGenerationPhase
        }
        if (sending) {
            petTtsDiscoveryUntilMs = 0L
        } else if (wasSending && petOverlayWindow != null) {
            petTtsDiscoveryUntilMs = SystemClock.uptimeMillis() + PET_TTS_DISCOVERY_MS
            beginTtsPolling()
        }
        chatSend?.apply {
            text = when {
                cancelling -> "停止中"
                sending -> "停止"
                else -> "发送"
            }
            isEnabled = !cancelling
        }
        updatePetConversationCue()
    }

    // One read on open, reconnect or uncertain delivery. Only the scheduler
    // below requires evidence of work before requesting another snapshot.
    private fun beginGenerationPolling() {
        val epoch = ++generationPollEpoch
        pollGenerationState(epoch)
    }

    private fun stopGenerationPolling() {
        generationPollEpoch++
    }

    private fun pollGenerationState(epoch: Int) {
        if (epoch != generationPollEpoch || !generationVisible()) return
        val channel = backgroundCommands
        if (channel == null) {
            scheduleGenerationPoll(epoch)
            return
        }
        val request = ++generationPollRequest
        var completed = false
        mainHandler.postDelayed({
            if (!completed && request == generationPollRequest && epoch == generationPollEpoch &&
                backgroundCommands === channel && generationVisible()) {
                completed = true
                if (!overlaySubmitCommandPending) {
                    appGenerationActive = false
                    setComposerGenerationState(sending = false)
                    setChatStatus("后台状态暂时无法确认，消息不会自动重发。", true)
                } else scheduleGenerationPoll(epoch)
            }
        }, 6_000L)
        try {
        channel.invokeMethod(
            "generationSnapshot",
            null,
            object : MethodChannel.Result {
                override fun success(result: Any?) {
                    mainHandler.post {
                        if (!lifetime.alive || completed || request != generationPollRequest) return@post
                        completed = true
                        if (epoch != generationPollEpoch || backgroundCommands !== channel || !generationVisible()) {
                            return@post
                        }
                        applyGenerationSnapshot(result)
                        scheduleGenerationPoll(epoch)
                    }
                }

                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                    mainHandler.post {
                        if (!lifetime.alive || completed || request != generationPollRequest) return@post
                        completed = true
                        scheduleGenerationPoll(epoch)
                    }
                }

                override fun notImplemented() {
                    mainHandler.post {
                        if (!lifetime.alive || completed || request != generationPollRequest) return@post
                        completed = true
                        scheduleGenerationPoll(epoch)
                    }
                }
            },
        )
        } catch (error: Exception) {
            if (!completed) { completed = true; scheduleGenerationPoll(epoch) }
        }
    }

    private fun scheduleGenerationPoll(epoch: Int) {
        if (epoch != generationPollEpoch || !shouldPollGeneration()) return
        mainHandler.postDelayed({
            if (shouldPollGeneration()) pollGenerationState(epoch)
        }, GENERATION_POLL_MS)
    }

    // Historical v0.35.8 validator token: (chatSending || appGenerationActive)
    private fun shouldPollGeneration(): Boolean =
        (chatSending || overlaySubmitCommandPending || appGenerationActive) && generationVisible()

    private fun generationVisible() =
        lifetime.alive && (chatExpanded || petOverlayWindow != null)

    private fun beginTtsPolling() {
        val epoch = ++ttsPollEpoch
        pollTtsState(epoch)
    }

    private fun stopTtsPolling() {
        ttsPollEpoch++
    }

    private fun syncNativeSpeech(): Boolean {
        val native = PlaybackSessionRegistry.snapshot()
        if ((native["version"] as Long) == 0L) return false
        val phase = native["phase"] as String
        val messageId = if (phase == "idle") "" else native["message_id"] as String
        val lease = if (phase == "idle") null else native["lease"] as Long
        val request = preparingSpeech
        if (request != null) {
            val fromOverlay = backgroundTtsBridge?.ownsSpeechHost(native["host"]) == true
            if (lease == null || lease == speechBeforePreparation ||
                (fromOverlay && messageId != overlayTtsMessageId)) {
                // The previous audio or an earlier tap can still drain during lookup.
                updatePetConversationCue()
                return true
            }
            if (!fromOverlay) {
                // Another engine has taken over. Cancel only the pending lookup.
                cancelBackgroundSpeech(overlayTtsMessageId, request)
            }
        }
        applyTtsState(phase, messageId, lease)
        return true
    }

    private fun pollTtsState(epoch: Int) {
        if (epoch != ttsPollEpoch || !shouldPollTts()) return
        // Once the shared registry is active, its change notifications cover
        // playback by every engine, even without a background channel.
        if (syncNativeSpeech()) return
        if (PetConversationPolicy.appSpeechLeaseExpired(
                appTtsPhase, appTtsUpdatedAtMs, SystemClock.uptimeMillis())) {
            // The foreground controller disappeared without its final idle event.
            // Healthy long playback renews this lease every two seconds.
            appTtsPhase = "idle"
            updatePetConversationCue()
        }
        val channel = backgroundCommands
        if (channel == null) {
            scheduleTtsPoll(epoch)
            return
        }
        invokeOverlayRead(channel,
            "ttsSnapshot",
            null,
            object : MethodChannel.Result {
                override fun success(result: Any?) {
                    mainHandler.post {
                        if (backgroundCommands !== channel) {
                            error("overlay_read_channel_changed", "后台连接已更新，请重试。", null)
                            return@post
                        }
                        if (!lifetime.alive) return@post
                        if (epoch != ttsPollEpoch || !shouldPollTts()) return@post
                        if (syncNativeSpeech()) return@post
                        val map = result as? Map<*, *>
                        val phase = map?.get("phase") as? String ?: "idle"
                        val messageId = map?.get("message_id") as? String ?: ""
                        if (preparingSpeech == null) applyTtsState(phase, messageId)
                        // Even before the first claim a native idle snapshot
                        // means the registry will notify us on start.
                        if (map?.containsKey("version") == true && phase == "idle" &&
                            appTtsPhase != "playing") return@post
                        scheduleTtsPoll(epoch)
                    }
                }

                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                    mainHandler.post {
                        if (!lifetime.alive) return@post
                        scheduleTtsPoll(epoch)
                    }
                }

                override fun notImplemented() {
                    mainHandler.post {
                        if (!lifetime.alive) return@post
                        scheduleTtsPoll(epoch)
                    }
                }
            },
        )
    }

    private fun scheduleTtsPoll(epoch: Int) {
        if (epoch != ttsPollEpoch || !shouldPollTts()) return
        mainHandler.postDelayed({
            if (!lifetime.alive) return@postDelayed
            pollTtsState(epoch)
        }, TTS_POLL_MS)
    }

    private fun shouldPollTts(): Boolean = chatExpanded ||
        (petOverlayWindow != null && (
            chatSending ||
                overlayTtsPhase != "idle" ||
                appTtsPhase == "playing" ||
                SystemClock.uptimeMillis() < petTtsDiscoveryUntilMs
            ))

    private fun applyGenerationSnapshot(result: Any?) {
        val map = result as? Map<*, *> ?: return
        val wasSending = chatSending
        val sharedSending = map["sending"] == true
        // Historical v0.35.9 validator token: setComposerGenerationState(sending = sharedSending)
        val composerSending = sharedSending || overlaySubmitCommandPending
        if (!overlayCancelling && chatSending != composerSending) {
            setComposerGenerationState(sending = composerSending)
        }
        val reasoning = map["reasoning"] as? String ?: ""
        val content = map["content"] as? String ?: ""
        val phase = map["phase"] as? String ?: "thinking"
        val statusText = map["status_text"] as? String ?: ""
        overlayGenerationPhase = phase
        updatePetConversationCue()
        streamingAssistantMessageId = map["assistant_message_id"] as? String ?: ""
        streamingGenerationJobId = map["generation_job_id"] as? String ?: ""
        val visible = listOf(sharedSending, composerSending, reasoning, content, phase,
            statusText, streamingAssistantMessageId, streamingGenerationJobId, lifetime.windowEpoch)
        if (lastRenderedGeneration == visible) return
        val position = readingPosition()
        val streamingCreatedAt = loadedMessages.firstOrNull { it.id == STREAMING_MESSAGE_ID }?.createdAt
            ?: System.currentTimeMillis()
        removeStreamingMessage(notify = false)
        if (sharedSending) {
            setChatStatus(statusText.takeIf { it.isNotBlank() } ?: when (phase) {
                "answering" -> "正在回复…"
                "cancelling" -> "正在停止…"
                else -> "正在想…"
            })
            loadedMessages.add(
                NativeChatMessage(
                    id = STREAMING_MESSAGE_ID,
                    role = "assistant",
                    content = content,
                    reasoning = reasoning,
                    createdAt = streamingCreatedAt,
                    proactive = false,
                    proactiveIntent = "",
                    proactiveDelivery = "",
                ),
            )
        }
        lastRenderedGeneration = visible
        presentMessages(position)
        if (!sharedSending && (statusText.isNotBlank() || (wasSending && clearChatHint == null))) {
            setChatStatus(statusText.takeIf { it.isNotBlank() })
        }
        if (wasSending && !composerSending) refreshOverlayMessages(opened = false, attempt = 0)
    }

    private fun removeStreamingMessage(notify: Boolean = true) {
        lastRenderedGeneration = null
        val removed = loadedMessages.removeAll { it.id == STREAMING_MESSAGE_ID }
        if (removed && notify) chatAdapter?.notifyDataSetChanged()
    }

    private fun speakMessage(messageId: String) {
        val channel = backgroundCommands ?: return
        if (!lifetime.alive || (overlayTtsMessageId == messageId && overlayTtsPhase != "idle")) return
        val request = java.util.UUID.randomUUID().toString()
        speechBeforePreparation = PlaybackSessionRegistry.activeSpeech()
        applyTtsState("synthesizing", messageId, request = request)
        fun finish() {
            mainHandler.post {
                if (lifetime.alive && preparingSpeech == request) finishSpeechPreparation()
            }
        }
        try {
            channel.invokeMethod(
                "speakMessage",
                mapOf("messageId" to messageId, "request_id" to request),
                object : MethodChannel.Result {
                    override fun success(result: Any?) = finish()
                    override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) = finish()
                    override fun notImplemented() = finish()
                },
            )
        } catch (_: Exception) {
            finish()
        }
    }

    private fun finishSpeechPreparation() {
        preparingSpeech = null
        if (!syncNativeSpeech()) applyTtsState("idle", "")
    }

    private fun stopSpeech(messageId: String, lease: Long?, request: String?) {
        if (!lifetime.alive || messageId.isBlank() || messageId != overlayTtsMessageId ||
            overlayTtsPhase == "idle") return
        if (lease != null) {
            if (lease != overlayTtsLease) return
            NativeTtsEngine.shared(applicationContext).stopOverlaySpeech(lease, messageId)
            syncNativeSpeech()
            return
        }
        if (request != preparingSpeech || overlayTtsLease != null) return
        if (request == null && syncNativeSpeech()) return
        cancelBackgroundSpeech(messageId, request)
        finishSpeechPreparation()
    }

    private fun cancelBackgroundSpeech(messageId: String, request: String?) {
        runCatching {
            backgroundCommands?.invokeMethod("stopSpeech",
                mapOf("messageId" to messageId, "request_id" to request))
        }
    }

    private fun applyTtsState(
        phase: String, messageId: String, lease: Long? = null, request: String? = null,
    ) {
        if (phase == overlayTtsPhase && messageId == overlayTtsMessageId &&
            lease == overlayTtsLease && request == preparingSpeech) return
        overlayTtsPhase = phase
        overlayTtsMessageId = messageId
        overlayTtsLease = lease
        preparingSpeech = request
        chatAdapter?.notifyDataSetChanged()
        updatePetConversationCue()
    }

    private fun updatePetConversationCue() {
        val generationActive = chatSending || appGenerationActive
        val generationPhase = if (chatSending) overlayGenerationPhase else appGenerationPhase
        val authoritativePlayback = PlaybackSessionRegistry.snapshot()
        val ttsPhase = if ((authoritativePlayback["version"] as? Long ?: 0L) > 0L) {
            authoritativePlayback["phase"] as? String ?: "idle"
        } else when {
            overlayTtsPhase == "playing" -> overlayTtsPhase
            appTtsPhase == "playing" -> appTtsPhase
            overlayTtsPhase == "synthesizing" -> overlayTtsPhase
            else -> appTtsPhase
        }
        val cue = PetConversationPolicy.cueFor(
            generationActive = generationActive,
            generationPhase = generationPhase,
            ttsPhase = ttsPhase,
        )
        petOverlayWindow?.apply {
            setConversationCue(cue)
            // Synthesis intentionally has no TALKING action; it also pauses
            // autonomous flourishes so the pet remains visually quiet until
            // real playback begins.
            setAutonomySuppressed(
                chatExpanded || generationActive || ttsPhase != "idle",
            )
        }
    }

    private fun beginPetAutonomyPolling() {
        if (!lifetime.alive || petOverlayWindow == null || !backgroundBrainReady) return
        val epoch = ++petAutonomyPollEpoch
        pollPetAutonomy(epoch)
    }

    private fun stopPetAutonomyPolling() {
        petAutonomyPollEpoch++
        petOverlayWindow?.setAutonomySnapshot(null)
    }

    private fun pollPetAutonomy(epoch: Int) {
        if (epoch != petAutonomyPollEpoch || !shouldPollPetAutonomy()) return
        val channel = backgroundCommands ?: return schedulePetAutonomyPoll(epoch)
        invokeOverlayRead(channel,
            "petAutonomySnapshot",
            null,
            object : MethodChannel.Result {
                override fun success(result: Any?) {
                    mainHandler.post {
                        if (backgroundCommands !== channel) {
                            error("overlay_read_channel_changed", "后台连接已更新，请重试。", null)
                            return@post
                        }
                        if (!lifetime.alive) return@post
                        if (epoch != petAutonomyPollEpoch || !shouldPollPetAutonomy()) return@post
                        petOverlayWindow?.setAutonomySnapshot(result)
                        schedulePetAutonomyPoll(epoch)
                    }
                }

                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                    mainHandler.post {
                        if (!lifetime.alive) return@post
                        schedulePetAutonomyPoll(epoch)
                    }
                }

                override fun notImplemented() {
                    mainHandler.post {
                        if (!lifetime.alive) return@post
                        schedulePetAutonomyPoll(epoch)
                    }
                }
            },
        )
    }

    private fun schedulePetAutonomyPoll(epoch: Int) {
        if (epoch != petAutonomyPollEpoch || !shouldPollPetAutonomy()) return
        mainHandler.postDelayed({
            if (!lifetime.alive) return@postDelayed
            pollPetAutonomy(epoch)
        }, PET_AUTONOMY_POLL_MS)
    }

    private fun shouldPollPetAutonomy(): Boolean =
        lifetime.alive && petOverlayWindow != null && backgroundBrainReady

    private fun openFullApp(openChat: Boolean = false) {
        // Do not collapse/rebuild WindowManager immediately before launching the
        // Activity. v0.30.2 could race the overlay self-heal with startActivity(),
        // making the visible “打开” tap appear to do nothing on HyperOS.
        val launchIntent = Intent(this, MainActivity::class.java).apply {
            putExtra(MainActivity.EXTRA_OPEN_CHAT, openChat)
            addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP,
            )
        }
        runCatching { startActivity(launchIntent) }
            .onSuccess {
                NativeEventStore.addDeviceEvent(
                    this,
                    source = "system",
                    eventType = "overlay_open_full_app_requested",
                    appPackage = packageName,
                    summary = "用户从悬浮聊天请求打开完整 App。",
                )
                // MainActivity.onResume() owns the actual collapse. If Android
                // rejects/delays the Activity launch, leave the chat usable so the
                // user can retry instead of destroying the only working surface.
            }
            .onFailure { error ->
                setChatStatus("打开 App 失败：${error.message ?: error.javaClass.simpleName}", true)
                NativeEventStore.addDeviceEvent(
                    this,
                    source = "system",
                    eventType = "overlay_open_full_app_failed",
                    appPackage = packageName,
                    summary = "${error.javaClass.simpleName}: ${error.message ?: "unknown"}",
                )
            }
    }

    private var clearChatHint: Runnable? = null

    private fun setChatStatus(text: String?, error: Boolean = false, temporary: Boolean = false) {
        clearChatHint?.let { mainHandler.removeCallbacks(it) }
        clearChatHint = null
        if (temporary && !text.isNullOrBlank()) {
            val view = chatStatus
            val task = Runnable { if (chatStatus === view) setChatStatus(null) }
            clearChatHint = task
            mainHandler.postDelayed(task, 4_000L)
        }
        chatStatus?.apply {
            if (text.isNullOrBlank()) {
                clearAnimation()
                visibility = View.GONE
                this.text = ""
            } else {
                visibility = View.VISIBLE
                this.text = text
                setTextColor(if (error) Color.rgb(255, 135, 145) else Color.rgb(192, 180, 212))
                if (error) {
                    clearAnimation()
                } else if (animation == null) {
                    startAnimation(AlphaAnimation(0.52f, 1f).apply {
                        duration = 900L
                        repeatMode = Animation.REVERSE
                        repeatCount = Animation.INFINITE
                    })
                }
            }
        }
    }

    private fun setTailFollowing(follow: Boolean) {
        followChatTail = follow
        chatLatest?.visibility = if (follow) View.GONE else View.VISIBLE
        if (follow) acknowledgeOverlayTail()
    }

    private fun followLatestMessages() {
        readingGesture = false
        setTailFollowing(true)
        scrollChatToBottom()
    }

    private fun readingPosition(): Pair<String, Int>? {
        if (followChatTail || readingGesture) return null
        val list = chatList ?: return null
        val row = loadedMessages.getOrNull(list.firstVisiblePosition) ?: return null
        val top = list.getChildAt(0)?.top ?: return null
        return row.id to (top - list.paddingTop)
    }

    private fun presentMessages(position: Pair<String, Int>?) {
        chatAdapter?.notifyDataSetChanged()
        if (followChatTail) {
            scrollChatToBottom()
        } else if (position != null) {
            val index = loadedMessages.indexOfFirst { it.id == position.first }
            if (index >= 0) chatList?.setSelectionFromTop(index, position.second)
        }
    }

    private fun applyRecentPage(rows: List<NativeChatMessage>) {
        val position = readingPosition()
        val optimistic = submissions.activeRequestId?.let { id ->
            loadedMessages.firstOrNull { it.id == id && it.role == "user" }
        }
        // An overlapping full page replaces the authoritative tail. A short
        // or unrelated page may follow a reset and must not inherit old rows.
        val overlap = if ((historyExtended || !followChatTail) && rows.size >= OVERLAY_RECENT_LIMIT)
            loadedMessages.indexOfFirst { it.id == rows.first().id } else -1
        val merged = if (overlap > 0) loadedMessages.take(overlap).toMutableList() else mutableListOf<NativeChatMessage>()
        historyExtended = merged.isNotEmpty()
        if (!historyExtended) {
            chatLoadOlder?.visibility = if (rows.size >= OVERLAY_RECENT_LIMIT) View.VISIBLE else View.GONE
        }
        merged.addAll(rows)
        if (optimistic != null && merged.none { it.id == optimistic.id }) merged.add(optimistic)
        // Progress may have arrived before the first page. Keep that one
        // placeholder unless the corresponding durable answer is already here.
        val live = loadedMessages.lastOrNull()?.takeIf {
            it.id == STREAMING_MESSAGE_ID && lastRenderedGeneration != null && chatSending &&
                rows.isNotEmpty() && rows.none { row -> row.id == streamingAssistantMessageId }
        }
        if (live != null) merged.add(live) else lastRenderedGeneration = null
        loadedMessages = merged
        pendingReadReceipt = rows.isNotEmpty()
        presentMessages(position)
    }

    private fun scrollChatToBottom() {
        val list = chatList ?: return
        val epoch = lifetime.windowEpoch
        if (loadedMessages.isNotEmpty()) list.post {
            if (followChatTail && isCurrentChatWindow(epoch) && chatList === list && loadedMessages.isNotEmpty())
                list.setSelection(loadedMessages.lastIndex)
        }
    }

    private fun parseMessageList(raw: Any?): List<NativeChatMessage>? {
        val list = raw as? List<*> ?: return null
        return list.mapNotNull { item ->
            val map = item as? Map<*, *> ?: return@mapNotNull null
            val id = map["id"] as? String ?: return@mapNotNull null
            val role = map["role"] as? String ?: return@mapNotNull null
            val attachments = (map["attachments"] as? List<*>)
                ?.mapNotNull attachmentLoop@{ rawAttachment ->
                    val attachment = rawAttachment as? Map<*, *> ?: return@attachmentLoop null
                    val path = attachment["thumbnail_path"] as? String ?: return@attachmentLoop null
                    if (path.isBlank()) return@attachmentLoop null
                    NativeAttachment(
                        id = attachment["id"] as? String ?: path,
                        kind = attachment["kind"] as? String ?: "",
                        thumbnailPath = path,
                        width = (attachment["width"] as? Number)?.toInt() ?: 0,
                        height = (attachment["height"] as? Number)?.toInt() ?: 0,
                    )
                }.orEmpty()
            NativeChatMessage(
                id = id,
                role = role,
                content = map["content"] as? String ?: "",
                reasoning = map["reasoning_content"] as? String ?: "",
                reasoningTranslation = map["reasoning_translation"] as? String ?: "",
                reasoningTranslationOffer = map["reasoning_translation_offer"] == true,
                toolActivities = (map["tool_activities"] as? List<*>)
                    ?.filterIsInstance<String>() ?: emptyList(),
                createdAt = (map["created_at"] as? Number)?.toLong() ?: 0L,
                proactive = when (val value = map["is_proactive"]) {
                    is Boolean -> value
                    is Number -> value.toInt() == 1
                    else -> false
                },
                proactiveIntent = map["proactive_intent"] as? String ?: "",
                proactiveDelivery = map["proactive_delivery"] as? String ?: "",
                attachments = attachments,
            )
        }
    }

    private fun attachDrag(view: View) {
        var startX = 0
        var startY = 0
        var downX = 0f
        var downY = 0f
        var moved = false
        var doubleTapCandidate = false
        view.setOnTouchListener { _, event ->
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    CompanionRuntimeState.noteOverlayTouch("down")
                    closeBubbleOptions()
                    startX = bubbleParams.x
                    startY = bubbleParams.y
                    downX = event.rawX
                    downY = event.rawY
                    moved = false
                    val now = SystemClock.uptimeMillis()
                    doubleTapCandidate = bubbleLastTapAtMs > 0L &&
                        now - bubbleLastTapAtMs <= ViewConfiguration.getDoubleTapTimeout() &&
                        hypot(
                            event.rawX - bubbleLastTapRawX,
                            event.rawY - bubbleLastTapRawY,
                        ) <= dp(BUBBLE_DOUBLE_TAP_SLOP_DP)
                    if (doubleTapCandidate) {
                        pendingBubbleSingleTap?.let(mainHandler::removeCallbacks)
                        pendingBubbleSingleTap = null
                    }
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    CompanionRuntimeState.noteOverlayTouch("move")
                    val dx = (event.rawX - downX).toInt()
                    val dy = (event.rawY - downY).toInt()
                    if (abs(dx) > dp(4) || abs(dy) > dp(4)) {
                        moved = true
                        doubleTapCandidate = false
                        bubbleLastTapAtMs = 0L
                        pendingBubbleSingleTap?.let(mainHandler::removeCallbacks)
                        pendingBubbleSingleTap = null
                        setBubbleRetracted(false)
                    }
                    bubbleParams.x = startX + dx
                    bubbleParams.y = startY + dy
                    updateBubbleLayout(view)
                    true
                }
                MotionEvent.ACTION_UP -> {
                    CompanionRuntimeState.noteOverlayTouch("up")
                    if (moved) {
                        snapBubbleToSafeEdge()
                        persistBubblePosition()
                        updateBubbleLayout(view)
                    } else if (doubleTapCandidate) {
                        bubbleLastTapAtMs = 0L
                        doubleTapCandidate = false
                        showBubbleOptions()
                    } else {
                        scheduleBubbleSingleTap(event.rawX, event.rawY)
                    }
                    moved = false
                    true
                }
                MotionEvent.ACTION_CANCEL -> {
                    CompanionRuntimeState.noteOverlayTouch("cancel")
                    moved = false
                    doubleTapCandidate = false
                    clampBubbleToSafeArea()
                    persistBubblePosition()
                    updateBubbleLayout(view)
                    true
                }
                else -> false
            }
        }
    }

    private fun scheduleBubbleSingleTap(rawX: Float, rawY: Float) {
        val now = SystemClock.uptimeMillis()
        bubbleLastTapAtMs = now
        bubbleLastTapRawX = rawX
        bubbleLastTapRawY = rawY
        val task = Runnable {
            if (bubbleLastTapAtMs != now) return@Runnable
            bubbleLastTapAtMs = 0L
            if (isBubbleRetracted()) {
                expandBubbleFromLeft()
            } else {
                showChatOverlay("bubble_tap")
            }
        }
        pendingBubbleSingleTap = task
        mainHandler.postDelayed(task, ViewConfiguration.getDoubleTapTimeout().toLong())
    }

    private fun showBubbleOptions() {
        if (bubbleOptionsRoot != null) {
            closeBubbleOptions()
            return
        }
        val content = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(8), dp(8), dp(8), dp(8))
            addView(bubbleMenuHeader("悬浮球选项") { closeBubbleOptions() })
            addView(bubbleOptionButton("打开聊天") {
                closeBubbleOptions()
                showChatOverlay("bubble_double_tap_menu")
            })
            addView(bubbleOptionButton("切换为桌宠") {
                closeBubbleOptions()
                switchEntryMode(ENTRY_MODE_PET, "bubble_double_tap_menu")
            })
            addView(bubbleOptionButton("缩进左侧") {
                closeBubbleOptions()
                retractBubbleToLeft()
            })
        }
        val panel = ScrollView(this).apply {
            isFillViewport = false
            clipToOutline = true
            clipChildren = true
            background = CompanionNativeStyle.panel(this)
            elevation = dp(10).toFloat()
            addView(
                content,
                FrameLayout.LayoutParams(
                    FrameLayout.LayoutParams.MATCH_PARENT,
                    FrameLayout.LayoutParams.WRAP_CONTENT,
                ),
            )
        }
        val layout = WindowManager.LayoutParams(
            dp(BUBBLE_MENU_DP),
            dp(BUBBLE_MENU_DP),
            overlayWindowType(),
            bubbleModeFlags(),
            PixelFormat.TRANSLUCENT,
        ).apply { gravity = Gravity.TOP or Gravity.START }
        bubbleOptionsRoot = panel
        bubbleOptionsParams = layout
        repositionBubbleOptions()
        runCatching { windowManager.addView(panel, layout) }.onFailure {
            bubbleOptionsRoot = null
            bubbleOptionsParams = null
        }
    }

    private fun bubbleMenuHeader(title: String, action: () -> Unit): LinearLayout =
        LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            addView(TextView(this@OverlayBubbleService).apply {
                text = title
                textSize = 13f
                gravity = Gravity.CENTER
                setTextColor(Color.WHITE)
            }, LinearLayout.LayoutParams(0, dp(34), 1f))
            addView(TextView(this@OverlayBubbleService).apply {
                text = "×"
                textSize = 19f
                gravity = Gravity.CENTER
                setTextColor(Color.WHITE)
                background = rounded(Color.rgb(69, 59, 88), 999f)
                setOnClickListener { action() }
            }, LinearLayout.LayoutParams(dp(30), dp(30)))
        }

    private fun bubbleOptionButton(label: String, action: () -> Unit): Button = Button(this).apply {
        CompanionNativeStyle.button(this, compact = true)
        text = label
        textSize = 11f
        isAllCaps = false
        minWidth = 0
        minHeight = 0
        setPadding(dp(4), 0, dp(4), 0)
        setOnClickListener { action() }
        layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, dp(42))
    }

    private fun repositionBubbleOptions() {
        val panel = bubbleOptionsRoot ?: return
        val menu = bubbleOptionsParams ?: return
        val safe = bubbleSafeArea()
        menu.x = if (bubbleParams.x + bubbleParams.width + menu.width <= safe.right) {
            (bubbleParams.x + bubbleParams.width).coerceAtLeast(safe.left)
        } else {
            (bubbleParams.x - menu.width).coerceAtLeast(safe.left)
        }
        menu.x = menu.x.coerceIn(safe.left, (safe.right - menu.width).coerceAtLeast(safe.left))
        menu.y = bubbleParams.y.coerceIn(
            safe.top,
            (safe.bottom - menu.height).coerceAtLeast(safe.top),
        )
        if (panel.isAttachedToWindow) runCatching { windowManager.updateViewLayout(panel, menu) }
    }

    private fun closeBubbleOptions() {
        bubbleOptionsRoot?.let { runCatching { windowManager.removeViewImmediate(it) } }
        bubbleOptionsRoot = null
        bubbleOptionsParams = null
    }

    private fun retractBubbleToLeft() {
        setBubbleRetracted(true)
        clampBubbleToSafeArea()
        persistBubblePosition()
        bubbleRoot?.let(::updateBubbleLayout)
    }

    private fun expandBubbleFromLeft() {
        setBubbleRetracted(false)
        val safe = bubbleSafeArea()
        bubbleParams.x = safe.left
        clampBubbleToSafeArea()
        persistBubblePosition()
        bubbleRoot?.let(::updateBubbleLayout)
    }

    private fun setBubbleRetracted(value: Boolean) {
        getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putBoolean(KEY_BUBBLE_RETRACTED, value)
            .apply()
    }

    private fun isBubbleRetracted(): Boolean =
        getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getBoolean(KEY_BUBBLE_RETRACTED, false)

    private fun persistBubblePosition() {
        petOverlayWindow?.let {
            it.persistCurrentPosition()
            return
        }
        val safe = bubbleSafeArea()
        val position = OverlayBubblePosition.capture(bubbleParams.x, bubbleParams.y,
            safe.left, safe.top, safe.right, safe.bottom, bubbleParams.width, bubbleParams.height,
            isBubbleRetracted())
        getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putInt("bubble_dock_edge_v366", position.edge)
            .putFloat("bubble_x_fraction_v366", position.xFraction)
            .putFloat("bubble_y_fraction_v366", position.yFraction)
            .putInt(KEY_X, bubbleParams.x)
            .putInt(KEY_Y, bubbleParams.y)
            .apply()
    }

    private fun restoreNormalizedBubblePosition() {
        val prefs = getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        if (!prefs.contains("bubble_y_fraction_v366")) return
        val safe = bubbleSafeArea()
        val position = OverlayBubblePosition(prefs.getInt("bubble_dock_edge_v366", 0),
            prefs.getFloat("bubble_x_fraction_v366", 0f),
            prefs.getFloat("bubble_y_fraction_v366", 0f))
        val (x, y) = position.place(safe.left, safe.top, safe.right, safe.bottom,
            bubbleParams.width, bubbleParams.height)
        bubbleParams.x = x
        bubbleParams.y = y
    }

    private data class BubbleSafeArea(
        val left: Int,
        val top: Int,
        val right: Int,
        val bottom: Int,
    ) {
        val width: Int get() = (right - left).coerceAtLeast(0)
        val height: Int get() = (bottom - top).coerceAtLeast(0)
    }

    private fun bubbleSafeArea(): BubbleSafeArea {
        val margin = dp(BUBBLE_SAFE_MARGIN_DP)
        if (Build.VERSION.SDK_INT >= 30) {
            val metrics = windowManager.currentWindowMetrics
            val bounds = metrics.bounds
            val insets = metrics.windowInsets.getInsetsIgnoringVisibility(
                WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout(),
            )
            val left = bounds.left + insets.left + margin
            val top = bounds.top + insets.top + margin
            val right = (bounds.right - insets.right - margin).coerceAtLeast(left)
            val bottom = (bounds.bottom - insets.bottom - margin).coerceAtLeast(top)
            return BubbleSafeArea(left, top, right, bottom)
        }
        @Suppress("DEPRECATION")
        val width = resources.displayMetrics.widthPixels
        @Suppress("DEPRECATION")
        val height = resources.displayMetrics.heightPixels
        @Suppress("DEPRECATION")
        val insets = bubbleRoot?.rootWindowInsets
        @Suppress("DEPRECATION")
        val left = margin + (insets?.stableInsetLeft ?: 0)
        @Suppress("DEPRECATION")
        val top = margin + (insets?.stableInsetTop ?: 0)
        @Suppress("DEPRECATION")
        val right = width - margin - (insets?.stableInsetRight ?: 0)
        @Suppress("DEPRECATION")
        val bottom = height - margin - (insets?.stableInsetBottom ?: 0)
        return BubbleSafeArea(left, top, right.coerceAtLeast(left), bottom.coerceAtLeast(top))
    }

    private fun clampBubbleToSafeArea(): Boolean {
        val safe = bubbleSafeArea()
        val width = bubbleParams.width.coerceAtLeast(1)
        val height = bubbleParams.height.coerceAtLeast(1)
        val maxX = (safe.right - width).coerceAtLeast(safe.left)
        val maxY = (safe.bottom - height).coerceAtLeast(safe.top)
        val oldX = bubbleParams.x
        val oldY = bubbleParams.y
        bubbleParams.x = if (isBubbleRetracted()) retractedBubbleX(width) else
            bubbleParams.x.coerceIn(safe.left, maxX)
        bubbleParams.y = bubbleParams.y.coerceIn(safe.top, maxY)
        return oldX != bubbleParams.x || oldY != bubbleParams.y
    }

    private fun isBubblePositionSafe(): Boolean {
        if (!::bubbleParams.isInitialized) return false
        val safe = bubbleSafeArea()
        val maxX = (safe.right - bubbleParams.width.coerceAtLeast(1)).coerceAtLeast(safe.left)
        val maxY = (safe.bottom - bubbleParams.height.coerceAtLeast(1)).coerceAtLeast(safe.top)
        val xSafe = if (isBubbleRetracted()) {
            bubbleParams.x == retractedBubbleX(bubbleParams.width.coerceAtLeast(1))
        } else {
            bubbleParams.x in safe.left..maxX
        }
        return xSafe && bubbleParams.y in safe.top..maxY
    }

    private fun snapBubbleToSafeEdge() {
        setBubbleRetracted(false)
        val safe = bubbleSafeArea()
        val width = bubbleParams.width.coerceAtLeast(1)
        val maxX = (safe.right - width).coerceAtLeast(safe.left)
        val midpoint = safe.left + safe.width / 2
        bubbleParams.x = if (bubbleParams.x + width / 2 < midpoint) safe.left else maxX
        clampBubbleToSafeArea()
    }

    private fun retractedBubbleX(width: Int): Int {
        val physicalLeft = if (Build.VERSION.SDK_INT >= 30) {
            windowManager.currentWindowMetrics.bounds.left
        } else {
            0
        }
        return physicalLeft - (width - dp(BUBBLE_RETRACTED_VISIBLE_DP)).coerceAtLeast(0)
    }

    private fun bubbleModeFlags(): Int =
        WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
            WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
            WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS

    private fun handleSystemCoverEntered(reason: String, detachBubble: Boolean) {
        if (!lifetime.alive || !Settings.canDrawOverlays(this)) return

        // A new enter after exit_pending invalidates every callback belonging to
        // the earlier session. Repeated Accessibility events while the same
        // picker remains on top stay in the same session and do no extra work.
        val alreadyCovered = CompanionRuntimeState.isOverlaySystemCoverActive()
        var detached = false
        if (detachBubble && bubbleRoot != null && !chatExpanded) {
            detached = retireBubbleForSystemCover()
        }
        val sessionId = CompanionRuntimeState.noteOverlayCoverEntered(reason, detached)
        if (!alreadyCovered) {
            NativeEventStore.addDeviceEvent(
                this,
                source = "system",
                eventType = "overlay_system_cover_entered",
                appPackage = packageName,
                summary = "检测到系统安全页面，已隔离旧悬浮输入通道。",
                metadata = mapOf(
                    "session" to sessionId,
                    "detached" to detached,
                ),
            )
        }
    }

    private fun retireBubbleForSystemCover(): Boolean {
        val bubble = bubbleRoot ?: return false
        closeBubbleOptions()
        coverWindowMutationInProgress = true
        // Hide first, then retain ownership until WindowManager confirms the
        // removal. Dropping the reference on failure lets recovery add another
        // pet window over the orphaned old surface on system file pickers.
        petOverlayWindow?.setVisible(false) ?: run { bubble.visibility = View.GONE }
        val removed = removeOwnedEntryWindow(bubble)
        if (removed) {
            petOverlayWindow?.release(removeRoot = false)
            petOverlayWindow = null
            bubbleRoot = null
            badge = null
        }
        coverWindowMutationInProgress = false
        CompanionRuntimeState.setOverlayVisible(false)
        updateOverlayTouchHealth()
        return removed
    }

    private fun removeOwnedEntryWindow(view: View): Boolean = runCatching {
        val pet = petOverlayWindow
        if (pet?.root === view) return pet.removeRootWindow(view)
        windowManager.removeViewImmediate(view)
        true
    }.getOrElse {
        // An already detached View with no parent cannot still be a registered
        // WindowManager root. An attached/parented View remains owned for retry.
        !view.isAttachedToWindow && view.parent == null
    }

    private fun handleSystemCoverExited(reason: String) {
        if (!lifetime.alive || !Settings.canDrawOverlays(this)) return
        val sessionId = CompanionRuntimeState.currentOverlayCoverSessionId()
        if (sessionId <= 0 ||
            (!CompanionRuntimeState.isOverlaySystemCoverActive() &&
                !CompanionRuntimeState.overlayInputSuspect)
        ) return

        CompanionRuntimeState.noteOverlayCoverExited(reason, sessionId)
        scheduleCoverRecovery(
            sessionId = sessionId,
            attempt = 1,
            reason = reason,
            delayMs = COVER_EXIT_STABLE_DELAY_MS,
        )
    }

    private fun scheduleCoverRecovery(
        sessionId: Int,
        attempt: Int,
        reason: String,
        delayMs: Long,
    ) {
        if (sessionId <= 0 || attempt > COVER_RECOVERY_MAX_ATTEMPTS) return
        if (!CompanionRuntimeState.overlayInputSuspect ||
            CompanionRuntimeState.overlayCoverState == "settled" ||
            CompanionRuntimeState.overlayCoverState == "failed"
        ) return
        if (inputRecoveryInProgress) {
            mainHandler.postDelayed({
                if (!lifetime.alive) return@postDelayed
                scheduleCoverRecovery(sessionId, attempt, reason, delayMs)
            }, INPUT_RECOVERY_SETTLE_MS + 100L)
            return
        }
        if (inputRecoveryScheduled && scheduledRecoverySessionId == sessionId) return

        inputRecoveryScheduled = true
        scheduledRecoverySessionId = sessionId
        scheduledRecoveryAttempt = attempt
        CompanionRuntimeState.noteOverlayCoverRecoveryScheduled(sessionId, attempt, reason)
        mainHandler.postDelayed({
            if (!lifetime.alive) return@postDelayed
            if (scheduledRecoverySessionId == sessionId && scheduledRecoveryAttempt == attempt) {
                inputRecoveryScheduled = false
            }
            if (sessionId != CompanionRuntimeState.currentOverlayCoverSessionId()) {
                return@postDelayed
            }
            if (!CompanionRuntimeState.overlayInputSuspect ||
                CompanionRuntimeState.overlayCoverState == "settled" ||
                CompanionRuntimeState.overlayCoverState == "failed"
            ) return@postDelayed
            if (CompanionRuntimeState.isOverlaySystemCoverActive()) {
                // Never re-add an overlay beneath a still-active system picker.
                return@postDelayed
            }
            if (!lifetime.alive || !Settings.canDrawOverlays(this)) {
                CompanionRuntimeState.noteOverlayCoverRecoveryFailed(
                    sessionId,
                    attempt,
                    "service_or_permission_unavailable",
                )
                return@postDelayed
            }

            if (chatExpanded || !screenReady()) {
                // Sleeping/locked time is not a failed input rebind attempt.
                // Defer without consuming the three real recovery attempts;
                // ACTION_USER_PRESENT or the bounded suspect watchdog resumes it.
                CompanionRuntimeState.noteOverlayCoverRecoveryDeferred(
                    sessionId,
                    "device_not_ready",
                )
                return@postDelayed
            }

            inputRecoveryInProgress = true
            CompanionRuntimeState.setOverlayRecoveryInProgress(true)
            ensureOverlayHealth(
                "bounded_cover_recovery:${reason.take(90)}:attempt_$attempt",
                rebuildInputChannel = true,
            )
            // WindowManager.addView() returns before isAttachedToWindow becomes
            // reliable on some HyperOS builds. The old code sampled attachment
            // synchronously and therefore treated a healthy replacement as
            // failed, rebuilding it up to three times per picker visit. Verify
            // only after one settle window; keep recoveryInProgress true so no
            // watchdog/Activity callback can start a competing rebuild.
            mainHandler.postDelayed({
                if (!lifetime.alive) return@postDelayed
                if (sessionId != CompanionRuntimeState.currentOverlayCoverSessionId()) {
                    inputRecoveryInProgress = false
                    CompanionRuntimeState.setOverlayRecoveryInProgress(false)
                    return@postDelayed
                }
                updateOverlayTouchHealth()
                val healthy = bubbleRoot?.isAttachedToWindow == true &&
                    CompanionRuntimeState.overlayBubbleTouchable
                CompanionRuntimeState.noteOverlayCoverRecoveryResult(
                    sessionId = sessionId,
                    attempt = attempt,
                    success = healthy,
                    reason = reason,
                )
                if (!healthy) {
                    scheduleCoverRecoveryRetry(sessionId, attempt, reason, "reattach_not_healthy")
                } else {
                    NativeEventStore.addDeviceEvent(
                        this,
                        source = "system",
                        eventType = "overlay_system_cover_recovered",
                        appPackage = packageName,
                        summary = "系统页面退出后，悬浮输入通道已重新建立。",
                        metadata = mapOf("session" to sessionId, "attempt" to attempt),
                    )
                }
                inputRecoveryInProgress = false
                CompanionRuntimeState.setOverlayRecoveryInProgress(false)
            }, INPUT_RECOVERY_SETTLE_MS)
        }, delayMs)
    }

    private fun scheduleCoverRecoveryRetry(
        sessionId: Int,
        completedAttempt: Int,
        reason: String,
        failure: String,
    ) {
        val nextAttempt = completedAttempt + 1
        if (nextAttempt > COVER_RECOVERY_MAX_ATTEMPTS) {
            CompanionRuntimeState.noteOverlayCoverRecoveryFailed(
                sessionId,
                completedAttempt,
                failure,
            )
            return
        }
        val retryDelay = COVER_RECOVERY_RETRY_DELAYS_MS[nextAttempt - 2]
        mainHandler.postDelayed({
            if (!lifetime.alive) return@postDelayed
            scheduleCoverRecovery(sessionId, nextAttempt, "$reason:$failure", retryDelay)
        }, INPUT_RECOVERY_SETTLE_MS + 100L)
    }

    private fun updateOverlayTouchHealth() {
        val bubble = bubbleRoot
        val paramsTouchable = ::bubbleParams.isInitialized &&
            bubbleParams.flags and WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE == 0
        CompanionRuntimeState.setOverlayTouchHealth(
            bubbleAttached = bubble?.isAttachedToWindow == true,
            bubbleTouchable = bubble?.isAttachedToWindow == true && paramsTouchable && bubble.isEnabled,
            positionSafe = petOverlayWindow?.isPositionSafeForHealth() ?: isBubblePositionSafe(),
            chatWindowAttached = chatRoot?.isAttachedToWindow == true,
        )
    }

    private fun ensureOverlayHealth(reason: String, rebuildInputChannel: Boolean = false) {
        if (!lifetime.alive || !Settings.canDrawOverlays(this)) return
        if (!screenReady()) {
            hideEntryForScreen()
            return
        }
        if (chatExpanded) {
            if (!ownsChatRoot(chatRoot) &&
                chatHealthRecoveryAttempts < 3) {
                chatHealthRecoveryAttempts++
                val draft = chatInput?.text?.toString().orEmpty()
                logChatWindowFailure("detached_recovery_$chatHealthRecoveryAttempts")
                if (removeChatWindow()) {
                    showChatOverlay("detached_recovery")
                    chatInput?.setText(draft)
                    chatInput?.setSelection(draft.length)
                }
            }
            updateOverlayTouchHealth()
            return
        }

        // A hidden TYPE_APPLICATION_OVERLAY chat window is unnecessary and on
        // some OEM builds can leave a stale input region. Remove it completely
        // whenever the UI is collapsed.
        if (chatRoot != null && !removeChatWindow()) return

        var repaired = false
        var bubble = bubbleRoot
        if (bubble == null || !bubble.isAttachedToWindow || rebuildInputChannel) {
            if (bubble != null && !removeOwnedEntryWindow(bubble)) {
                // Keep the hidden original as the single owner. The bounded
                // recovery retries removal instead of stacking a new surface.
                bubble.visibility = View.GONE
                updateOverlayTouchHealth()
                return
            }
            petOverlayWindow?.release(removeRoot = false)
            petOverlayWindow = null
            bubbleRoot = null
            repaired = createBubble()
            bubble = bubbleRoot
        } else {
            val attachedBubble = requireNotNull(bubble)
            val expectedFlags = bubbleModeFlags()
            var layoutUpdateRequired = false
            if (petOverlayWindow == null && bubbleParams.flags != expectedFlags) {
                bubbleParams.flags = expectedFlags
                repaired = true
                layoutUpdateRequired = true
            }
            val petHost = petOverlayWindow
            if (petHost != null) {
                // PetOverlayWindow and the legacy bubble share bubbleParams.
                // Applying the bubble safe-area clamp here periodically moved a
                // docked pet inward while leaving its dockedEdge state intact.
                if (petHost.reconcileHealthPosition()) repaired = true
            } else if (clampBubbleToSafeArea()) {
                persistBubblePosition()
                repaired = true
            }
            attachedBubble.isEnabled = true
            val visible = screenReady()
            petOverlayWindow?.setVisible(visible) ?: run {
                attachedBubble.visibility = if (visible) View.VISIBLE else View.GONE
            }
            CompanionRuntimeState.setOverlayVisible(visible)
            // Avoid periodic no-op relayouts for the pet. Some OEM WindowManager
            // implementations re-resolve negative overscan coordinates on each
            // relayout even when x/y did not change.
            if (petHost == null || layoutUpdateRequired) {
                runCatching { windowManager.updateViewLayout(attachedBubble, bubbleParams) }
                    .onFailure { repaired = true }
            }
        }

        if (repaired) {
            CompanionRuntimeState.noteOverlaySelfHeal(reason)
            NativeEventStore.addDeviceEvent(
                this,
                source = "system",
                eventType = "overlay_touch_self_healed",
                appPackage = packageName,
                summary = "悬浮入口输入通道/位置已自动恢复：${reason.take(120)}",
            )
        }
        updateOverlayTouchHealth()
    }

    private fun updateBubbleLayout(view: View) {
        val changed = clampBubbleToSafeArea()
        if (changed) persistBubblePosition()
        runCatching { windowManager.updateViewLayout(view, bubbleParams) }
            .onSuccess { updateOverlayTouchHealth() }
            .onFailure { error ->
                updateOverlayTouchHealth()
                NativeEventStore.addDeviceEvent(
                    this,
                    source = "system",
                    eventType = "overlay_window_update_failed",
                    appPackage = packageName,
                    summary = "${error.javaClass.simpleName}: ${error.message ?: "unknown"}",
                )
                if (checkOverlayPermission()) {
                    mainHandler.postDelayed(
                        { ensureOverlayHealth("update_failed", rebuildInputChannel = true) },
                        250L,
                    )
                }
            }
    }

    private fun updateChatLayoutForScreen() {
        val root = chatRoot ?: return
        val params = chatParams ?: return
        val (width, height) = screenBounds()
        params.width = overlayChatWidth(width)
        params.height = overlayChatHeight(height)
        runCatching { windowManager.updateViewLayout(root, params) }
            .onFailure { logChatWindowFailure("update", it) }
    }

    private fun clearBackgroundCommands() {
        // A replacement engine must retry with the original scoped identity,
        // without waiting for an old command callback that can no longer arrive.
        inlineReplyRequest++
        inlineReplyInFlight = false
        startupCommands?.setMethodCallHandler(null)
        startupCommands = null
        backgroundCommands?.setMethodCallHandler(null)
        backgroundCommands = null
        if (lifetime.alive && preparingSpeech != null) finishSpeechPreparation()
    }

    private fun probeMissingBackgroundBrain() {
        if (!lifetime.alive || !running || backgroundBrainReady || backgroundEngineStarting ||
            backgroundEngine != null || backgroundEngineRestart != null) return
        val now = SystemClock.uptimeMillis()
        if (now < nextVisibleBrainProbeAt || !NativeEventStore.isActiveBrain(this)) return
        // A visible return may try once after exhaustion. Do not refill the
        // four-attempt budget or create an onResume/reconcile loop on HyperOS.
        nextVisibleBrainProbeAt = now + 60_000L
        startBackgroundBrain()
    }

    private fun startBackgroundBrain() {
        if (!lifetime.alive) return
        if (backgroundEngine != null || backgroundEngineStarting) return
        backgroundEngineRestart?.let(mainHandler::removeCallbacks)
        backgroundEngineRestart = null
        backgroundEngineStarting = true
        invalidateBrainWakeRequest()
        var engine: FlutterEngine? = null
        try {
            val loader = FlutterInjector.instance().flutterLoader()
            loader.startInitialization(applicationContext)
            loader.ensureInitializationComplete(applicationContext, null)
            val createdEngine = FlutterEngine(applicationContext)
            engine = createdEngine
            FishbowlChannel.attach(applicationContext, createdEngine, background = true)
            backgroundValleyDecision = ValleyDecisionChannel(applicationContext, createdEngine.dartExecutor.binaryMessenger, foreground = false)
            backgroundValleyFishing = ValleyFishingChannel(applicationContext, createdEngine.dartExecutor.binaryMessenger)
            com.aicompanion.localfirst.memory.MemoryEmbeddingBridge(applicationContext, createdEngine)
            CreativeBridge(applicationContext, createdEngine)
            backgroundSystemBridge = BackgroundSystemBridge(applicationContext, createdEngine)
            backgroundTtsBridge = NativeTtsBridge(applicationContext, createdEngine)
            backgroundEmotionSoundBridge =
                EmotionSoundBridge(applicationContext, createdEngine)
            val commandChannel = MethodChannel(
                createdEngine.dartExecutor.binaryMessenger,
                BACKGROUND_COMMAND_CHANNEL,
            )
            // Until Dart installs its handler, only accept its startup signals.
            // Polling, TTS and chat must not enqueue commands against this engine.
            startupCommands = commandChannel
            val startedAt = SystemClock.uptimeMillis()
            val startup = OverlayStartupWatchdog(mainHandler) { stage, mayOwnLease ->
                if (lifetime.alive && backgroundEngine === createdEngine && !backgroundBrainReady) {
                    val reason = if (stage == "recovery_failed") stage else "timeout_$stage"
                    RuntimeDiagnosticStore.record(this, category = "background", phase = "startup",
                        severity = "warning", code = reason, metadata = mapOf(
                            "windowAgeMs" to (SystemClock.uptimeMillis() - startedAt),
                            "count" to (backgroundEngineStartAttempts + 1),
                            "stage" to stage,
                        ))
                    if (mayOwnLease) {
                        CompanionRuntimeState.noteBackgroundBrainFailure(this, reason)
                    } else {
                        restartBackgroundEngineIfUnready(createdEngine, reason)
                    }
                }
            }
            // "Engine object exists" is not the same as "Dart recovery loop is
            // alive". Wait for an explicit Dart-side handshake before exposing
            // backgroundBrainReady to diagnostics or consuming pending wakes.
            commandChannel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "backgroundStartupStage" -> result.success(
                        backgroundEngine === createdEngine && lifetime.alive &&
                            startup.advance(call.arguments as? String ?: ""),
                    )
                    "backgroundDartReady" -> {
                        if (backgroundEngine === createdEngine && lifetime.alive && startup.ready()) {
                            if (backgroundBrainReady) {
                                result.success(true)
                                return@setMethodCallHandler
                            }
                            backgroundCommands = commandChannel
                            startupCommands = null
                            backgroundBrainReady = true
                            backgroundValleyDecision?.available(true)
                            CompanionRuntimeState.noteBackgroundBrainReady(this)
                            backgroundEngineStartAttempts = 0
                            nextVisibleBrainProbeAt = 0L
                            brainWakeAttempt = 0
                            result.success(true)
                            if (petOverlayWindow != null) {
                                mainHandler.post {
                                    if (!lifetime.alive) return@post
                                    beginPetAutonomyPolling()
                                }
                            }
                            if (pendingBrainWakeReason != null) {
                                mainHandler.postDelayed({
                                    if (!lifetime.alive) return@postDelayed
                                    signalBackgroundBrainWake()
                                }, 250L)
                            }
                            mainHandler.postDelayed({
                                if (lifetime.alive) flushInlineReplies()
                            }, 300L)
                            if (chatExpanded || petOverlayWindow != null) {
                                mainHandler.post {
                                    if (!lifetime.alive || backgroundCommands !== commandChannel) return@post
                                    if (chatExpanded) refreshOverlayMessages(opened = true, attempt = 0)
                                    beginGenerationPolling()
                                }
                            }
                        } else {
                            result.success(false)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
            val entrypoint = DartExecutor.DartEntrypoint(
                loader.findAppBundlePath(),
                "companionBackgroundMain",
            )
            // Publish the engine identity before Dart starts. The Dart entrypoint
            // installs its command handler immediately and can handshake back on
            // the same main-loop turn; assigning afterwards creates a real race
            // where a healthy isolate is rejected as "not our engine".
            backgroundEngine = createdEngine
            backgroundBrainReady = false
            createdEngine.dartExecutor.executeDartEntrypoint(entrypoint)
        } catch (error: Throwable) {
            clearBackgroundCommands()
            backgroundTtsBridge?.dispose()
            backgroundTtsBridge = null
            backgroundEmotionSoundBridge?.dispose()
            backgroundEmotionSoundBridge = null
            backgroundSystemBridge?.dispose()
            backgroundSystemBridge = null
            backgroundValleyDecision?.dispose()
            backgroundValleyDecision = null
            backgroundValleyFishing?.dispose()
            backgroundValleyFishing = null
            runCatching { engine?.destroy() }
            backgroundEngine = null
            backgroundBrainReady = false
            CompanionRuntimeState.noteBackgroundBrainFailure(
                this,
                "start_failed:${error.javaClass.simpleName}",
            )
            stopPetAutonomyPolling()
            backgroundEngineStartAttempts += 1
            NativeEventStore.addDeviceEvent(
                context = this,
                source = "system",
                eventType = "background_brain_start_failed",
                appPackage = packageName,
                summary = error.javaClass.simpleName + ": " + (error.message ?: "unknown"),
                metadata = mapOf("attempt" to backgroundEngineStartAttempts),
            )
            scheduleBackgroundEngineRestart()
        } finally {
            backgroundEngineStarting = false
        }
    }

    private fun restartBackgroundEngineIfUnready(expectedEngine: FlutterEngine, reason: String) {
        if (!lifetime.alive || backgroundEngine !== expectedEngine || backgroundBrainReady) return
        invalidateBrainWakeRequest()
        NativeEventStore.addDeviceEvent(
            context = this,
            source = "system",
            eventType = if (reason == "wake_timeout") "background_brain_wake_unresponsive" else "background_brain_ready_timeout",
            appPackage = packageName,
            summary = "后台 Dart 未在有限探测内确认就绪，准备有限重建。",
        )
        clearBackgroundCommands()
        backgroundTtsBridge?.dispose()
        backgroundTtsBridge = null
        backgroundEmotionSoundBridge?.dispose()
        backgroundEmotionSoundBridge = null
        backgroundSystemBridge?.dispose()
        backgroundSystemBridge = null
        backgroundValleyDecision?.dispose()
        backgroundValleyDecision = null
        backgroundValleyFishing?.dispose()
        backgroundValleyFishing = null
        submissions.engineLost()
        overlaySubmitCommandPending = false
        stopGenerationPolling()
        setComposerGenerationState(sending = false)
        restoreOverlayDraft()
        noteOverlaySubmission("engine_lost", 0)
        runCatching { expectedEngine.destroy() }
        backgroundEngine = null
        backgroundBrainReady = false
        CompanionRuntimeState.noteBackgroundBrainFailure(this, reason)
        stopPetAutonomyPolling()
        backgroundEngineStartAttempts += 1
        scheduleBackgroundEngineRestart()
    }

    private fun scheduleBackgroundEngineRestart() {
        if (!lifetime.alive || backgroundEngine != null || backgroundEngineRestart != null) return
        if (backgroundEngineStartAttempts >= 4) return
        val delay = when (backgroundEngineStartAttempts) {
            1 -> 5_000L
            2 -> 15_000L
            else -> 30_000L
        }
        val restart = Runnable {
            backgroundEngineRestart = null
            if (!lifetime.alive || !CompanionRuntimeState.isOverlayUserEnabled(this)) return@Runnable
            if (!Settings.canDrawOverlays(this)) return@Runnable
            startBackgroundBrain()
        }
        backgroundEngineRestart = restart
        mainHandler.postDelayed(restart, delay)
    }

    private fun updateReplyReview() {
        val button = reviewReplies ?: return
        if (!chatExpanded) return
        InlineReplyStore.run(this, { needsMain() }) {
            if (lifetime.alive && reviewReplies === button) {
                button.visibility = if (it.getOrDefault(false)) View.VISIBLE else View.GONE
            }
        }
    }

    private fun flushInlineReplies() {
        if (!backgroundBrainReady || !lifetime.alive) return
        if (inlineReplyInFlight) {
            inlineReplyWake = true
            return
        }
        val channel = backgroundCommands ?: return
        val engine = backgroundEngine ?: return
        val request = ++inlineReplyRequest
        inlineReplyWake = false
        inlineReplyInFlight = true
        fun current() = lifetime.alive && backgroundEngine === engine && request == inlineReplyRequest
        InlineReplyStore.run(this, { nextOverlay() }) load@{ pending ->
            if (!current()) return@load
            val item = pending.getOrNull()
            if (item == null) {
                inlineReplyInFlight = false
                if (pending.isFailure) CompanionReplyReceiver.notifyUnconfirmed(this)
                else if (inlineReplyWake) flushInlineReplies()
                return@load
            }
            var completed = false
            fun finish(result: Any?, error: String = "reply not accepted") {
                if (completed || !current()) return
                completed = true
                val delivery = PendingInlineReply.delivery(result)
                val retry = if (delivery == PendingInlineReply.Delivery.RETRY) item.afterFailure() else null
                InlineReplyStore.run(this, { updateOverlay(item, retry) }) saved@{ saved ->
                    if (!current()) return@saved
                    inlineReplyInFlight = false
                    if (saved.isFailure) {
                        CompanionReplyReceiver.notifyUnconfirmed(this)
                        return@saved
                    }
                    when (delivery) {
                        PendingInlineReply.Delivery.ACCEPTED -> {
                            runCatching { acknowledgeInlineReply(item.target) }
                            if (chatExpanded) refreshOverlayMessages(opened = false, attempt = 0)
                        }
                        PendingInlineReply.Delivery.RETIRED -> CompanionReplyReceiver.notifyUnconfirmed(this)
                        PendingInlineReply.Delivery.RETRY -> {
                            if (retry?.route == PendingInlineReply.Route.MANUAL) {
                                // A timeout may mean accepted without a callback. Keep
                                // the original id and scope for a checked manual review.
                                InlineReplyStore.changed()
                                CompanionReplyReceiver.notifyUnconfirmed(this)
                                NativeEventStore.addDeviceEvent(
                                    context = this, source = "system",
                                    eventType = "notification_inline_reply_delivery_failed",
                                    appPackage = packageName, summary = error.take(80),
                                )
                            } else {
                                val delayMs = when (retry?.attempts) {
                                    1 -> 5_000L
                                    2 -> 15_000L
                                    3 -> 30_000L
                                    else -> 60_000L
                                }
                                mainHandler.postDelayed({ if (current()) flushInlineReplies() }, delayMs)
                                return@saved
                            }
                        }
                    }
                    flushInlineReplies()
                }
            }
            mainHandler.postDelayed({ finish(null, "acceptance confirmation timed out") }, 15_000L)
            try {
                channel.invokeMethod("notificationReply", item.arguments(), object : MethodChannel.Result {
                    override fun success(result: Any?) {
                        mainHandler.post { finish(result) }
                    }
                    override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                        mainHandler.post { finish(null, "reply transport error") }
                    }
                    override fun notImplemented() {
                        mainHandler.post { finish(null, "background command not implemented") }
                    }
                })
            } catch (error: Exception) { finish(null, error.javaClass.simpleName) }
        }
    }

    private fun invalidateBrainWakeRequest() {
        brainWakeRequest++
        brainWakeInFlight = false
        brainWakeRetryScheduled = false
        brainWakeTimeout?.let(mainHandler::removeCallbacks)
        brainWakeTimeout = null
    }

    private fun signalBackgroundBrainWake() {
        if (!lifetime.alive || brainWakeInFlight || brainWakeRetryScheduled) return
        val reason = pendingBrainWakeReason ?: return
        val channel = backgroundCommands
        if (channel == null || !backgroundBrainReady) {
            scheduleBackgroundWakeRetry()
            return
        }
        val ownedEngine = backgroundEngine
        val request = ++brainWakeRequest
        brainWakeInFlight = true
        fun complete(ok: Boolean) {
            if (!lifetime.alive || request != brainWakeRequest || !brainWakeInFlight ||
                backgroundCommands !== channel || backgroundEngine !== ownedEngine) return
            brainWakeInFlight = false
            brainWakeTimeout?.let(mainHandler::removeCallbacks)
            brainWakeTimeout = null
            if (ok) {
                brainWakeAttempt = 0
                backgroundWakeRestarts = 0
                if (pendingBrainWakeReason == reason) pendingBrainWakeReason = null
                else mainHandler.post { signalBackgroundBrainWake() }
            } else scheduleBackgroundWakeRetry()
        }
        val timeout = Runnable {
            if (request == brainWakeRequest && brainWakeInFlight &&
                backgroundCommands === channel && backgroundEngine === ownedEngine && lifetime.alive) {
                RuntimeDiagnosticStore.record(this, category = "background", phase = "wake_timeout",
                    severity = "warning", code = "no_callback",
                    metadata = mapOf("count" to brainWakeAttempt))
                complete(false)
            }
        }
        brainWakeTimeout = timeout
        // Handler uptime excludes deep sleep; retries use a fresh round trip after the main loop resumes.
        mainHandler.postDelayed(timeout, 6_000L)
        try {
            channel.invokeMethod("wakeBackground", mapOf("reason" to reason), object : MethodChannel.Result {
                override fun success(result: Any?) { complete((result as? Map<*, *>)?.get("ok") == true) }
                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) { complete(false) }
                override fun notImplemented() { complete(false) }
            })
        } catch (_: Throwable) { complete(false) }
    }

    private fun scheduleBackgroundWakeRetry() {
        if (!lifetime.alive || pendingBrainWakeReason == null || brainWakeRetryScheduled) return
        if (brainWakeAttempt >= 4) {
            val engine = backgroundEngine
            if (engine != null && backgroundBrainReady && backgroundWakeRestarts < 2) {
                backgroundWakeRestarts++
                backgroundBrainReady = false
                restartBackgroundEngineIfUnready(engine, "wake_timeout")
                return
            }
            NativeEventStore.addDeviceEvent(this, source = "system",
                eventType = "background_brain_wake_deferred", appPackage = packageName,
                summary = "后台唤醒达到有限重试上限，保留信号和恢复状态。")
            return
        }
        brainWakeAttempt++
        val request = brainWakeRequest
        brainWakeRetryScheduled = true
        val delay = when (brainWakeAttempt) { 1 -> 500L; 2 -> 1_200L; 3 -> 2_500L; else -> 5_000L }
        mainHandler.postDelayed({
            if (!lifetime.alive || request != brainWakeRequest) return@postDelayed
            brainWakeRetryScheduled = false
            signalBackgroundBrainWake()
        }, delay)
    }

    private fun registerDeviceStateReceiver() {
        if (stateReceiverRegistered) return
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(Intent.ACTION_USER_PRESENT)
            addAction(Intent.ACTION_POWER_CONNECTED)
            addAction(Intent.ACTION_POWER_DISCONNECTED)
        }
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(deviceStateReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("DEPRECATION") registerReceiver(deviceStateReceiver, filter)
        }
        stateReceiverRegistered = true
    }

    private fun unregisterDeviceStateReceiver() {
        if (!stateReceiverRegistered) return
        runCatching { unregisterReceiver(deviceStateReceiver) }
        stateReceiverRegistered = false
    }

    private fun isCurrentSubmission(epoch: Long, engine: FlutterEngine): Boolean =
        lifetime.alive && backgroundEngine === engine && submissions.matches(epoch)

    private fun clearPersistedOverlay() {
        if (submissionIo.isShutdown) return
        submissionIo.execute { submissionPrefs.edit().remove("request_id").remove("text").commit() }
    }

    private fun persistOverlayBeforeDispatch(
        submission: OverlaySubmissionState.Submission,
        engine: FlutterEngine,
        dispatch: () -> Unit,
    ) {
        if (submissionIo.isShutdown) return
        submissionIo.execute {
            val saved = runCatching { submissionPrefs.edit()
                .putString("request_id", submission.requestId).putString("text", submission.text).commit() }.getOrDefault(false)
            mainHandler.post {
                if (!isCurrentSubmission(submission.epoch, engine)) return@post
                if (!saved) {
                    submissions.finish(submission, false)
                    overlaySubmitCommandPending = false
                    restoreOverlayDraft()
                    setComposerGenerationState(sending = false)
                    setChatStatus("消息未能保存，草稿已保留，请重试。", true)
                    return@post
                }
                try { dispatch() } catch (error: Exception) {
                    if (isCurrentSubmission(submission.epoch, engine)) {
                        submissions.finish(submission, false)
                        overlaySubmitCommandPending = false
                        restoreOverlayDraft()
                        setComposerGenerationState(sending = false)
                        noteOverlaySubmission("dispatch_exception", submission.epoch, error.javaClass.simpleName)
                        beginGenerationPolling()
                    }
                }
                mainHandler.postDelayed({
                    if (isCurrentSubmission(submission.epoch, engine) && overlaySubmitCommandPending) {
                        submissions.finish(submission, false)
                        overlaySubmitCommandPending = false
                        restoreOverlayDraft()
                        setComposerGenerationState(sending = false)
                        setChatStatus("发送状态尚未确认，草稿已保留；重试会核对同一条消息。", true)
                        noteOverlaySubmission("acceptance_timeout", submission.epoch)
                        beginGenerationPolling()
                    }
                }, 15_000L)
            }
        }
    }

    private fun restoreOverlayDraft() {
        val input = chatInput ?: return
        val draft = submissions.retryText ?: return
        if (input.text.isNullOrBlank()) {
            input.setText(draft)
            input.setSelection(input.text.length)
        }
    }

    private fun noteOverlaySubmission(stage: String, epoch: Long, error: String = "") {
        // Capture identity on the UI thread, write only on the bounded worker.
        // Database contention must never extend the send/IME critical path.
        val app = applicationContext
        val appPackage = packageName
        val summary = "stage=$stage; command=$epoch; window=${lifetime.windowEpoch}; " +
            "attached=${chatRoot?.isAttachedToWindow}; engine=${System.identityHashCode(backgroundEngine)}; error=$error"
        submissionLogExecutor.execute {
            runCatching {
                NativeEventStore.addDeviceEvent(app, source = "system",
                    eventType = "overlay_chat_submission", appPackage = appPackage, summary = summary)
            }
        }
    }

    private fun isCurrentChatWindow(epoch: Long): Boolean =
        lifetime.matches(epoch) && chatExpanded && !chatRemovalPending &&
            chatRoot?.isAttachedToWindow == true

    private fun logChatWindowFailure(stage: String, error: Throwable? = null) {
        val app = applicationContext
        val summary = "stage=$stage; window=${lifetime.windowEpoch}; " +
            "alive=${lifetime.alive}; attached=${chatRoot?.isAttachedToWindow}; " +
            "error=${error?.javaClass?.simpleName ?: "none"}"
        submissionLogExecutor.execute {
            NativeEventStore.addDeviceEvent(app, source = "system",
                eventType = "overlay_chat_window_failure", appPackage = app.packageName,
                summary = summary)
        }
    }

    private fun clearChatWindowReferences() {
        chatRoot = null
        chatList = null
        chatAdapter = null
        chatInput = null
        chatSend = null
        clearChatHint?.let { mainHandler.removeCallbacks(it) }
        clearChatHint = null
        chatStatus = null
        chatLoadOlder = null
        chatLatest = null
        reviewReplies = null
        chatParams = null
        chatRemovalPending = false
        chatRemovalAttempts = 0
    }

    private fun removeChatWindow(): Boolean {
        if (chatInputMode) exitChatInputMode(updateWindow = false)
        lifetime.invalidateWindow()
        lastRenderedGeneration = null
        chatExpanded = false
        CompanionRuntimeState.setOverlayChatExpanded(false)
        chatInputMode = false
        val root = chatRoot
        var removed = !ownsChatRoot(root)
        if (!removed && (chatRemovalAttempts < 3 || !lifetime.alive)) {
            chatRemovalAttempts++
            runCatching { windowManager.removeViewImmediate(root) }
                .onFailure { logChatWindowFailure("remove", it) }
            removed = !ownsChatRoot(root)
        }
        if (removed) clearChatWindowReferences() else {
            // Retain a single owner and inert hidden surface for bounded retry.
            chatRemovalPending = true
            root?.visibility = View.GONE
            clearInputFocus()
            chatParams?.let { params ->
                params.flags = readModeFlags() or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
                runCatching { windowManager.updateViewLayout(root, params) }
                    .onFailure { logChatWindowFailure("retire_layout", it) }
            }
        }
        if (!lifetime.alive || petOverlayWindow == null || !chatSending) stopGenerationPolling()
        if (!lifetime.alive || petOverlayWindow == null ||
            (overlayTtsPhase == "idle" && !chatSending)) stopTtsPolling()
        updatePetConversationCue()
        updateOverlayTouchHealth()
        if (lifetime.alive) chatDiagnostics?.detach()
        chatDiagnostics = null
        return removed
    }

    // Opening a window or receiving a send callback is not a read receipt.
    // Confirm only actual adapter rows after this window's successful refresh.
    private fun acknowledgeOverlayTail() {
        if (!pendingReadReceipt || !followChatTail || readingGesture || !isCurrentChatWindow(lifetime.windowEpoch)) return
        val list = chatList ?: return
        if (!list.isShown || list.windowVisibility != View.VISIBLE || list.height <= 0 ||
            list.lastVisiblePosition != loadedMessages.lastIndex) return
        val visible = mutableSetOf<String>()
        for (offset in 0 until list.childCount) {
            val child = list.getChildAt(offset)
            if (child.bottom <= list.paddingTop || child.top >= list.height - list.paddingBottom) continue
            val bound = (child.tag as? List<*>)?.firstOrNull() as? NativeChatMessage ?: continue
            if (bound.role == "assistant" && bound.id != STREAMING_MESSAGE_ID &&
                loadedMessages.getOrNull(list.firstVisiblePosition + offset) == bound) visible.add(bound.id)
        }
        if (visible.isEmpty()) return
        pendingReadReceipt = false
        if (CompanionNotification.acknowledgePresented(this, visible, null, "overlay_chat_opened")) setUnread(0)
    }

    private fun acknowledgeInlineReply(target: NotificationReplyTarget) {
        if (!CompanionNotification.acknowledgeReply(this, target)) return
        val owner = getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(KEY_UNREAD_OWNER, null)
        if (owner == null || owner == target.messageId) setUnread(0)
    }

    private fun setUnread(count: Int) {
        val safe = count.coerceAtLeast(0)
        if (chatExpanded && safe > 0) {
            pendingReadReceipt = false
            mainHandler.postDelayed(
                { if (chatExpanded) refreshOverlayMessages(opened = false, attempt = 0) },
                120L,
            )
        }
        getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putInt(KEY_UNREAD, safe).apply {
                if (safe == 0) remove(KEY_UNREAD_OWNER)
            }.apply()
        badge?.apply {
            visibility = if (safe == 0) View.GONE else View.VISIBLE
            text = if (safe > 99) "99+" else safe.toString()
        }
    }

    private fun readUnread(): Int =
        getSharedPreferences(PREFS, Context.MODE_PRIVATE).getInt(KEY_UNREAD, 0)

    private fun overlayWindowType(): Int = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
        WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
    } else {
        @Suppress("DEPRECATION") WindowManager.LayoutParams.TYPE_PHONE
    }

    private fun readModeFlags(): Int =
        WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
            WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
            WindowManager.LayoutParams.FLAG_WATCH_OUTSIDE_TOUCH or
            WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS

    private fun inputModeFlags(): Int =
        WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
            WindowManager.LayoutParams.FLAG_WATCH_OUTSIDE_TOUCH or
            WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS

    private fun screenBounds(): Pair<Int, Int> {
        if (Build.VERSION.SDK_INT >= 30) {
            val bounds = windowManager.currentWindowMetrics.bounds
            return bounds.width() to bounds.height()
        }
        @Suppress("DEPRECATION")
        return resources.displayMetrics.widthPixels to resources.displayMetrics.heightPixels
    }

    private fun overlayChatWidth(screenWidth: Int): Int {
        val max = (screenWidth - dp(8)).coerceAtLeast(dp(220)).coerceAtMost(dp(620))
        val min = dp(280).coerceAtMost(max)
        return (screenWidth * 0.94f).toInt().coerceIn(min, max)
    }

    private fun overlayChatHeight(screenHeight: Int): Int {
        val max = (screenHeight - dp(24)).coerceAtLeast(dp(300)).coerceAtMost(dp(760))
        val min = dp(360).coerceAtMost(max)
        return (screenHeight * 0.72f).toInt().coerceIn(min, max)
    }

    private fun rounded(color: Int, radiusDp: Float): GradientDrawable = GradientDrawable().apply {
        setColor(color)
        cornerRadius = dpF(radiusDp)
    }

    private fun messageBubbleBackground(
        color: Int,
        user: Boolean,
    ): GradientDrawable = GradientDrawable().apply {
        setColor(color)
        setStroke(dp(1).coerceAtLeast(1), Color.argb(if (user) 27 else 18, 218, 197, 255))
        val full = dpF(17f)
        val pointer = dpF(6f)
        cornerRadii = if (user) {
            floatArrayOf(full, full, full, full, pointer, pointer, full, full)
        } else {
            floatArrayOf(full, full, full, full, full, full, pointer, pointer)
        }
    }

    private fun dp(value: Int): Int =
        (value * resources.displayMetrics.density).toInt()

    private fun dpF(value: Float): Float = value * resources.displayMetrics.density

    private fun formatMessageTime(createdAt: Long): String {
        if (createdAt <= 0L) return ""
        return runCatching {
            SimpleDateFormat("HH:mm", Locale.getDefault()).format(Date(createdAt))
        }.getOrDefault("")
    }

    private fun sameLocalDay(first: Long, second: Long): Boolean {
        if (first <= 0L || second <= 0L) return false
        val format = SimpleDateFormat("yyyyMMdd", Locale.getDefault())
        return format.format(Date(first)) == format.format(Date(second))
    }

    private fun formatDateSeparator(createdAt: Long): String {
        if (createdAt <= 0L) return ""
        return runCatching {
            val target = Calendar.getInstance().apply { timeInMillis = createdAt }
            val today = Calendar.getInstance()
            val yesterday = Calendar.getInstance().apply { add(Calendar.DAY_OF_YEAR, -1) }
            val weekday = SimpleDateFormat("EEE", Locale.CHINA).format(target.time)
            when {
                sameLocalDay(target.timeInMillis, today.timeInMillis) -> "今天 · $weekday"
                sameLocalDay(target.timeInMillis, yesterday.timeInMillis) -> "昨天 · $weekday"
                target.get(Calendar.YEAR) == today.get(Calendar.YEAR) ->
                    "${target.get(Calendar.MONTH) + 1}月${target.get(Calendar.DAY_OF_MONTH)}日 · $weekday"
                else -> "${target.get(Calendar.YEAR)}年${target.get(Calendar.MONTH) + 1}月${target.get(Calendar.DAY_OF_MONTH)}日 · $weekday"
            }
        }.getOrDefault("")
    }

    private data class NativeChatMessage(
        val id: String,
        val role: String,
        val content: String,
        val reasoning: String,
        val reasoningTranslation: String = "",
        val reasoningTranslationOffer: Boolean = false,
        val toolActivities: List<String> = emptyList(),
        val createdAt: Long,
        val proactive: Boolean,
        val proactiveIntent: String,
        val proactiveDelivery: String,
        val attachments: List<NativeAttachment> = emptyList(),
    )

    private data class NativeAttachment(
        val id: String,
        val kind: String,
        val thumbnailPath: String,
        val width: Int,
        val height: Int,
    )

    private fun bindThumbnail(image: ImageView, path: String, attempt: Int = 0) {
        val file = File(path)
        val key = "$path:${file.lastModified()}:${file.length()}"
        image.tag = key
        thumbnailCache.get(key)?.let {
            image.setImageBitmap(it)
            image.visibility = View.VISIBLE
            return
        }
        // Preserve the old missing-image behavior while decoding asynchronously.
        image.visibility = View.GONE
        val target = ThumbnailTarget(WeakReference(image), lifetime.windowEpoch)
        pendingThumbnails[key]?.let { it.add(target); return }
        pendingThumbnails[key] = mutableListOf(target)
        runCatching {
            thumbnailExecutor.execute {
                val bitmap = runCatching decode@{
                    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                    BitmapFactory.decodeFile(path, bounds)
                    if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return@decode null
                    var sample = 2
                    while (bounds.outWidth / sample > 512 || bounds.outHeight / sample > 512) sample *= 2
                    BitmapFactory.decodeFile(path, BitmapFactory.Options().apply { inSampleSize = sample })
                }.getOrNull()
                mainHandler.post {
                    if (!lifetime.alive) return@post
                    val targets = pendingThumbnails.remove(key).orEmpty()
                    if (bitmap != null) {
                        thumbnailCache.put(key, bitmap)
                        for (waiting in targets) {
                            val view = waiting.view.get() ?: continue
                            if (isCurrentChatWindow(waiting.epoch) && view.isAttachedToWindow && view.tag == key) {
                                view.setImageBitmap(bitmap)
                                view.visibility = View.VISIBLE
                            }
                        }
                    }
                }
            }
        }.onFailure {
            pendingThumbnails.remove(key)
            // A full bounded queue should not permanently strand a valid image.
            // Retry only this still-current View, at most four times.
            if (attempt < 4 && lifetime.alive) {
                mainHandler.postDelayed({
                    val view = target.view.get()
                    if (view != null && isCurrentChatWindow(target.epoch) &&
                        view.isAttachedToWindow && view.tag == key) {
                        bindThumbnail(view, path, attempt + 1)
                    }
                }, 250L * (attempt + 1))
            }
        }
    }

    private inner class NativeChatAdapter : BaseAdapter() {
        // View-only state, discarded with this window; never sent to Dart.
        private val imagePages = mutableMapOf<String, Pair<List<String>, Int>>()
        private val expandedReasoning = mutableSetOf<String>()
        private val collapsedTools = mutableSetOf<String>()
        private val translatingReasoning = mutableSetOf<String>()
        private val reasoningTranslationErrors = mutableMapOf<String, String>()

        override fun getCount(): Int = loadedMessages.size
        override fun getItem(position: Int): Any = loadedMessages[position]
        override fun getItemId(position: Int): Long = loadedMessages[position].id.hashCode().toLong()

        override fun getView(position: Int, convertView: View?, parent: ViewGroup?): View {
            val message = loadedMessages[position]
            val showDate = position == 0 || !sameLocalDay(message.createdAt,
                loadedMessages[position - 1].createdAt)
            val imageRevisions = message.attachments.filter { it.kind == "image" }.map {
                val file = File(it.thumbnailPath)
                "${file.lastModified()}:${file.length()}"
            }
            val binding = listOf(message, imageRevisions, showDate, expandedReasoning.contains(message.id),
                collapsedTools.contains(message.id), translatingReasoning.contains(message.id),
                reasoningTranslationErrors[message.id], overlayTtsPhase, overlayTtsMessageId,
                overlayTtsLease, preparingSpeech,
                streamingAssistantMessageId, dialogueTintColor(), screenBounds().first)
            if (convertView is LinearLayout && convertView.tag == binding) return convertView
            val outer = (convertView as? LinearLayout ?: LinearLayout(this@OverlayBubbleService)).apply {
                removeAllViews()
                tag = binding
                orientation = LinearLayout.VERTICAL
                gravity = when (message.role) {
                    "user", "interrupted_user" -> Gravity.END
                    "system_notice" -> Gravity.CENTER_HORIZONTAL
                    else -> Gravity.START
                }
                setPadding(dp(6), dp(3), dp(6), dp(3))
            }
            if (position == 0 || !sameLocalDay(
                    message.createdAt,
                    loadedMessages[position - 1].createdAt,
                )
            ) {
                outer.addView(TextView(this@OverlayBubbleService).apply {
                    text = formatDateSeparator(message.createdAt)
                    textSize = 11f
                    gravity = Gravity.CENTER
                    setTextColor(Color.rgb(176, 169, 188))
                    setPadding(dp(8), dp(7), dp(8), dp(4))
                })
            }
            if (message.role == "system_notice") {
                outer.addView(TextView(this@OverlayBubbleService).apply {
                    text = message.content
                    textSize = 11f
                    gravity = Gravity.CENTER
                    setTextColor(Color.rgb(176, 169, 188))
                    setPadding(dp(8), dp(5), dp(8), dp(5))
                })
                return outer
            }
            val isUser = message.role == "user" || message.role == "interrupted_user"
            val bubble = LinearLayout(this@OverlayBubbleService).apply {
                orientation = LinearLayout.VERTICAL
                setPadding(dp(11), dp(8), dp(11), dp(8))
                background = messageBubbleBackground(
                    if (isUser) Color.rgb(84, 64, 117) else Color.rgb(44, 40, 57),
                    user = isUser,
                )
            }
            val label = if (isUser) {
                "你"
            } else if (message.proactive) {
                "她 · ${proactiveIntentLabel(message.proactiveIntent)}"
            } else {
                "她"
            }
            val messageTime = formatMessageTime(message.createdAt)
            bubble.addView(TextView(this@OverlayBubbleService).apply {
                text = if (messageTime.isBlank()) label else "$label · $messageTime"
                textSize = 11f
                setTextColor(Color.rgb(188, 169, 220))
            })
            val images = message.attachments.filter { it.kind == "image" }
            imagePages.keys.retainAll(loadedMessages.map { it.id }.toSet())
            if (images.size > 1) {
                val paths = images.map { it.thumbnailPath }
                val saved = imagePages[message.id]
                val page = if (saved != null && saved.first == paths) saved.second else 0
                bubble.addView(OverlayImageGallery(this@OverlayBubbleService, paths, page,
                    bind = { image, path -> bindThumbnail(image, path) },
                    changed = { selected -> imagePages[message.id] = paths to selected }),
                    LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,
                        ViewGroup.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(6) })
            } else {
                imagePages.remove(message.id)
                images.forEach { attachment ->
                    val image = ImageView(this@OverlayBubbleService).apply {
                        scaleType = ImageView.ScaleType.CENTER_CROP
                        adjustViewBounds = true
                        contentDescription = "聊天图片"
                    }
                    bubble.addView(image, LinearLayout.LayoutParams(
                        ViewGroup.LayoutParams.MATCH_PARENT, dp(180)).apply {
                        topMargin = dp(6); bottomMargin = dp(4)
                    })
                    bindThumbnail(image, attachment.thumbnailPath)
                }
            }
            if (message.role == "assistant" && message.reasoning.isNotBlank()) {
                val live = message.id == STREAMING_MESSAGE_ID
                val reasoningExpanded = live || expandedReasoning.contains(message.id)
                bubble.addView(smallInlineAction(
                    if (reasoningExpanded) "▾  THINKING" else "▸  THINKING",
                ) {
                    if (!live) {
                        if (!expandedReasoning.add(message.id)) expandedReasoning.remove(message.id)
                        notifyDataSetChanged()
                    }
                })
                if (live || expandedReasoning.contains(message.id)) {
                    bubble.addView(TextView(this@OverlayBubbleService).apply {
                        text = message.reasoning
                        textSize = 12f
                        setTextColor(Color.rgb(190, 185, 202))
                        setPadding(0, dp(4), 0, dp(5))
                    })
                    if (message.reasoningTranslation.isNotBlank()) {
                        bubble.addView(TextView(this@OverlayBubbleService).apply {
                            text = "中文翻译"
                            textSize = 12f
                            setTextColor(Color.rgb(179, 136, 255))
                            typeface = Typeface.DEFAULT_BOLD
                            setPadding(0, dp(6), 0, dp(2))
                        })
                        bubble.addView(TextView(this@OverlayBubbleService).apply {
                            text = message.reasoningTranslation
                            textSize = 12f
                            setTextColor(Color.rgb(190, 185, 202))
                            setLineSpacing(0f, 1.45f)
                            setPadding(0, 0, 0, dp(5))
                        })
                    } else if (!live && message.reasoningTranslationOffer) {
                        val translating = translatingReasoning.contains(message.id)
                        val failed = reasoningTranslationErrors[message.id]
                        bubble.addView(TextView(this@OverlayBubbleService).apply {
                            text = when {
                                translating -> "翻译中…"
                                failed != null -> "重试翻译"
                                else -> "翻译"
                            }
                            textSize = 12.5f
                            setTextColor(Color.rgb(179, 136, 255))
                            paintFlags = paintFlags or Paint.UNDERLINE_TEXT_FLAG
                            setPadding(0, dp(4), dp(12), dp(3))
                            isEnabled = !translating
                            setOnClickListener {
                                if (!translatingReasoning.contains(message.id)) {
                                    requestReasoningTranslation(message.id)
                                }
                            }
                        })
                        if (failed != null) {
                            bubble.addView(TextView(this@OverlayBubbleService).apply {
                                text = failed
                                textSize = 11f
                                setTextColor(Color.rgb(255, 138, 128))
                                setPadding(0, 0, 0, dp(4))
                            })
                        }
                    }
                }
            }
            if (message.role == "assistant" && message.toolActivities.isNotEmpty()) {
                val toolsExpanded = !collapsedTools.contains(message.id)
                bubble.addView(smallInlineAction(
                    if (toolsExpanded) "▾  工具调用 · ${message.toolActivities.size} 项"
                    else "▸  工具调用 · ${message.toolActivities.size} 项",
                ) {
                    if (!collapsedTools.add(message.id)) collapsedTools.remove(message.id)
                    notifyDataSetChanged()
                })
                if (toolsExpanded) {
                    bubble.addView(TextView(this@OverlayBubbleService).apply {
                        text = message.toolActivities.joinToString("\n\n")
                        textSize = 12f
                        setTextColor(Color.rgb(194, 192, 199))
                        setBackgroundColor(Color.argb(31, 104, 104, 112))
                        setPadding(dp(8), dp(5), dp(8), dp(6))
                    })
                }
            }
            if (message.content.isNotEmpty() || message.id != STREAMING_MESSAGE_ID) {
                bubble.addView(TextView(this@OverlayBubbleService).apply {
                    text = if (message.role == "assistant") {
                        actionTintedText(message.content)
                    } else {
                        message.content
                    }
                    textSize = 14f
                    setTextColor(
                        if (message.role == "interrupted_user") {
                            Color.rgb(169, 165, 179)
                        } else {
                            CompanionNativeStyle.ink
                        },
                    )
                    setLineSpacing(0f, 1.45f)
                    typeface = Typeface.DEFAULT
                    setPadding(0, dp(3), 0, 0)
                })
            }
            if (message.role == "assistant") {
                val actions = LinearLayout(this@OverlayBubbleService).apply {
                    orientation = LinearLayout.HORIZONTAL
                    gravity = Gravity.END
                }
                val streaming = message.id == STREAMING_MESSAGE_ID
                val speechId = if (streaming) streamingAssistantMessageId else message.id
                val ownsSpeech = overlayTtsMessageId.isNotEmpty() && overlayTtsMessageId == speechId
                val speechPhase = if (ownsSpeech) overlayTtsPhase else "idle"
                if (!streaming || speechPhase != "idle") {
                    actions.addView(speechAction(speechId, speechPhase, streaming))
                }
                bubble.addView(actions)
            }
            if (message.role == "interrupted_user") {
                val interruptedActions = LinearLayout(this@OverlayBubbleService).apply {
                    orientation = LinearLayout.HORIZONTAL
                    gravity = Gravity.CENTER
                    setPadding(0, dp(5), 0, 0)
                }
                interruptedActions.addView(TextView(this@OverlayBubbleService).apply {
                    text = "已停止生成"
                    textSize = 11f
                    setTextColor(Color.rgb(176, 169, 188))
                })
                interruptedActions.addView(TextView(this@OverlayBubbleService).apply {
                    text = "重新编辑"
                    textSize = 11f
                    setTextColor(Color.rgb(190, 150, 255))
                    paintFlags = paintFlags or Paint.UNDERLINE_TEXT_FLAG
                    setPadding(dp(10), 0, dp(4), 0)
                    setOnClickListener {
                        val input = chatInput ?: return@setOnClickListener
                        if (!input.text.isNullOrEmpty() && input.text.toString() != message.content) {
                            setChatStatus("输入框里还有草稿，请先处理后再重新编辑。", true)
                            return@setOnClickListener
                        }
                        if (input.text.isNullOrEmpty()) {
                            input.setText(message.content)
                            input.setSelection(message.content.length)
                        }
                        enterChatInputMode()
                    }
                })
                outer.addView(
                    bubble,
                    LinearLayout.LayoutParams(
                        ViewGroup.LayoutParams.WRAP_CONTENT,
                        ViewGroup.LayoutParams.WRAP_CONTENT,
                    ).apply {
                        width = (overlayChatWidth(screenBounds().first) * 0.88f).toInt()
                    },
                )
                outer.addView(interruptedActions)
                return outer
            }
            outer.addView(
                bubble,
                LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                ).apply {
                    width = (overlayChatWidth(screenBounds().first) * 0.88f).toInt()
                },
            )
            return outer
        }

        private fun requestReasoningTranslation(messageId: String) {
            val epoch = lifetime.windowEpoch
            if (!translatingReasoning.add(messageId)) return
            reasoningTranslationErrors.remove(messageId)
            notifyDataSetChanged()
            val channel = backgroundCommands
            if (channel == null) {
                translatingReasoning.remove(messageId)
                reasoningTranslationErrors[messageId] = "后台大脑尚未连接，请稍后重试。"
                notifyDataSetChanged()
                return
            }
            invokeOverlayRead(channel,
                "translateReasoning",
                mapOf("messageId" to messageId),
                object : MethodChannel.Result {
                    override fun success(result: Any?) {
                        mainHandler.post {
                        if (backgroundCommands !== channel) {
                            error("overlay_read_channel_changed", "后台连接已更新，请重试。", null)
                            return@post
                        }
                        if (!isCurrentChatWindow(epoch) || chatAdapter !== this@NativeChatAdapter) return@post

                            translatingReasoning.remove(messageId)
                            val map = result as? Map<*, *>
                            val translation = map?.get("translation") as? String ?: ""
                            if (map?.get("ok") == true && translation.isNotBlank()) {
                                val index = loadedMessages.indexOfFirst { it.id == messageId }
                                if (index >= 0) {
                                    loadedMessages[index] = loadedMessages[index].copy(
                                        reasoningTranslation = translation,
                                    )
                                }
                                reasoningTranslationErrors.remove(messageId)
                            } else {
                                reasoningTranslationErrors[messageId] =
                                    (map?.get("error") as? String)
                                        ?.take(220)
                                        ?.ifBlank { "翻译失败，请重试。" }
                                        ?: "翻译失败，请重试。"
                            }
                            notifyDataSetChanged()
                        }
                    }

                    override fun error(
                        errorCode: String,
                        errorMessage: String?,
                        errorDetails: Any?,
                    ) {
                        mainHandler.post {
                        if (!isCurrentChatWindow(epoch) || chatAdapter !== this@NativeChatAdapter) return@post

                            translatingReasoning.remove(messageId)
                            reasoningTranslationErrors[messageId] =
                                (errorMessage ?: errorCode).take(220)
                            notifyDataSetChanged()
                        }
                    }

                    override fun notImplemented() {
                        mainHandler.post {
                        if (!isCurrentChatWindow(epoch) || chatAdapter !== this@NativeChatAdapter) return@post

                            translatingReasoning.remove(messageId)
                            reasoningTranslationErrors[messageId] =
                                "后台翻译功能尚未就绪，请稍后重试。"
                            notifyDataSetChanged()
                        }
                    }
                },
                timeoutMs = 180_000L,
            )
        }

        private fun actionTintedText(value: String): CharSequence {
            // Historical contract tokens: OverlayDialogueFormatter.actionRanges(visible)
            // and OverlayDialogueFormatter.dialogueRanges(visible). v0.41.28 also
            // carries the hidden source marker so action-only replies stay actions.
            val sourceStartsWithAction =
                OverlayDialogueFormatter.sourceStartsWithAction(value)
            val visible = OverlayDialogueFormatter.visibleText(value)
            val result = SpannableString(visible)
            OverlayDialogueFormatter
                .actionRanges(visible, sourceStartsWithAction)
                .forEach { range ->
                result.setSpan(
                    StyleSpan(Typeface.ITALIC),
                    range.first,
                    range.last + 1,
                    Spanned.SPAN_EXCLUSIVE_EXCLUSIVE,
                )
            }
            OverlayDialogueFormatter
                .dialogueRanges(visible, sourceStartsWithAction)
                .forEach { range ->
                result.setSpan(
                    StyleSpan(Typeface.NORMAL),
                    range.first,
                    range.last + 1,
                    Spanned.SPAN_EXCLUSIVE_EXCLUSIVE,
                )
                result.setSpan(
                    ForegroundColorSpan(dialogueTintColor()),
                    range.first,
                    range.last + 1,
                    Spanned.SPAN_EXCLUSIVE_EXCLUSIVE,
                )
            }
            return result
        }

        private fun dialogueTintColor(): Int = when (
            getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .getString(KEY_DIALOGUE_COLOR, "purple")
        ) {
            "gold" -> Color.rgb(253, 230, 138)
            "pink" -> Color.rgb(241, 183, 197)
            else -> Color.rgb(212, 187, 252)
        }

        private fun smallInlineAction(label: String, onClick: () -> Unit): TextView =
            TextView(this@OverlayBubbleService).apply {
                text = label
                textSize = 13f
                setTextColor(Color.rgb(212, 187, 252))
                gravity = Gravity.CENTER_VERTICAL
                background = rounded(Color.rgb(60, 50, 81), 13f)
                setPadding(dp(10), 0, dp(10), 0)
                minHeight = dp(30)
                layoutParams = LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    dp(30),
                ).apply {
                    topMargin = dp(4)
                    bottomMargin = dp(2)
                }
                setOnClickListener { onClick() }
            }

        private fun speechAction(
            messageId: String,
            phase: String,
            streaming: Boolean,
        ): FrameLayout = FrameLayout(this@OverlayBubbleService).apply {
            minimumWidth = dp(34)
            minimumHeight = dp(30)
            contentDescription = when (phase) {
                "synthesizing" -> "停止生成语音"
                "playing" -> "停止播放"
                else -> "朗读这条回复"
            }
            val active = phase == "synthesizing" || phase == "playing"
            if (active) {
                val glyph = TextView(context).apply {
                    text = if (phase == "synthesizing") "…" else "■"
                    textSize = if (phase == "synthesizing") 20f else 15f
                    gravity = Gravity.CENTER
                    includeFontPadding = false
                    setTextColor(Color.rgb(212, 187, 252))
                }
                addView(glyph, FrameLayout.LayoutParams(-2, -2, Gravity.CENTER))
                val lease = overlayTtsLease
                val request = preparingSpeech
                setOnClickListener { stopSpeech(messageId, lease, request) }
            } else {
                val speaker = android.widget.ImageView(context).apply {
                    setImageResource(R.drawable.ic_volume_up_outlined)
                    setColorFilter(Color.rgb(212, 187, 252))
                }
                addView(speaker, FrameLayout.LayoutParams(dp(18), dp(18), Gravity.CENTER))
                if (!streaming) setOnClickListener { speakMessage(messageId) }
            }
        }
    }

    private fun proactiveIntentLabel(intent: String): String = when (intent) {
        "gentle_ping" -> "轻轻找你"
        "miss_you" -> "想你"
        "followup" -> "想起之前的话"
        "share_thought" -> "分享念头"
        "curiosity" -> "好奇"
        "social_share" -> "随手分享"
        "intimacy_invitation" -> "亲密邀约"
        "emotional_reach" -> "想靠近你"
        else -> "轻轻找你"
    }

    private inner class OverlayBubbleRoot(context: Context) : FrameLayout(context) {
        private var visibilityWasSuppressed = false

        override fun onWindowVisibilityChanged(visibility: Int) {
            super.onWindowVisibilityChanged(visibility)
            CompanionRuntimeState.noteOverlayWindowVisibility(visibility)
            if (this !== bubbleRoot || coverWindowMutationInProgress ||
                inputRecoveryInProgress || inputRecoveryScheduled
            ) return
            if (visibility != View.VISIBLE) {
                if (!lifetime.alive || chatExpanded) return
                if (!screenReady()) return
                visibilityWasSuppressed = true
                // Keep this root attached until it becomes visible again. This
                // is the fallback exit signal on devices where Accessibility
                // never identifies the picker package.
                handleSystemCoverEntered(
                    reason = "window_visibility_suppressed",
                    detachBubble = false,
                )
                return
            }
            if (!visibilityWasSuppressed) return
            visibilityWasSuppressed = false
            if (!lifetime.alive || chatExpanded) return
            if (screenReady()) {
                handleSystemCoverExited("window_visibility_restored")
            }
        }
    }

    private inner class OverlayEditText(context: Context) : EditText(context) {
        var onImeBack: (() -> Unit)? = null

        override fun onKeyPreIme(keyCode: Int, event: KeyEvent): Boolean {
            if (keyCode == KeyEvent.KEYCODE_BACK && event.action == KeyEvent.ACTION_UP) {
                onImeBack?.invoke()
            }
            return super.onKeyPreIme(keyCode, event)
        }
    }

    companion object {
        const val ACTION_SET_UNREAD = "com.aicompanion.localfirst.SET_UNREAD"
        const val ACTION_INCREMENT_UNREAD = "com.aicompanion.localfirst.INCREMENT_UNREAD"
        const val ACTION_CLEAR_UNREAD = "com.aicompanion.localfirst.CLEAR_UNREAD"
        const val ACTION_SET_PET_CONVERSATION =
            "com.aicompanion.localfirst.SET_PET_CONVERSATION"
        const val ACTION_SHOW_CHAT = "com.aicompanion.localfirst.SHOW_CHAT"
        const val ACTION_COLLAPSE_CHAT = "com.aicompanion.localfirst.COLLAPSE_CHAT"
        const val ACTION_WAKE_BRAIN = "com.aicompanion.localfirst.WAKE_BRAIN"
        const val ACTION_NOTIFICATION_REPLY = "com.aicompanion.localfirst.NOTIFICATION_REPLY"
        const val ACTION_SET_ENTRY_MODE = "com.aicompanion.localfirst.SET_ENTRY_MODE"
        const val ACTION_SET_PET_SIZE = "com.aicompanion.localfirst.SET_PET_SIZE"
        const val ACTION_SET_DIALOGUE_COLOR =
            "com.aicompanion.localfirst.SET_DIALOGUE_COLOR"
        private const val ACTION_SYSTEM_COVER_ENTER =
            "com.aicompanion.localfirst.SYSTEM_COVER_ENTER"
        private const val ACTION_SYSTEM_COVER_EXIT =
            "com.aicompanion.localfirst.SYSTEM_COVER_EXIT"
        private const val ACTION_PET_VISUAL_MANAGER_READY =
            "com.aicompanion.localfirst.PET_VISUAL_MANAGER_READY"
        private const val BUBBLE_WINDOW_DP = 62
        private const val BUBBLE_AVATAR_DP = 50
        private const val BUBBLE_BADGE_DP = 20
        private const val BUBBLE_MENU_DP = 190
        private const val BUBBLE_RETRACTED_VISIBLE_DP = 24
        private const val BUBBLE_DOUBLE_TAP_SLOP_DP = 28
        private const val HISTORY_LOADING = "正在读取聊天记录…"
        private const val OVERLAY_RECENT_LIMIT = 8
        private const val OVERLAY_OLDER_PAGE_LIMIT = 24
        private const val ACTION_RECONCILE = "com.aicompanion.localfirst.RECONCILE"
        private const val EXTRA_REASON = "reason"
        private const val EXTRA_DETACH_BUBBLE = "detach_bubble"
        private const val EXTRA_ENTRY_MODE = "entry_mode"
        private const val EXTRA_PET_SIZE = "pet_size"
        const val EXTRA_COUNT = "count"
        const val EXTRA_GENERATION_ACTIVE = "generation_active"
        const val EXTRA_GENERATION_PHASE = "generation_phase"
        const val EXTRA_TTS_PHASE = "tts_phase"
        const val EXTRA_REPLY_TEXT = "reply_text"
        const val EXTRA_REPLY_ID = "reply_id"
        const val EXTRA_REPLY_TO_MESSAGE_ID = "reply_to_message_id"
        const val PREFS = "overlay_state"
        const val KEY_UNREAD = "unread"
        const val KEY_UNREAD_OWNER = "unread_message_id"
        const val KEY_ENTRY_MODE = "entry_mode"
        const val KEY_DIALOGUE_COLOR = "dialogue_color"
        const val ENTRY_MODE_BUBBLE = "bubble"
        const val ENTRY_MODE_PET = "pet"
        private const val KEY_X = "bubble_x"
        private const val KEY_Y = "bubble_y"
        private const val KEY_BUBBLE_RETRACTED = "bubble_retracted_left"
        private const val PERMISSION_WATCH_MS = 30_000L
        private const val BUBBLE_SAFE_MARGIN_DP = 6
        private const val BACKGROUND_COMMAND_CHANNEL = "ai_companion/background_commands"
        private const val GENERATION_POLL_MS = 140L
        private const val TTS_POLL_MS = 160L
        private const val PET_AUTONOMY_POLL_MS = 30_000L
        private const val PET_TTS_DISCOVERY_MS = 3_000L
        private const val STREAMING_MESSAGE_ID = "overlay:streaming"
        private const val KEY_LAST_SIGNAL_WAKE_AT = "last_signal_wake_at"
        private const val SIGNAL_WAKE_MIN_INTERVAL_MS = 90_000L
        private const val COVER_EXIT_STABLE_DELAY_MS = 1_100L
        private const val COVER_RECOVERY_WATCHDOG_DELAY_MS = 1_600L
        private const val COVER_RECOVERY_MAX_ATTEMPTS = 3
        private val COVER_RECOVERY_RETRY_DELAYS_MS = longArrayOf(1_800L, 4_000L)
        private const val INPUT_RECOVERY_SETTLE_MS = 700L

        @Volatile var running: Boolean = false
            private set

        @Volatile var backgroundBrainReady: Boolean = false
            private set

        fun startUserEnabled(context: Context) {
            CompanionRuntimeState.setOverlayUserEnabled(context, true)
            startPersistent(context, "user_enabled")
        }

        fun entryMode(context: Context): String = normalizeEntryMode(
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .getString(KEY_ENTRY_MODE, ENTRY_MODE_BUBBLE),
        )

        fun petSize(context: Context): String = PetOverlayWindow.normalizedSize(
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .getString(PetOverlayWindow.KEY_PET_SIZE, PetOverlayWindow.PET_SIZE_MEDIUM),
        )

        fun setEntryMode(context: Context, mode: String) {
            val normalized = normalizeEntryMode(mode)
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
                .putString(KEY_ENTRY_MODE, normalized)
                .apply()
            if (!running) return
            runCatching {
                context.startService(
                    Intent(context, OverlayBubbleService::class.java)
                        .setAction(ACTION_SET_ENTRY_MODE)
                        .putExtra(EXTRA_ENTRY_MODE, normalized)
                        .putExtra(EXTRA_REASON, "system_page"),
                )
            }
        }

        fun setPetSize(context: Context, size: String) {
            val normalized = PetOverlayWindow.normalizedSize(size)
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
                .putString(PetOverlayWindow.KEY_PET_SIZE, normalized)
                .apply()
            if (!running) return
            runCatching {
                context.startService(
                    Intent(context, OverlayBubbleService::class.java)
                        .setAction(ACTION_SET_PET_SIZE)
                        .putExtra(EXTRA_PET_SIZE, normalized)
                        .putExtra(EXTRA_REASON, "system_page"),
                )
            }
        }

        fun setDialogueColor(context: Context, color: String) {
            val normalized = normalizeDialogueColor(color)
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
                .putString(KEY_DIALOGUE_COLOR, normalized)
                .apply()
            if (!running) return
            runCatching {
                context.startService(
                    Intent(context, OverlayBubbleService::class.java)
                        .setAction(ACTION_SET_DIALOGUE_COLOR),
                )
            }
        }

        private fun normalizeDialogueColor(value: String?): String = when (value) {
            "gold", "pink" -> value
            else -> "purple"
        }

        private fun normalizeEntryMode(value: String?): String =
            if (value == ENTRY_MODE_PET) ENTRY_MODE_PET else ENTRY_MODE_BUBBLE

        fun stopUserEnabled(context: Context) {
            CompanionRuntimeState.setOverlayUserEnabled(context, false)
            context.stopService(Intent(context, OverlayBubbleService::class.java))
        }

        fun stopForStandby(context: Context) {
            // Ownership transfer must stop the old device immediately without
            // erasing the user's per-device overlay preference. If this device
            // later becomes Active Brain again, reconcile can restore it.
            context.stopService(Intent(context, OverlayBubbleService::class.java))
        }

        fun reconcileFromVisibleActivity(context: Context) {
            if (!CompanionRuntimeState.isOverlayUserEnabled(context)) return
            if (!Settings.canDrawOverlays(context)) return
            if (running) {
                runCatching {
                    context.startService(
                        Intent(context, OverlayBubbleService::class.java)
                            .setAction(ACTION_RECONCILE)
                            .putExtra(EXTRA_REASON, "visible_activity_reconcile"),
                    )
                }
                return
            }
            startPersistent(context, "visible_activity_reconcile")
        }

        fun collapseChatFromVisibleActivity(context: Context) {
            if (!running) return
            runCatching {
                context.startService(
                    Intent(context, OverlayBubbleService::class.java)
                        .setAction(ACTION_COLLAPSE_CHAT)
                        .putExtra(EXTRA_REASON, "full_activity_visible"),
                )
            }
        }

        fun showChatFromUserAction(context: Context, reason: String) {
            if (!CompanionRuntimeState.isOverlayUserEnabled(context)) return
            if (!NativeEventStore.isActiveBrain(context)) return
            if (!Settings.canDrawOverlays(context)) return
            val intent = Intent(context, OverlayBubbleService::class.java)
                .setAction(ACTION_SHOW_CHAT)
                .putExtra(EXTRA_REASON, reason.take(120))
            runCatching { context.startService(intent) }
                .onFailure { startPersistent(context, "show_chat_recover") }
        }

        fun notifySystemCoverEntered(context: Context, reason: String): Boolean =
            sendSystemCoverTransition(
                context = context,
                action = ACTION_SYSTEM_COVER_ENTER,
                reason = reason,
                detachBubble = true,
            )

        fun notifySystemCoverExited(context: Context, reason: String): Boolean =
            sendSystemCoverTransition(
                context = context,
                action = ACTION_SYSTEM_COVER_EXIT,
                reason = reason,
                detachBubble = false,
            )

        fun notifyPetVisualManagerReady(context: Context) {
            if (!running) return
            runCatching {
                context.startService(Intent(context, OverlayBubbleService::class.java)
                    .setAction(ACTION_PET_VISUAL_MANAGER_READY))
            }
        }

        fun requestSystemCoverRecovery(
            context: Context,
            reason: String = "window_transition",
        ): Boolean = notifySystemCoverExited(context, reason)

        private fun sendSystemCoverTransition(
            context: Context,
            action: String,
            reason: String,
            detachBubble: Boolean,
        ): Boolean {
            if (!CompanionRuntimeState.isOverlayUserEnabled(context)) return false
            if (!NativeEventStore.isActiveBrain(context)) return false
            if (!Settings.canDrawOverlays(context)) return false
            val intent = Intent(context, OverlayBubbleService::class.java)
                .setAction(action)
                .putExtra(EXTRA_REASON, reason.take(100))
                .putExtra(EXTRA_DETACH_BUBBLE, detachBubble)
            return runCatching {
                if (running) {
                    context.startService(intent)
                } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
                true
            }.getOrDefault(false)
        }

        fun requestBrainWake(context: Context, reason: String): Boolean {
            if (!CompanionRuntimeState.isOverlayUserEnabled(context)) return false
            if (!NativeEventStore.isActiveBrain(context)) return false
            if (!Settings.canDrawOverlays(context)) return false
            val intent = Intent(context, OverlayBubbleService::class.java)
                .setAction(ACTION_WAKE_BRAIN)
                .putExtra(EXTRA_REASON, reason.take(120))
            return runCatching {
                if (running) {
                    context.startService(intent)
                } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
                true
            }.getOrElse { error ->
                NativeEventStore.addDeviceEvent(
                    context,
                    source = "system",
                    eventType = "background_brain_wake_failed",
                    appPackage = context.packageName,
                    summary = "${error.javaClass.simpleName}: ${error.message ?: "unknown"}",
                )
                false
            }
        }

        @Synchronized
        fun requestSignalBrainWake(context: Context, reason: String): Boolean {
            val now = System.currentTimeMillis()
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            val last = prefs.getLong(KEY_LAST_SIGNAL_WAKE_AT, 0L)
            if (last > 0L && now - last < SIGNAL_WAKE_MIN_INTERVAL_MS) return false
            val sent = requestBrainWake(context, "signal:${reason.take(80)}")
            if (sent) prefs.edit().putLong(KEY_LAST_SIGNAL_WAKE_AT, now).apply()
            return sent
        }

        fun startPersistent(context: Context, reason: String) {
            if (!CompanionRuntimeState.isOverlayUserEnabled(context)) return
            if (!NativeEventStore.isActiveBrain(context)) return
            if (!Settings.canDrawOverlays(context)) return
            val intent = Intent(context, OverlayBubbleService::class.java)
                .setAction(ACTION_RECONCILE)
                .putExtra(EXTRA_REASON, reason.take(120))
            runCatching {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            }.onFailure { error ->
                CompanionRuntimeState.markServiceStopped(
                    context,
                    "start_failed:${error.javaClass.simpleName}",
                )
                NativeEventStore.addDeviceEvent(
                    context,
                    source = "system",
                    eventType = "companion_service_start_failed",
                    appPackage = context.packageName,
                    summary = "${error.javaClass.simpleName}: ${error.message ?: "unknown"}",
                )
            }
        }
    }
}
