package com.aicompanion.localfirst.pet

import android.content.Context
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.Gravity
import android.view.AttachedSurfaceControl
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowInsets
import android.view.WindowManager
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import com.aicompanion.localfirst.CompanionNativeStyle
import com.aicompanion.localfirst.OverlayBubbleService
import com.aicompanion.localfirst.CompanionRuntimeState
import com.aicompanion.localfirst.AccessibilityBridgeService
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.random.Random

/**
 * System-overlay host for the source-parity pet player.
 *
 * It owns one visual and input window. Chat, unread state,
 * foreground lifetime and the background brain remain owned by
 * [OverlayBubbleService], so pet and legacy bubble are two modes of the same
 * companion service rather than two competing services.
 */
class PetOverlayWindow(
    private val context: Context,
    private val windowManager: WindowManager,
    private val overlayWindowType: Int,
    private val onOpenChat: () -> Unit,
    private val onSwitchToBubble: () -> Unit,
    private val onTouchActivity: (String) -> Unit,
) {
    private val handler = Handler(Looper.getMainLooper())
    private val prefs = context.getSharedPreferences(
        OverlayBubbleService.PREFS,
        Context.MODE_PRIVATE,
    )
    private val physics = PetThrowPhysics()
    private val samples = ArrayDeque<DragSample>()
    private val recentPokes = ArrayDeque<Long>()

    var root: FrameLayout? = null
        private set
    var params: WindowManager.LayoutParams? = null
        private set
    var badge: TextView? = null
        private set

    private var touchRegionStatus = "not_attached"
    private var touchInputStatus = "system_rect"
    private var touchSurface: AttachedSurfaceControl? = null
    private var maskRequest = 0L
    private var maskPending = false
    private var touchRegionSize: Pair<Int, Int>? = null
    private var logicalWindowPx = 0
    private var visualPaddingX = 0
    private var visualPaddingY = 0
    private var entryWindowManager: WindowManager = windowManager
    private var experimentalCalibration = PetExperimentalCalibration()
    private var player: PetAnimationPlayer? = null
    private var cache: PetFrameCache? = null
    private var optionsRoot: View? = null
    private var optionsParams: WindowManager.LayoutParams? = null

    private var pressRawX = 0f
    private var pressRawY = 0f
    private var startWindowX = 0
    private var startWindowY = 0
    private var dragging = false
    private var pressedRegion = "body"
    private var longPressHandled = false
    private var doubleTapCandidate = false
    private var lastTapAtMs = 0L
    private var lastTapRawX = 0f
    private var lastTapRawY = 0f
    private var pendingSingleTap: Runnable? = null
    private var pendingLightLanding: Runnable? = null
    private var physicsLastAtMs = 0L
    private var gravityResumePending = false
    private var lastMotionArea: SafeArea? = null
    private var conversationCue = PetConversationPolicy.IDLE
    private var autonomySnapshot = PetAutonomySnapshot()
    private var autonomySuppressed = false
    private val ambientRandom = Random.Default
    private val ambientActionBag = ArrayDeque<String>()
    private val experimentalAmbientDeck = ArrayDeque<String>()
    private val experimentalClickDeck = ArrayDeque<String>()
    private var lastUserActivityAtMs = SystemClock.uptimeMillis()
    private var nextAmbientActionAtMs = lastUserActivityAtMs
    private var nextBlinkAtMs = lastUserActivityAtMs
    private var lastAmbientActionId = ""
    private var ambientNonMoveStreak = 0
    private var lastSemanticActionAtMs = 0L
    private var activeAutonomyAction: String? = null
    private var autonomousMoveEndAtMs = 0L
    private var autonomousMoveActionId = ""
    private var autonomousMoveTargetX = 0
    private var autonomousMoveTargetY = 0

    private val longPress = Runnable {
        if (experimentalClipsEnabled()) return@Runnable
        if (dragging || pressedRegion !in setOf("head", "face")) return@Runnable
        longPressHandled = true
        player?.play("HEAD_PAT", reason = "pet_overlay_head_hold", force = true)
    }

    private val physicsTick = object : Runnable {
        override fun run() {
            val layout = params ?: return
            val view = root ?: return
            if (!physics.active || !view.isAttachedToWindow) return
            val now = SystemClock.uptimeMillis()
            val delta = if (physicsLastAtMs == 0L) 0f else
                ((now - physicsLastAtMs).coerceIn(0L, 100L) / 1000f)
            physicsLastAtMs = now
            val safe = activeArea(layout)
            val step = physics.step(
                deltaSeconds = delta,
                spriteWidth = logicalWindowPx.toFloat(),
                spriteHeight = logicalWindowPx.toFloat(),
                bounds = PetPhysicsBounds(
                    (safe.left - visualPaddingX).toFloat(),
                    (safe.top - visualPaddingY).toFloat(),
                    (safe.right - visualPaddingX).toFloat(),
                    (safe.bottom - visualPaddingY).toFloat(),
                ),
            )
            layout.x = step.x.toInt()
            layout.y = step.y.toInt()
            updatePetWindowLayout(view, layout)
            if (step.settled) {
                player?.play("LANDING", reason = "pet_overlay_landing", force = true, immediate = true)
                if (step.hardLanding) player?.queueAfterCurrent("DIZZY")
                // A throw or gravity landing never creates edge docking. Only
                // a gentle user drag release near an edge may do that.
                setDockedEdge("")
                persistPosition()
                return
            }
            handler.postDelayed(this, 16L)
        }
    }

    private val autonomyTick = object : Runnable {
        override fun run() {
            runAutonomyTick()
            if (root?.isAttachedToWindow == true) {
                handler.postDelayed(this, AUTONOMY_TICK_MS)
            }
        }
    }

    private val autonomousMoveTick = object : Runnable {
        override fun run() {
            val layout = params ?: return finishAutonomousMove(resetToIdle = false)
            val view = root ?: return finishAutonomousMove(resetToIdle = false)
            val animation = player ?: return finishAutonomousMove(resetToIdle = false)
            val now = SystemClock.uptimeMillis()
            if (!ambientAllowed() ||
                !mobilityEnabled() ||
                animation.currentActionId != autonomousMoveActionId ||
                now >= autonomousMoveEndAtMs
            ) {
                finishAutonomousMove(
                    resetToIdle = animation.currentActionId == autonomousMoveActionId,
                )
                return
            }
            val limits = logicalLimits(activeArea(layout), layout)
            val dx = autonomousMoveTargetX - layout.x
            val dy = autonomousMoveTargetY - layout.y
            val distance = hypot(dx.toDouble(), dy.toDouble())
            if (distance <= 0.5) {
                finishAutonomousMove(resetToIdle = true)
                return
            }
            val step = context.resources.displayMetrics.density.toDouble() *
                AUTONOMOUS_MOVE_SPEED_DP_PER_SECOND *
                (AUTONOMOUS_MOVE_TICK_MS / 1_000.0)
            val nextX: Int
            val nextY: Int
            if (distance <= step) {
                nextX = autonomousMoveTargetX
                nextY = autonomousMoveTargetY
            } else {
                nextX = (layout.x + dx / distance * step).roundToInt()
                nextY = (layout.y + dy / distance * step).roundToInt()
            }
            val boundedX = nextX.coerceIn(limits.minX, limits.maxX)
            val boundedY = nextY.coerceIn(limits.minY, limits.maxY)
            if (boundedX == layout.x && boundedY == layout.y) {
                finishAutonomousMove(resetToIdle = true)
                return
            }
            layout.x = boundedX
            layout.y = boundedY
            updatePetWindowLayout(view, layout)
            if (layout.x == autonomousMoveTargetX && layout.y == autonomousMoveTargetY) {
                finishAutonomousMove(resetToIdle = true)
            } else {
                handler.postDelayed(this, AUTONOMOUS_MOVE_TICK_MS)
            }
        }
    }

    fun attach(): Boolean {
        if (root?.isAttachedToWindow == true) return true
        // A touchable application overlay obscures other apps even outside its
        // input region on Android 12+. Accessibility overlays are trusted by
        // the input dispatcher; one surface owns both drawing and idle mask.
        val trustedManager = AccessibilityBridgeService.petVisualWindowManager()
        entryWindowManager = trustedManager ?: windowManager
        CompanionRuntimeState.recordPetRender("attach trusted=${trustedManager != null}")
        migrateLegacyMotionMode()
        val manifest = PetSkinManifest.load(context.assets)
        val frameCache = PetFrameCache(context.assets)
        val petView = PetFrameView(context)
        val container = FrameLayout(context).apply {
            clipChildren = false
            clipToPadding = false
            setBackgroundColor(Color.TRANSPARENT)
        }
        container.addView(
            petView,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ),
        )
        val size = normalizedSize(prefs.getString(KEY_PET_SIZE, PET_SIZE_MEDIUM))
        val unread = TextView(context).apply {
            textSize = 10f
            gravity = Gravity.CENTER
            setTextColor(Color.WHITE)
            background = rounded(Color.rgb(229, 69, 96), 999f)
            elevation = dp(8).toFloat()
            visibility = View.GONE
        }
        container.addView(
            unread,
            FrameLayout.LayoutParams(dp(22), dp(22)).apply {
                gravity = Gravity.TOP or Gravity.END
                setMargins(
                    0,
                    dp(PetOverlaySizing.badgeTopDp(size)),
                    dp(PetOverlaySizing.badgeEndDp(size)),
                    0,
                )
            },
        )

        val windowPx = dp(windowDp(size))
        val calibration = PetExperimentalCalibration.load(prefs)
        val paddingY = if (trustedManager != null) experimentalPadding(windowPx, calibration) else 0
        val visualWidthPx = if (trustedManager != null)
            maxOf(dp(PetOverlaySizing.visualWidthDp(size)), windowPx + paddingY * 2) else windowPx
        val visualHeightPx = windowPx + paddingY * 2
        val paddingX = (visualWidthPx - windowPx) / 2
        val safe = menuSafeArea()
        val defaultX = (safe.right - windowPx - paddingX).coerceAtLeast(safe.left - paddingX)
        val defaultY = (safe.top + safe.height / 3 - paddingY).coerceAtMost(
            (safe.bottom - visualHeightPx).coerceAtLeast(safe.top),
        )
        val layout = WindowManager.LayoutParams(
            visualWidthPx,
            visualHeightPx,
            if (trustedManager != null) WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY
                else overlayWindowType,
            WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            val storedX = prefs.getInt(KEY_PET_X, defaultX)
            x = if (prefs.contains(KEY_PET_X) &&
                prefs.getBoolean(KEY_STANDING_TOUCH_WINDOW_RESTORED, false) &&
                !prefs.getBoolean(KEY_ALPHA_WIDE_WINDOW_RESTORED, false)) {
                storedX - paddingX
            } else storedX
            val storedY = prefs.getInt(KEY_PET_Y, defaultY)
            y = if (prefs.contains(KEY_PET_Y) &&
                prefs.getBoolean(KEY_STANDING_TOUCH_WINDOW_RESTORED, false) &&
                !prefs.getBoolean(KEY_ALPHA_WIDE_WINDOW_RESTORED, false)) {
                storedY - paddingY
            } else storedY
        }
        logicalWindowPx = windowPx
        visualPaddingX = paddingX
        visualPaddingY = paddingY
        clamp(layout)
        enforceDockedAxis(layout)
        (unread.layoutParams as FrameLayout.LayoutParams).let { badgeLayout ->
            badgeLayout.setMargins(
                0, paddingY + dp(PetOverlaySizing.badgeTopDp(size)),
                paddingX + dp(PetOverlaySizing.badgeEndDp(size)), 0,
            )
            unread.layoutParams = badgeLayout
        }
        experimentalCalibration = calibration
        petView.setExperimentalCalibration(calibration)
        petView.setOverflowGeometry(windowPx, paddingX, paddingY)
        frameCache.setExperimentalColors(calibration.gamma, calibration.saturation, calibration.blackPoint, calibration.whitePoint)
        val animation = PetAnimationPlayer(
            manifest = manifest,
            cache = frameCache,
            onSnapshot = { snapshot ->
                refreshExperimentalCalibration(frameCache, petView)
                petView.showSnapshot(snapshot)
            },
            onActionChanged = { action, phase ->
                if (action.id == "IDLE" && phase == PetAnimationPhase.BODY) {
                    activeAutonomyAction = null
                    handler.post { reconcileConversationAction("idle_resumed") }
                }
            },
        )
        animation.setTargetHeight(assetHeight(size))
        attachTouch(container, animation)

        return runCatching {
            entryWindowManager.addView(container, layout)
            container.addOnLayoutChangeListener { changed, left, top, right, bottom,
                    oldLeft, oldTop, oldRight, oldBottom ->
                if (right - left != oldRight - oldLeft || bottom - top != oldBottom - oldTop) {
                    applyStandingTouchRegion(changed)
                }
            }
            root = container
            params = layout
            badge = unread
            cache = frameCache
            player = animation
            installStandingReference(petView, manifest, frameCache, size)
            container.post { applyStandingTouchRegion(container) }
            animation.start()
            val autonomyStartedAtMs = SystemClock.uptimeMillis()
            scheduleNextAmbient(autonomyStartedAtMs)
            scheduleNextBlink(autonomyStartedAtMs)
            handler.removeCallbacks(autonomyTick)
            handler.postDelayed(autonomyTick, AUTONOMY_TICK_MS)
            lastMotionArea = activeArea(layout)
            prefs.edit().putBoolean(KEY_ALPHA_WIDE_WINDOW_RESTORED, true).apply()
            updateTouchRegionStatus(layout)
            persistPosition()
            true
        }.getOrElse {
            animation.stop()
            frameCache.clear()
            if (container.isAttachedToWindow) runCatching { entryWindowManager.removeViewImmediate(container) }
            root = null
            params = null
            badge = null
            cache = null
            player = null
            false
        }
    }

    fun setVisible(visible: Boolean) {
        val view = root ?: return
        if ((view.visibility == View.VISIBLE) == visible) return
        view.visibility = if (visible) View.VISIBLE else View.GONE
        player?.setPaused(!visible)
        handler.removeCallbacks(autonomyTick)
        handler.removeCallbacks(physicsTick)
        if (!visible) {
            // Screen-off/system hiding removes the autonomous movement tick. Reset
            // its looping WALKING/STROLLING program as well, otherwise unlock
            // resumes a visual action that no longer owns a movement task.
            cancelAutonomyPlayback(resetToIdle = true)
            closeOptions(resumeMotion = false)
        } else {
            val resumedAtMs = SystemClock.uptimeMillis()
            handler.postDelayed(autonomyTick, AUTONOMY_TICK_MS)
            if (physics.active) {
                physicsLastAtMs = resumedAtMs
                handler.post(physicsTick)
            }
            scheduleNextAmbient(resumedAtMs)
            scheduleNextBlink(resumedAtMs)
            reconcileConversationAction("pet_visible")
            resumeFallIfPending()
        }
    }

    /** Re-adds the pet after the chat window so same-type overlays keep the pet on top. */
    fun bringToFront(): Boolean {
        val view = root ?: return false
        val layout = params ?: return false
        if (!view.isAttachedToWindow) return false
        // Accessibility overlays already sit above the application chat
        // window. Reparenting a Surface here can leave a frozen OEM snapshot.
        if (layout.type == WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY) return true
        return runCatching {
            layout.flags = layout.flags or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
            entryWindowManager.removeViewImmediate(view)
            entryWindowManager.addView(view, layout)
            touchSurface = null
            touchRegionSize = null
            view.post { applyStandingTouchRegion(view) }
            true
        }.getOrElse { false }
    }

    fun setConversationCue(value: String) {
        val normalized = when (value) {
            PetConversationPolicy.THINKING -> PetConversationPolicy.THINKING
            PetConversationPolicy.TALKING -> PetConversationPolicy.TALKING
            else -> PetConversationPolicy.IDLE
        }
        if (conversationCue == normalized) return
        conversationCue = normalized
        noteUserActivity()
        if (normalized != PetConversationPolicy.IDLE) {
            cancelAutonomyPlayback(resetToIdle = true)
            if (PetExperimentalClips.isExperimental(player?.currentActionId.orEmpty())) {
                player?.resetToIdle("pet_conversation_preempts_new_clip")
            }
        }
        reconcileConversationAction("conversation_$normalized")
    }

    fun setAutonomySnapshot(value: Any?) {
        autonomySnapshot = PetAutonomySnapshot.fromChannel(value)
        ambientActionBag.clear()
        if (!autonomySnapshot.enabled && player?.currentActionId == "SLEEPING") {
            cancelAutonomyPlayback(resetToIdle = true)
        }
    }

    fun setAutonomySuppressed(value: Boolean) {
        if (autonomySuppressed == value) return
        autonomySuppressed = value
        noteUserActivity()
        if (value) cancelAutonomyPlayback(resetToIdle = true)
    }

    fun setUnread(count: Int) {
        val safe = count.coerceAtLeast(0)
        badge?.apply {
            visibility = if (safe == 0) View.GONE else View.VISIBLE
            text = if (safe > 99) "99+" else safe.toString()
        }
    }

    fun resize(size: String) {
        cancelAutonomyPlayback(resetToIdle = true)
        val normalized = normalizedSize(size)
        prefs.edit().putString(KEY_PET_SIZE, normalized).apply()
        val layout = params ?: return
        val view = root ?: return
        val oldCenterX = layout.x + visualPaddingX + logicalWindowPx / 2
        val oldLogicalBottom = layout.y + visualPaddingY + logicalWindowPx
        val nextHeight = dp(windowDp(normalized))
        val trusted = layout.type == WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY
        val nextPaddingY = if (trusted) experimentalPadding(nextHeight, experimentalCalibration) else 0
        val nextWidth = if (trusted)
            maxOf(dp(PetOverlaySizing.visualWidthDp(normalized)), nextHeight + nextPaddingY * 2) else nextHeight
        val nextPaddingX = (nextWidth - nextHeight) / 2
        layout.width = nextWidth
        layout.height = nextHeight + nextPaddingY * 2
        layout.x = oldCenterX - nextHeight / 2 - nextPaddingX
        layout.y = oldLogicalBottom - nextHeight - nextPaddingY
        logicalWindowPx = nextHeight
        visualPaddingX = nextPaddingX
        visualPaddingY = nextPaddingY
        clamp(layout)
        enforceDockedAxis(layout)
        player?.setTargetHeight(assetHeight(normalized))
        (view.getChildAt(0) as? PetFrameView)?.let { petView ->
            petView.setOverflowGeometry(nextHeight, nextPaddingX, nextPaddingY)
            val manifest = PetSkinManifest.load(context.assets)
            cache?.let { installStandingReference(petView, manifest, it, normalized) }
        }
        layout.flags = layout.flags or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
        touchSurface = null
        touchRegionSize = null
        badge?.let { unread ->
            (unread.layoutParams as? FrameLayout.LayoutParams)?.let { badgeLayout ->
                badgeLayout.setMargins(
                    0,
                    nextPaddingY + dp(PetOverlaySizing.badgeTopDp(normalized)),
                    nextPaddingX + dp(PetOverlaySizing.badgeEndDp(normalized)),
                    0,
                )
                unread.layoutParams = badgeLayout
            }
        }
        updatePetWindowLayout(view, layout)
        view.post { applyStandingTouchRegion(view) }
        persistPosition()
        if (optionsRoot != null) repositionOptions()
    }

    fun onConfigurationChanged() {
        cancelAutonomyPlayback(resetToIdle = true)
        val layout = params ?: return
        val view = root ?: return
        val old = lastMotionArea
        val oldLimits = old?.let { logicalLimits(it, layout) }
        val oldFractionX = oldLimits?.fractionX(layout.x) ?: 0.5f
        val oldFractionY = oldLimits?.fractionY(layout.y) ?: 0.5f
        val edge = dockedEdge()
        val next = activeArea(layout)
        val nextLimits = logicalLimits(next, layout)
        layout.x = nextLimits.xAt(oldFractionX)
        layout.y = nextLimits.yAt(oldFractionY)
        if (hasActiveDock()) {
            when (edge) {
                EDGE_LEFT -> layout.x = nextLimits.minX
                EDGE_RIGHT -> layout.x = nextLimits.maxX
                EDGE_TOP -> layout.y = nextLimits.minY
                EDGE_BOTTOM -> layout.y = nextLimits.maxY
            }
        }
        clamp(layout)
        lastMotionArea = next
        updatePetWindowLayout(view, layout)
        persistPosition()
        if (optionsRoot != null) repositionOptions()
    }

    fun release(removeRoot: Boolean) {
        touchSurface = null
        touchRegionSize = null
        touchInputStatus = "system_rect"
        touchRegionStatus = "not_attached"
        CompanionRuntimeState.overlayPetTouchRegion = touchRegionStatus
        handler.removeCallbacks(longPress)
        handler.removeCallbacks(physicsTick)
        handler.removeCallbacks(autonomyTick)
        handler.removeCallbacks(autonomousMoveTick)
        pendingSingleTap?.let(handler::removeCallbacks)
        pendingSingleTap = null
        pendingLightLanding?.let(handler::removeCallbacks)
        pendingLightLanding = null
        physics.cancel()
        closeOptions(resumeMotion = false)
        player?.stop()
        cache?.clear()
        if (removeRoot) root?.let { runCatching { entryWindowManager.removeViewImmediate(it) } }
        root = null
        params = null
        badge = null
        player = null
        cache = null
    }

    /** System-cover retirement must remove a trusted root with its owning manager. */
    fun removeRootWindow(view: View): Boolean = runCatching {
        entryWindowManager.removeViewImmediate(view)
        true
    }.getOrElse { !view.isAttachedToWindow && view.parent == null }

    private fun attachTouch(view: View, animation: PetAnimationPlayer) {
        view.setOnTouchListener { _, event ->
            val layout = params ?: return@setOnTouchListener false
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    // The system input dispatcher already applied the fixed idle alpha region.
                    onTouchActivity("pet_down")
                    noteUserActivity()
                    cancelAutonomyPlayback(resetToIdle = true)
                    pendingLightLanding?.let(handler::removeCallbacks)
                    pendingLightLanding = null
                    gravityResumePending = gravityResumePending || physics.active
                    physics.cancel()
                    handler.removeCallbacks(physicsTick)
                    closeOptions(resumeMotion = false)
                    pressRawX = event.rawX
                    pressRawY = event.rawY
                    val now = SystemClock.uptimeMillis()
                    doubleTapCandidate = lastTapAtMs > 0L &&
                        now - lastTapAtMs <= ViewConfiguration.getDoubleTapTimeout() &&
                        hypot(event.rawX - lastTapRawX, event.rawY - lastTapRawY) <= dp(28)
                    if (doubleTapCandidate) {
                        pendingSingleTap?.let(handler::removeCallbacks)
                        pendingSingleTap = null
                    }
                    startWindowX = layout.x
                    startWindowY = layout.y
                    dragging = false
                    longPressHandled = false
                    pressedRegion = PetTouchRegions.classify(
                        event.x - (view.width - logicalWindowPx) / 2f,
                        event.y - visualPaddingY,
                        logicalWindowPx, logicalWindowPx,
                    )
                    samples.clear()
                    addSample(event.rawX, event.rawY)
                    if (!experimentalClipsEnabled() && pressedRegion in setOf("head", "face")) {
                        handler.postDelayed(longPress, LONG_PRESS_MS)
                    }
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    onTouchActivity("pet_move")
                    val dx = event.rawX - pressRawX
                    val dy = event.rawY - pressRawY
                    addSample(event.rawX, event.rawY)
                    if (!dragging && abs(dx) + abs(dy) > dp(6)) {
                        dragging = true
                        gravityResumePending = false
                        setDockedEdge("")
                        if (doubleTapCandidate) lastTapAtMs = 0L
                        doubleTapCandidate = false
                        handler.removeCallbacks(longPress)
                        pendingSingleTap?.let(handler::removeCallbacks)
                        pendingSingleTap = null
                        animation.play(
                            "DRAGGING",
                            reason = "pet_overlay_drag_start",
                            force = true,
                            immediate = true,
                        )
                    }
                    if (dragging) {
                        layout.x = startWindowX + dx.toInt()
                        layout.y = startWindowY + dy.toInt()
                        clamp(layout)
                        if (abs(dx) > dp(10)) animation.setDirection(if (dx < 0f) "left" else "right")
                        updatePetWindowLayout(view, layout)
                    }
                    true
                }
                MotionEvent.ACTION_UP -> {
                    onTouchActivity("pet_up")
                    handler.removeCallbacks(longPress)
                    addSample(event.rawX, event.rawY)
                    if (dragging) {
                        val release = releaseGesture()
                        dragging = false
                        gravityResumePending = false
                        handleDragRelease(layout, animation, release)
                    } else if (doubleTapCandidate && !longPressHandled) {
                        lastTapAtMs = 0L
                        doubleTapCandidate = false
                        showOptions()
                    } else if (!longPressHandled) {
                        scheduleTap(event.rawX, event.rawY, pressedRegion)
                    } else {
                        resumeFallIfPending(delayMs = 420L)
                    }
                    samples.clear()
                    true
                }
                MotionEvent.ACTION_CANCEL -> {
                    onTouchActivity("pet_cancel")
                    handler.removeCallbacks(longPress)
                    dragging = false
                    doubleTapCandidate = false
                    samples.clear()
                    clamp(layout)
                    updatePetWindowLayout(view, layout)
                    persistPosition()
                    animation.resetToIdle("pet_overlay_cancel")
                    resumeFallIfPending()
                    true
                }
                else -> false
            }
        }
    }

    private fun scheduleTap(rawX: Float, rawY: Float, region: String) {
        val now = SystemClock.uptimeMillis()
        val closeToPrevious = hypot(rawX - lastTapRawX, rawY - lastTapRawY) <= dp(28)
        if (lastTapAtMs > 0L &&
            now - lastTapAtMs <= ViewConfiguration.getDoubleTapTimeout() &&
            closeToPrevious
        ) {
            pendingSingleTap?.let(handler::removeCallbacks)
            pendingSingleTap = null
            lastTapAtMs = 0L
            showOptions()
            return
        }
        lastTapAtMs = now
        lastTapRawX = rawX
        lastTapRawY = rawY
        val task = Runnable {
            if (lastTapAtMs != now) return@Runnable
            lastTapAtMs = 0L
            reactToSingleTap(region)
        }
        pendingSingleTap = task
        handler.postDelayed(task, ViewConfiguration.getDoubleTapTimeout().toLong())
    }

    private fun reactToSingleTap(region: String) {
        val animation = player ?: return
        if (experimentalClipsEnabled()) {
            if (experimentalClickDeck.isEmpty()) {
                experimentalClickDeck.addAll(PetExperimentalClips.CLICKS.shuffled(ambientRandom))
            }
            animation.play(
                experimentalClickDeck.removeFirst(),
                reason = "pet_clip_test_tap",
                force = true,
                restartIfSame = true,
            )
            resumeFallIfPending(delayMs = 420L)
            return
        }
        if (region == "head") {
            animation.play("HEAD_PAT", reason = "pet_overlay_head_pat", force = true)
            resumeFallIfPending(delayMs = 420L)
            return
        }
        val now = SystemClock.uptimeMillis()
        while (recentPokes.isNotEmpty() && now - recentPokes.first() > REPEATED_POKE_WINDOW_MS) {
            recentPokes.removeFirst()
        }
        recentPokes.addLast(now)
        if (recentPokes.size >= 3) {
            animation.play("ANGRY", reason = "pet_overlay_repeated_poke", force = true)
            recentPokes.clear()
        } else if (region == "tail") {
            animation.play("TAIL_REACT", reason = "pet_overlay_tail_touch", force = true)
        } else {
            animation.play("POKE_REACT", reason = "pet_overlay_poke_$region", force = true)
        }
        resumeFallIfPending(delayMs = 420L)
    }

    private fun showOptions() {
        noteUserActivity()
        cancelAutonomyPlayback(resetToIdle = true)
        if (optionsRoot != null) {
            closeOptions(resumeMotion = true)
            return
        }
        val currentMode = motionMode()
        val currentMobility = mobilityMode()
        val content = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(8), dp(8), dp(8), dp(8))
            addView(menuHeader("桌宠选项") { closeOptions(resumeMotion = true) })
            addView(optionButton("打开聊天") {
                closeOptions(resumeMotion = false)
                onOpenChat()
            })
            addView(LinearLayout(context).apply {
                orientation = LinearLayout.HORIZONTAL
                val sizes = this
                val selectedSize = normalizedSize(prefs.getString(KEY_PET_SIZE, PET_SIZE_MEDIUM))
                listOf(
                    PET_SIZE_SMALL to "小",
                    PET_SIZE_MEDIUM to "中",
                    PET_SIZE_LARGE to "大",
                ).forEachIndexed { index, (value, label) ->
                    val button = optionButton(label) {
                        resize(value)
                        for (i in 0 until sizes.childCount) sizes.getChildAt(i).isSelected = i == index
                    }
                    button.isSelected = selectedSize == value
                    addView(button, LinearLayout.LayoutParams(0, dp(42), 1f))
                }
            })
            addView(optionButton("切换为悬浮球") {
                closeOptions(resumeMotion = false)
                onSwitchToBubble()
            })
            addView(optionButton(selectedLabel("新版动画", experimentalClipsEnabled())) {
                prefs.edit().putBoolean(
                    PetExperimentalClips.PREF_KEY,
                    !experimentalClipsEnabled(),
                ).apply()
                ambientActionBag.clear()
                cancelAutonomyPlayback(resetToIdle = true)
                player?.resetToIdle("pet_animation_mode_changed")
                closeOptions(resumeMotion = true)
            })
            addView(sectionLabel("自主行动"))
            addView(LinearLayout(context).apply {
                orientation = LinearLayout.HORIZONTAL
                listOf(
                    PetMobilityPolicy.MOBILE to "移动",
                    PetMobilityPolicy.STATIONARY to "原地",
                ).forEach { (value, label) ->
                    addView(
                        optionButton(selectedLabel(label, currentMobility == value)) {
                            setMobilityMode(value)
                            closeOptions(resumeMotion = false)
                        },
                        LinearLayout.LayoutParams(0, dp(42), 1f),
                    )
                }
            })
            addView(sectionLabel("活动范围"))
            addView(optionButton(selectedLabel("自由模式", currentMode == PetMotionPolicy.FREE)) {
                setMotionMode(PetMotionPolicy.FREE)
                closeOptions(resumeMotion = false)
            })
            addView(sectionLabel("半屏模式"))
            addView(LinearLayout(context).apply {
                orientation = LinearLayout.HORIZONTAL
                listOf(
                    PetMotionPolicy.HALF_TOP to "上",
                    PetMotionPolicy.HALF_BOTTOM to "下",
                    PetMotionPolicy.HALF_LEFT to "左",
                    PetMotionPolicy.HALF_RIGHT to "右",
                ).forEach { (value, label) ->
                    addView(
                        optionButton(selectedLabel(label, currentMode == value)) {
                            setMotionMode(value)
                            closeOptions(resumeMotion = false)
                        },
                        LinearLayout.LayoutParams(0, dp(42), 1f),
                    )
                }
            })
        }
        val panel = ScrollView(context).apply {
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
            dp(190),
            dp(190),
            overlayWindowType,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT,
        ).apply { gravity = Gravity.TOP or Gravity.START }
        optionsRoot = panel
        optionsParams = layout
        repositionOptions()
        runCatching { windowManager.addView(panel, layout) }.onFailure {
            optionsRoot = null
            optionsParams = null
            resumeFallIfPending()
        }
    }

    private fun repositionOptions() {
        val panel = optionsRoot ?: return
        val menu = optionsParams ?: return
        val pet = params ?: return
        val safe = menuSafeArea()
        menu.x = if (pet.x + pet.width + menu.width <= safe.right) {
            pet.x + pet.width
        } else {
            (pet.x - menu.width).coerceAtLeast(safe.left)
        }
        menu.y = pet.y.coerceIn(safe.top, (safe.bottom - menu.height).coerceAtLeast(safe.top))
        if (panel.isAttachedToWindow) runCatching { windowManager.updateViewLayout(panel, menu) }
    }

    private fun closeOptions(resumeMotion: Boolean = false) {
        optionsRoot?.let { runCatching { windowManager.removeViewImmediate(it) } }
        optionsRoot = null
        optionsParams = null
        if (resumeMotion) resumeFallIfPending()
    }

    private fun menuHeader(title: String, action: () -> Unit): LinearLayout =
        LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            addView(TextView(context).apply {
                text = title
                textSize = 13f
                gravity = Gravity.CENTER
                setTextColor(Color.WHITE)
            }, LinearLayout.LayoutParams(0, dp(34), 1f))
            addView(TextView(context).apply {
                text = "×"
                textSize = 19f
                gravity = Gravity.CENTER
                setTextColor(Color.WHITE)
                background = rounded(Color.rgb(69, 59, 88), 999f)
                setOnClickListener { action() }
            }, LinearLayout.LayoutParams(dp(30), dp(30)))
        }

    private fun sectionLabel(label: String): TextView = TextView(context).apply {
        text = label
        textSize = 10f
        gravity = Gravity.CENTER_VERTICAL
        setTextColor(CompanionNativeStyle.accent)
        setPadding(dp(4), 0, 0, 0)
        layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, dp(25))
    }

    private data class Option(val label: String, val selected: Boolean)

    private fun selectedLabel(label: String, selected: Boolean) = Option(label, selected)

    private fun optionButton(option: Option, action: () -> Unit): Button =
        optionButton(if (option.selected) "✓ ${option.label}" else option.label, action).apply {
            isSelected = option.selected
        }

    private fun resumeFallIfPending(delayMs: Long = 0L) {
        if (!gravityResumePending) return
        val task = Runnable {
            if (!gravityResumePending || root?.visibility != View.VISIBLE) return@Runnable
            val layout = params ?: return@Runnable
            gravityResumePending = false
            player?.play(
                "FALLING",
                reason = "pet_overlay_resume_fall",
                force = true,
                immediate = true,
            )
            physics.launch(layout.x.toFloat(), layout.y.toFloat(), 0f, 0f)
            physicsLastAtMs = 0L
            handler.post(physicsTick)
        }
        if (delayMs > 0L) handler.postDelayed(task, delayMs) else handler.post(task)
    }

    private fun dockToNearestEdge() {
        val layout = params ?: return
        val view = root ?: return
        val limits = logicalLimits(activeArea(layout), layout)
        val edge = PetEdgeDockPolicy.choose(
            leftDistance = abs(layout.x - limits.minX),
            rightDistance = abs(limits.maxX - layout.x),
            topDistance = abs(layout.y - limits.minY),
            bottomDistance = abs(limits.maxY - layout.y),
            captureRange = edgeCaptureRange(),
        )
        when (edge) {
            EDGE_LEFT -> layout.x = limits.minX
            EDGE_RIGHT -> layout.x = limits.maxX
            EDGE_TOP -> layout.y = limits.minY
            else -> layout.y = limits.maxY
        }
        setDockedEdge(edge)
        clamp(layout)
        updatePetWindowLayout(view, layout)
        persistPosition()
        playLightLanding("pet_overlay_edge_dock")
    }

    private fun setMotionMode(value: String) {
        cancelAutonomyPlayback(resetToIdle = true)
        val previous = motionMode()
        val normalized = PetMotionPolicy.normalized(value)
        prefs.edit().putString(KEY_PET_MOTION_MODE, normalized).apply()
        pendingLightLanding?.let(handler::removeCallbacks)
        pendingLightLanding = null
        gravityResumePending = false
        physics.cancel()
        handler.removeCallbacks(physicsTick)
        if (PetMotionPolicy.isHalf(normalized) || PetMotionPolicy.isHalf(previous)) {
            setDockedEdge("")
        }
        val layout = params ?: return
        val view = root ?: return
        val oldX = layout.x
        val oldY = layout.y
        clamp(layout)
        enforceDockedAxis(layout)
        updatePetWindowLayout(view, layout)
        persistPosition()
        if (layout.x != oldX || layout.y != oldY) {
            playLightLanding("pet_overlay_mode_clamp")
        }
    }

    private fun motionMode(): String = PetMotionPolicy.normalized(
        prefs.getString(KEY_PET_MOTION_MODE, PetMotionPolicy.FREE),
    )

    private fun migrateLegacyMotionMode() {
        if (prefs.getString(KEY_PET_MOTION_MODE, PetMotionPolicy.FREE) ==
            PetMotionPolicy.EDGE
        ) {
            prefs.edit().putString(KEY_PET_MOTION_MODE, PetMotionPolicy.FREE).apply()
        }
    }

    private fun mobilityMode(): String = PetMobilityPolicy.normalized(
        prefs.getString(KEY_PET_MOBILITY_MODE, PetMobilityPolicy.MOBILE),
    )

    private fun mobilityEnabled(): Boolean =
        mobilityMode() == PetMobilityPolicy.MOBILE

    private fun setMobilityMode(value: String) {
        val normalized = PetMobilityPolicy.normalized(value)
        prefs.edit().putString(KEY_PET_MOBILITY_MODE, normalized).apply()
        ambientActionBag.clear()
        ambientNonMoveStreak = 0
        lastAmbientActionId = ""
        if (normalized == PetMobilityPolicy.STATIONARY) {
            cancelAutonomyPlayback(resetToIdle = true)
        }
        scheduleNextAmbient(SystemClock.uptimeMillis())
    }

    private fun setDockedEdge(value: String) {
        prefs.edit().putString(KEY_PET_DOCK_EDGE, value).apply()
    }

    private fun dockedEdge(): String = prefs.getString(KEY_PET_DOCK_EDGE, "").orEmpty()

    private fun hasActiveDock(): Boolean =
        motionMode() == PetMotionPolicy.FREE &&
            dockedEdge() in setOf(EDGE_LEFT, EDGE_RIGHT, EDGE_TOP, EDGE_BOTTOM)

    private fun handleDragRelease(
        layout: WindowManager.LayoutParams,
        animation: PetAnimationPlayer,
        release: ReleaseGesture,
    ) {
        val mode = motionMode()
        if (PetMotionPolicy.shouldDockAfterUserDrag(
                mode = mode,
                isThrow = release.isThrow,
                nearEdge = isNearAnyEdge(layout),
            )
        ) {
            dockToNearestEdge()
            return
        }
        if (!release.isThrow) {
            setDockedEdge("")
            persistPosition()
            playLightLanding("pet_overlay_light_place")
            return
        }
        setDockedEdge("")
        animation.play(
            "FALLING",
            reason = "pet_overlay_throw",
            force = true,
            immediate = true,
        )
        physics.launch(
            layout.x.toFloat(),
            layout.y.toFloat(),
            if (release.isThrow) release.velocityX else 0f,
            if (release.isThrow) release.velocityY else 0f,
        )
        physicsLastAtMs = 0L
        handler.post(physicsTick)
    }

    private fun isNearAnyEdge(layout: WindowManager.LayoutParams): Boolean {
        val limits = logicalLimits(activeArea(layout), layout)
        return minOf(
            abs(layout.x - limits.minX),
            abs(limits.maxX - layout.x),
            abs(layout.y - limits.minY),
            abs(limits.maxY - layout.y),
        ) <= edgeCaptureRange()
    }

    private fun edgeCaptureRange(): Int = maxOf(
        dp(EDGE_CAPTURE_DP),
        (logicalWindowPx * 0.10f).toInt(),
    )

    private fun playLightLanding(reason: String) {
        pendingLightLanding?.let(handler::removeCallbacks)
        player?.play("FALLING", reason = reason, force = true, immediate = true)
        val task = Runnable {
            pendingLightLanding = null
            player?.play("LANDING", reason = "${reason}_landing", force = true, immediate = true)
        }
        pendingLightLanding = task
        handler.postDelayed(task, LIGHT_LANDING_DELAY_MS)
    }

    private fun reconcileConversationAction(reason: String) {
        if (root?.visibility != View.VISIBLE || dragging || physics.active) return
        val animation = player ?: return
        val current = animation.currentActionId
        val desired = PetConversationPolicy.actionFor(conversationCue)
        if (desired == null) {
            if (current in CONVERSATION_ACTIONS) {
                animation.resetToIdle("${reason}_idle")
            }
            return
        }
        if (current == desired) return
        if (current == "IDLE" || current in CONVERSATION_ACTIONS) {
            animation.play(
                desired,
                reason = reason,
                force = true,
                // A standalone utterance may be shorter than the thinking exit clip.
                immediate = desired == "TALKING" || current == "TALKING",
            )
        }
    }

    private fun runAutonomyTick() {
        val animation = player ?: return
        if (!ambientAllowed()) return
        val now = SystemClock.uptimeMillis()
        if (animation.currentActionId == "SLEEPING") {
            if (!autonomySnapshot.enabled ||
                (autonomySnapshot.mood != "sleepy" &&
                    autonomySnapshot.dominantDrive != "fatigue")
            ) {
                cancelAutonomyPlayback(resetToIdle = true)
            }
            return
        }
        if (animation.currentActionId != "IDLE" || activeAutonomyAction != null) return

        val idleMs = (now - lastUserActivityAtMs).coerceAtLeast(0L)
        val semanticDecision = PetAutonomyPolicy.chooseSemantic(
            snapshot = autonomySnapshot,
            idleMs = idleMs,
            semanticReady = now - lastSemanticActionAtMs >= SEMANTIC_ACTION_COOLDOWN_MS,
            mobilityEnabled = mobilityEnabled(),
        )?.takeIf { !experimentalClipsEnabled() ||
            it.actionId == "YAWNING" || it.actionId == "STROLLING" }
        if (semanticDecision != null) {
            if (playAutonomyDecision(semanticDecision, now)) {
                lastSemanticActionAtMs = now
            }
            return
        }

        if (now >= nextBlinkAtMs) {
            scheduleNextBlink(now)
            playAutonomyDecision(
                PetAutonomyDecision(actionId = "BLINK", semantic = false),
                now,
            )
            return
        }

        if (idleMs < PetAutonomyPolicy.MIN_AMBIENT_IDLE_MS || now < nextAmbientActionAtMs) return
        val actionId = nextAmbientAction()
        scheduleNextAmbient(now)
        playAutonomyDecision(
            PetAutonomyDecision(actionId = actionId, semantic = false),
            now,
        )
    }

    private fun playAutonomyDecision(
        decision: PetAutonomyDecision,
        now: Long,
    ): Boolean {
        val animation = player ?: return false
        if (decision.actionId == "STROLLING") {
            if (startAutonomousMove(now)) return true
            val fallback = if (experimentalClipsEnabled()) nextExperimentalAmbientClip() else "GLANCE"
            activeAutonomyAction = fallback
            val accepted = animation.play(fallback, reason = "pet_autonomy_no_movement_room")
            if (!accepted) activeAutonomyAction = null
            return accepted
        }
        activeAutonomyAction = decision.actionId
        val accepted = animation.play(
            decision.actionId,
            reason = "pet_autonomy_${decision.actionId.lowercase()}",
        )
        if (!accepted) {
            activeAutonomyAction = null
            return false
        }
        if (decision.queueSleepAfter) animation.queueAfterCurrent("SLEEPING")
        return true
    }

    private fun nextAmbientAction(): String {
        if (ambientActionBag.isEmpty()) {
            val candidates = PetAmbientActionPolicy.candidates(
                snapshot = autonomySnapshot,
                mobilityEnabled = mobilityEnabled(),
                experimentalClips = experimentalClipsEnabled(),
                experimentalIds = nextExperimentalAmbientBatch(),
            )
            ambientActionBag.addAll(candidates.shuffled(ambientRandom))
        }

        val forceMovement = mobilityEnabled() &&
            (lastAmbientActionId.isBlank() || ambientNonMoveStreak >= MAX_NON_MOVE_STREAK)
        var action = if (forceMovement && ambientActionBag.remove("STROLLING")) {
            "STROLLING"
        } else {
            ambientActionBag.removeFirstOrNull() ?: "GLANCE"
        }
        if (action == lastAmbientActionId && ambientActionBag.isNotEmpty()) {
            val alternate = ambientActionBag.removeFirst()
            ambientActionBag.addLast(action)
            action = alternate
        }
        if (action == "STROLLING") {
            ambientNonMoveStreak = 0
        } else {
            ambientNonMoveStreak++
        }
        lastAmbientActionId = action
        return action
    }

    private fun nextExperimentalAmbientBatch(): List<String> {
        if (!experimentalClipsEnabled()) return emptyList()
        return List(4) { nextExperimentalAmbientClip() }
    }

    private fun nextExperimentalAmbientClip(): String {
        if (experimentalAmbientDeck.isEmpty()) {
            experimentalAmbientDeck.addAll(PetExperimentalClips.IDLE.shuffled(ambientRandom))
        }
        return experimentalAmbientDeck.removeFirst()
    }

    private fun scheduleNextAmbient(now: Long) {
        nextAmbientActionAtMs = now + PetAmbientActionPolicy.nextDelayMs(
            ambientRandom.nextDouble(),
        )
    }

    private fun experimentalClipsEnabled(): Boolean =
        prefs.getBoolean(PetExperimentalClips.PREF_KEY, true)

    private fun refreshExperimentalCalibration(frameCache: PetFrameCache, view: PetFrameView) {
        val latest = PetExperimentalCalibration.load(prefs)
        if (latest == experimentalCalibration) return
        experimentalCalibration = latest
        frameCache.setExperimentalColors(latest.gamma, latest.saturation, latest.blackPoint, latest.whitePoint)
        view.setExperimentalCalibration(latest)
        if (root?.isAttachedToWindow == true) {
            resize(normalizedSize(prefs.getString(KEY_PET_SIZE, PET_SIZE_MEDIUM)))
        }
    }

    private fun experimentalPadding(logicalPx: Int, value: PetExperimentalCalibration): Int {
        val density = context.resources.displayMetrics.density
        val widthExtra = logicalPx * 0.90f * value.scale * value.widthScale * 1.075f / 2f -
            logicalPx / 2f + abs(value.xDp) * density
        val topExtra = logicalPx * 0.88f * value.scale * 1.09f * 0.92f -
            logicalPx * 0.94f + abs(value.yDp) * density
        val bottomExtra = logicalPx * 0.88f * value.scale * 1.09f * 0.08f -
            logicalPx * 0.06f + abs(value.yDp) * density
        return maxOf(dp(8), widthExtra.roundToInt(), topExtra.roundToInt(), bottomExtra.roundToInt())
    }

    /** The one wide drawing window has a fixed idle-front alpha input mask. */
    fun touchRegionStatus(): String = touchRegionStatus

    private fun installStandingReference(
        view: PetFrameView, manifest: PetSkinManifest, frameCache: PetFrameCache, size: String,
    ) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        val clip = manifest.clipFor("IDLE", assetHeight(size), "down")
        val request = ++maskRequest
        maskPending = true
        frameCache.request(clip.frames.first(), mask = true) { bitmap ->
            if (maskRequest != request || cache !== frameCache) return@request
            view.setStandingReference(PetRenderLayer(
                bitmap = bitmap,
                actionId = "IDLE", assetId = clip.assetId, frameIndex = 0,
                anchor = clip.anchor, phase = PetAnimationPhase.BODY, mirrored = false,
            ))
            maskPending = false
            val container = root ?: return@request
            container.post { applyStandingTouchRegion(container) }
        }
    }

    private fun applyStandingTouchRegion(view: View, retries: Int = 2, force: Boolean = false) {
        if (root !== view || !view.isAttachedToWindow || maskPending) return
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            disableUnmaskedInput("api_below_33")
            return
        }
        val surface = view.rootSurfaceControl
        if (surface == null || view.width <= 0 || view.height <= 0) {
            if (retries > 0) view.post { applyStandingTouchRegion(view, retries - 1) }
            else {
                disableUnmaskedInput("surface_unavailable")
            }
            return
        }
        val size = view.width to view.height
        if (!force && surface === touchSurface && size == touchRegionSize) return
        val mask = (view as? FrameLayout)?.getChildAt(0) as? PetFrameView
        val region = mask?.standingTouchRegion()
        if (region == null || region.isEmpty) {
            disableUnmaskedInput("idle_mask_empty")
        } else {
            runCatching { surface.setTouchableRegion(region) }
                .onSuccess {
                    touchSurface = surface
                    touchRegionSize = size
                    touchInputStatus = "idle_alpha:${region.bounds.width()}x${region.bounds.height()}"
                    params?.let { layout ->
                        if (layout.flags and WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE != 0) {
                            layout.flags = layout.flags and WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE.inv()
                            runCatching { entryWindowManager.updateViewLayout(view, layout) }
                                .onSuccess {
                                    // A relayout can replace the SurfaceControl on some OEMs.
                                    touchSurface = null
                                    view.post { applyStandingTouchRegion(view) }
                                }
                                .onFailure { disableUnmaskedInput("enable_failed") }
                        }
                    }
                }
                .onFailure { disableUnmaskedInput("alpha_failed:${it.javaClass.simpleName}") }
        }
        params?.let(::updateTouchRegionStatus)
    }

    private fun disableUnmaskedInput(reason: String) {
        touchSurface = null
        touchRegionSize = null
        touchInputStatus = "untouchable:$reason"
        val view = root
        params?.let { layout ->
            if (view?.isAttachedToWindow == true &&
                layout.flags and WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE == 0) {
                layout.flags = layout.flags or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
                runCatching { entryWindowManager.updateViewLayout(view, layout) }
            }
            updateTouchRegionStatus(layout)
        }
    }

    private fun updateTouchRegionStatus(layout: WindowManager.LayoutParams) {
        touchRegionStatus = "$touchInputStatus:${layout.width}x${layout.height}:single_visual"
        CompanionRuntimeState.overlayPetTouchRegion = touchRegionStatus
    }

    private fun updatePetWindowLayout(view: View, layout: WindowManager.LayoutParams) {
        runCatching { entryWindowManager.updateViewLayout(view, layout) }
            .onSuccess { view.post { applyStandingTouchRegion(view, force = true) } }
        updateTouchRegionStatus(layout)
    }

    private fun scheduleNextBlink(now: Long) {
        nextBlinkAtMs = now + PetAmbientActionPolicy.nextBlinkDelayMs(
            ambientRandom.nextDouble(),
        )
    }

    private fun ambientAllowed(): Boolean =
        !autonomySuppressed &&
            conversationCue == PetConversationPolicy.IDLE &&
            root?.visibility == View.VISIBLE &&
            optionsRoot == null &&
            !dragging &&
            !physics.active &&
            pendingLightLanding == null

    private fun startAutonomousMove(now: Long): Boolean {
        if (!mobilityEnabled()) return false
        val layout = params ?: return false
        val animation = player ?: return false
        val plan = PetAutonomousMotionPolicy.plan(motionMode(), dockedEdge()) ?: return false
        val limits = logicalLimits(activeArea(layout), layout)
        val minimumTravel = maxOf(
            dp(AUTONOMOUS_MOVE_MIN_TRAVEL_DP),
            (logicalWindowPx * AUTONOMOUS_MOVE_MIN_SIZE_RATIO).toInt(),
        )

        var targetX: Int? = null
        var targetY: Int? = null
        if (plan.continuous2D) {
            val spanX = limits.maxX - limits.minX
            val spanY = limits.maxY - limits.minY
            val areaDiagonal = hypot(spanX.toDouble(), spanY.toDouble())
            val maximumTravel = maxOf(
                minimumTravel,
                (areaDiagonal * AUTONOMOUS_MOVE_AREA_RATIO).toInt(),
            )
            repeat(AUTONOMOUS_MOVE_TARGET_ATTEMPTS) {
                if (targetX != null) return@repeat
                val angle = ambientRandom.nextDouble() * Math.PI * 2.0
                val travel = minimumTravel + ambientRandom.nextDouble() *
                    (maximumTravel - minimumTravel).coerceAtLeast(0)
                val candidateX = (layout.x + cos(angle) * travel).roundToInt()
                val candidateY = (layout.y + sin(angle) * travel).roundToInt()
                if (candidateX !in limits.minX..limits.maxX ||
                    candidateY !in limits.minY..limits.maxY
                ) {
                    return@repeat
                }
                if (hypot(
                        (candidateX - layout.x).toDouble(),
                        (candidateY - layout.y).toDouble(),
                    ) < dp(AUTONOMOUS_MOVE_MIN_ROOM_DP)
                ) {
                    return@repeat
                }
                targetX = candidateX
                targetY = candidateY
            }
            if (targetX == null) {
                repeat(AUTONOMOUS_MOVE_TARGET_ATTEMPTS) {
                    if (targetX != null) return@repeat
                    val candidateX = randomCoordinate(limits.minX, limits.maxX)
                    val candidateY = randomCoordinate(limits.minY, limits.maxY)
                    if (hypot(
                            (candidateX - layout.x).toDouble(),
                            (candidateY - layout.y).toDouble(),
                        ) >= dp(AUTONOMOUS_MOVE_MIN_ROOM_DP)
                    ) {
                        targetX = candidateX
                        targetY = candidateY
                    }
                }
            }
        } else {
            val candidate = plan.directions.mapNotNull { direction ->
                val room = when (direction) {
                    "left" -> layout.x - limits.minX
                    "right" -> limits.maxX - layout.x
                    "up" -> layout.y - limits.minY
                    else -> limits.maxY - layout.y
                }
                (direction to room).takeIf { room >= dp(AUTONOMOUS_MOVE_MIN_ROOM_DP) }
            }.shuffled(ambientRandom).firstOrNull() ?: return false
            val floor = minOf(minimumTravel, candidate.second)
            val travel = if (candidate.second <= floor) {
                candidate.second
            } else {
                ambientRandom.nextInt(floor, candidate.second + 1)
            }
            targetX = when (candidate.first) {
                "left" -> layout.x - travel
                "right" -> layout.x + travel
                else -> layout.x
            }.coerceIn(limits.minX, limits.maxX)
            targetY = when (candidate.first) {
                "up" -> layout.y - travel
                "down" -> layout.y + travel
                else -> layout.y
            }.coerceIn(limits.minY, limits.maxY)
        }

        val resolvedX = targetX ?: return false
        val resolvedY = targetY ?: return false
        val dx = resolvedX - layout.x
        val dy = resolvedY - layout.y
        val direction = when {
            abs(dx) >= abs(dy) && dx < 0 -> "left"
            abs(dx) >= abs(dy) -> "right"
            dy < 0 -> "up"
            else -> "down"
        }
        autonomousMoveTargetX = resolvedX
        autonomousMoveTargetY = resolvedY
        autonomousMoveActionId = plan.actionId
        animation.setDirection(direction)
        if (!animation.play(plan.actionId, reason = "pet_autonomy_move")) return false
        activeAutonomyAction = plan.actionId
        autonomousMoveEndAtMs = now + AUTONOMOUS_MOVE_TIMEOUT_MS
        handler.removeCallbacks(autonomousMoveTick)
        handler.post(autonomousMoveTick)
        return true
    }

    private fun randomCoordinate(minimum: Int, maximum: Int): Int =
        if (maximum <= minimum) minimum else ambientRandom.nextInt(minimum, maximum + 1)

    private fun finishAutonomousMove(resetToIdle: Boolean) {
        handler.removeCallbacks(autonomousMoveTick)
        autonomousMoveEndAtMs = 0L
        val action = autonomousMoveActionId
        autonomousMoveActionId = ""
        if (resetToIdle && player?.currentActionId == action) {
            player?.setDirection("down")
            player?.resetToIdle("pet_autonomy_move_complete")
        }
        persistPosition()
    }

    private fun cancelAutonomyPlayback(resetToIdle: Boolean) {
        handler.removeCallbacks(autonomousMoveTick)
        autonomousMoveEndAtMs = 0L
        autonomousMoveActionId = ""
        val ownsPlayback = activeAutonomyAction != null || player?.currentActionId == "SLEEPING"
        activeAutonomyAction = null
        if (resetToIdle && ownsPlayback &&
            (player?.currentActionId in AUTONOMY_ACTIONS ||
                PetExperimentalClips.isExperimental(player?.currentActionId.orEmpty()))) {
            player?.setDirection("down")
            player?.resetToIdle("pet_autonomy_interrupted")
        }
    }

    private fun noteUserActivity() {
        val now = SystemClock.uptimeMillis()
        lastUserActivityAtMs = now
        scheduleNextAmbient(now)
        scheduleNextBlink(now)
    }

    private fun optionButton(label: String, action: () -> Unit): Button = Button(context).apply {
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

    private fun addSample(x: Float, y: Float) {
        samples.addLast(DragSample(SystemClock.uptimeMillis(), x, y))
        while (samples.size > 18) samples.removeFirst()
    }

    private fun releaseGesture(): ReleaseGesture {
        val end = samples.lastOrNull() ?: return ReleaseGesture(0f, 0f, false)
        val recent = samples.filter { it.atMs >= end.atMs - 160L }
        if (recent.size < 2) return ReleaseGesture(0f, 0f, false)
        val start = recent.first()
        val seconds = (end.atMs - start.atMs) / 1000f
        if (seconds < 0.018f) return ReleaseGesture(0f, 0f, false)
        val density = context.resources.displayMetrics.density.coerceAtLeast(0.1f)
        val velocityX = (end.x - start.x) / seconds
        val velocityY = (end.y - start.y) / seconds
        val speedDpPerSecond = hypot(velocityX, velocityY) / density
        var recentTravelPx = 0f
        for (index in 1 until recent.size) {
            recentTravelPx += hypot(
                recent[index].x - recent[index - 1].x,
                recent[index].y - recent[index - 1].y,
            )
        }
        val tail = samples.filter { it.atMs >= end.atMs - RELEASE_STABLE_TAIL_MS }
        val stableRadius = dp(RELEASE_STABLE_RADIUS_DP).toFloat()
        val tailStable = tail.all { hypot(it.x - end.x, it.y - end.y) <= stableRadius }
        val totalDisplacementDp = hypot(end.x - pressRawX, end.y - pressRawY) / density
        return ReleaseGesture(
            velocityX = velocityX,
            velocityY = velocityY,
            isThrow = PetMotionPolicy.shouldThrow(
                speedDpPerSecond = speedDpPerSecond,
                recentTravelDp = recentTravelPx / density,
                totalDisplacementDp = totalDisplacementDp,
                tailStable = tailStable,
            ),
        )
    }

    fun persistCurrentPosition() {
        val layout = params ?: return
        prefs.edit()
            .putInt(KEY_PET_X, layout.x)
            .putInt(KEY_PET_Y, layout.y)
            .apply()
        lastMotionArea = activeArea(layout)
    }

    /**
     * The service health watchdog owns the shared overlay input channel, but it
     * must not clamp a pet with the legacy bubble safe area. Reconcile only
     * against the pet motion area and preserve the selected dock axis.
     */
    fun reconcileHealthPosition(): Boolean {
        if (dragging || physics.active) return false
        val layout = params ?: return false
        val view = root ?: return false
        val oldX = layout.x
        val oldY = layout.y
        clamp(layout)
        enforceDockedAxis(layout)
        if (layout.x == oldX && layout.y == oldY) return false
        updatePetWindowLayout(view, layout)
        persistCurrentPosition()
        return true
    }

    fun isPositionSafeForHealth(): Boolean {
        val layout = params ?: return false
        val limits = logicalLimits(activeArea(layout), layout)
        if (layout.x !in limits.minX..limits.maxX || layout.y !in limits.minY..limits.maxY) {
            return false
        }
        if (dragging || physics.active || !hasActiveDock()) return true
        return when (dockedEdge()) {
            EDGE_LEFT -> layout.x == limits.minX
            EDGE_RIGHT -> layout.x == limits.maxX
            EDGE_TOP -> layout.y == limits.minY
            EDGE_BOTTOM -> layout.y == limits.maxY
            else -> true
        }
    }

    private fun persistPosition() = persistCurrentPosition()

    private fun clamp(layout: WindowManager.LayoutParams) {
        val limits = logicalLimits(activeArea(layout), layout)
        layout.x = layout.x.coerceIn(limits.minX, limits.maxX)
        layout.y = layout.y.coerceIn(limits.minY, limits.maxY)
    }

    private fun enforceDockedAxis(layout: WindowManager.LayoutParams) {
        if (!hasActiveDock()) return
        val limits = logicalLimits(activeArea(layout), layout)
        when (dockedEdge()) {
            EDGE_LEFT -> layout.x = limits.minX
            EDGE_RIGHT -> layout.x = limits.maxX
            EDGE_TOP -> layout.y = limits.minY
            EDGE_BOTTOM -> layout.y = limits.maxY
        }
    }

    private fun logicalLimits(area: SafeArea, layout: WindowManager.LayoutParams): SafeAreaLimits {
        val width = logicalWindowPx.takeIf { it > 0 } ?: layout.width
        val paddingX = visualPaddingX
        val paddingY = visualPaddingY
        return SafeAreaLimits(
            area.left - paddingX,
            (area.right - width - paddingX).coerceAtLeast(area.left - paddingX),
            area.top - paddingY,
            (area.bottom - width - paddingY).coerceAtLeast(area.top - paddingY),
        )
    }

    private fun activeArea(layout: WindowManager.LayoutParams): SafeArea {
        val full = motionArea(layout)
        val centerX = full.left + full.width / 2
        val centerY = full.top + full.height / 2
        return when (motionMode()) {
            PetMotionPolicy.HALF_TOP -> full.copy(bottom = centerY)
            PetMotionPolicy.HALF_BOTTOM -> full.copy(top = centerY)
            PetMotionPolicy.HALF_LEFT -> full.copy(right = centerX)
            PetMotionPolicy.HALF_RIGHT -> full.copy(left = centerX)
            else -> full
        }
    }

    private fun motionArea(layout: WindowManager.LayoutParams): SafeArea {
        val overscan = (logicalWindowPx * EDGE_OVERSCAN_RATIO).toInt()
        if (Build.VERSION.SDK_INT >= 30) {
            val metrics = windowManager.currentWindowMetrics
            val bounds = metrics.bounds
            val insets = metrics.windowInsets.getInsetsIgnoringVisibility(
                WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout(),
            )
            val landscape = bounds.width() > bounds.height()
            val horizontalShift = if (landscape) insets.left else 0
            val bottom = if (landscape) {
                bounds.bottom
            } else {
                (bounds.bottom - insets.bottom - dp(PORTRAIT_BOTTOM_MARGIN_DP))
                    .coerceAtLeast(bounds.top)
            }
            return SafeArea(
                bounds.left - overscan - horizontalShift,
                bounds.top - overscan,
                bounds.right + overscan - horizontalShift,
                bottom,
            )
        }
        @Suppress("DEPRECATION")
        val width = context.resources.displayMetrics.widthPixels
        @Suppress("DEPRECATION")
        val height = context.resources.displayMetrics.heightPixels
        val landscape = width > height
        val bottom = if (landscape) height else height - dp(PORTRAIT_BOTTOM_MARGIN_DP)
        return SafeArea(-overscan, -overscan, width + overscan, bottom)
    }

    private fun menuSafeArea(): SafeArea {
        val margin = dp(4)
        if (Build.VERSION.SDK_INT >= 30) {
            val metrics = windowManager.currentWindowMetrics
            val bounds = metrics.bounds
            val insets = metrics.windowInsets.getInsetsIgnoringVisibility(
                WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout(),
            )
            return SafeArea(
                bounds.left + insets.left + margin,
                bounds.top + insets.top + margin,
                (bounds.right - insets.right - margin).coerceAtLeast(bounds.left + margin),
                (bounds.bottom - insets.bottom - margin).coerceAtLeast(bounds.top + margin),
            )
        }
        @Suppress("DEPRECATION")
        val width = context.resources.displayMetrics.widthPixels
        @Suppress("DEPRECATION")
        val height = context.resources.displayMetrics.heightPixels
        return SafeArea(margin, margin, width - margin, height - margin)
    }

    private fun rounded(color: Int, radiusDp: Float): GradientDrawable = GradientDrawable().apply {
        setColor(color)
        cornerRadius = radiusDp * context.resources.displayMetrics.density
    }

    private fun dp(value: Int): Int =
        (value * context.resources.displayMetrics.density).toInt()

    private data class DragSample(val atMs: Long, val x: Float, val y: Float)
    private data class ReleaseGesture(
        val velocityX: Float,
        val velocityY: Float,
        val isThrow: Boolean,
    )

    private data class SafeAreaLimits(
        val minX: Int,
        val maxX: Int,
        val minY: Int,
        val maxY: Int,
    ) {
        fun fractionX(x: Int): Float = fraction(x, minX, maxX)
        fun fractionY(y: Int): Float = fraction(y, minY, maxY)
        fun xAt(fraction: Float): Int = position(fraction, minX, maxX)
        fun yAt(fraction: Float): Int = position(fraction, minY, maxY)

        private fun fraction(value: Int, minimum: Int, maximum: Int): Float {
            val span = maximum - minimum
            if (span <= 0) return 0f
            return ((value - minimum).toFloat() / span).coerceIn(0f, 1f)
        }

        private fun position(fraction: Float, minimum: Int, maximum: Int): Int =
            (minimum + (maximum - minimum) * fraction.coerceIn(0f, 1f)).toInt()
    }

    private data class SafeArea(val left: Int, val top: Int, val right: Int, val bottom: Int) {
        val width: Int get() = (right - left).coerceAtLeast(0)
        val height: Int get() = (bottom - top).coerceAtLeast(0)
    }

    companion object {
        const val PET_SIZE_SMALL = PetOverlaySizing.SMALL
        const val PET_SIZE_MEDIUM = PetOverlaySizing.MEDIUM
        const val PET_SIZE_LARGE = PetOverlaySizing.LARGE
        const val KEY_PET_SIZE = "pet_size"
        private const val KEY_PET_X = "pet_x"
        private const val KEY_PET_Y = "pet_y"
        private const val KEY_STANDING_TOUCH_WINDOW_RESTORED = "pet_standing_touch_window_v280"
        private const val KEY_ALPHA_WIDE_WINDOW_RESTORED = "pet_alpha_wide_window_v281"
        private const val KEY_PET_MOTION_MODE = "pet_motion_mode"
        private const val KEY_PET_MOBILITY_MODE = "pet_mobility_mode"
        private const val KEY_PET_DOCK_EDGE = "pet_dock_edge"
        private const val EDGE_LEFT = "left"
        private const val EDGE_RIGHT = "right"
        private const val EDGE_TOP = "top"
        private const val EDGE_BOTTOM = "bottom"
        private const val EDGE_CAPTURE_DP = 28
        private const val LIGHT_LANDING_DELAY_MS = 180L
        private const val RELEASE_STABLE_TAIL_MS = 90L
        private const val RELEASE_STABLE_RADIUS_DP = 8
        private const val PORTRAIT_BOTTOM_MARGIN_DP = 16
        private const val LONG_PRESS_MS = 620L
        private const val REPEATED_POKE_WINDOW_MS = 5_000L
        private const val EDGE_OVERSCAN_RATIO = 0.06f
        private const val AUTONOMY_TICK_MS = 1_000L
        private const val SEMANTIC_ACTION_COOLDOWN_MS = 55_000L
        private const val AUTONOMOUS_MOVE_TIMEOUT_MS = 9_000L
        private const val AUTONOMOUS_MOVE_TICK_MS = 16L
        private const val AUTONOMOUS_MOVE_SPEED_DP_PER_SECOND = 93.75
        private const val MAX_NON_MOVE_STREAK = 2
        private const val AUTONOMOUS_MOVE_MIN_ROOM_DP = 36
        private const val AUTONOMOUS_MOVE_MIN_TRAVEL_DP = 72
        private const val AUTONOMOUS_MOVE_TARGET_ATTEMPTS = 20
        private const val AUTONOMOUS_MOVE_MIN_SIZE_RATIO = 0.85f
        private const val AUTONOMOUS_MOVE_AREA_RATIO = 0.55
        private val CONVERSATION_ACTIONS = setOf("THINKING", "TALKING")
        private val AUTONOMY_ACTIONS = setOf(
            "BLINK", "GLANCE", "THINKING", "STROLLING", "WALKING", "SWEEPING",
            "HAPPY", "EATING", "YAWNING", "SLEEPING",
            *PetExperimentalClips.IDLE.toTypedArray(),
        )

        fun normalizedSize(value: String?): String = PetOverlaySizing.normalized(value)

        fun windowDp(size: String): Int = PetOverlaySizing.windowDp(size)

        fun assetHeight(size: String): Int = PetOverlaySizing.assetHeight(size)
    }
}
