package com.aicompanion.localfirst

import android.content.Intent
import android.media.AudioManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var singingHost: com.aicompanion.localfirst.singing.SingingHost? = null
    private var sharedVideoHost: SharedVideoHost? = null
    private var lensHost: LensHost? = null
    private var wordSliceHost: WordSliceHost? = null
    private var reminderCardHost: CalendarReminderCardHost? = null
    private val reminderChanged: () -> Unit = { reminderCardHost?.refresh() }
    private var bridge: SystemBridge? = null
    private var ttsBridge: NativeTtsBridge? = null
    private var emotionSoundBridge: EmotionSoundBridge? = null
    private var live2DModelStorageBridge: Live2DModelStorageBridge? = null
    private var roomDepthMotion: RoomDepthMotionBridge? = null
    private var caicaiLive2DBridge: CaicaiLive2DBridge? = null
    private var singingPlayback: SingingPlayback? = null
    private var generatedImages: GeneratedImageLibraryBridge? = null
    private var songLibrary: GeneratedImageLibraryBridge? = null
    private var valleyDecision: ValleyDecisionChannel? = null
    private var valleyFishing: ValleyFishingChannel? = null
    private var nativeFateWheelChannel: MethodChannel? = null
    private var pendingFateWheelResult: MethodChannel.Result? = null
    private var nativeMemoryGalaxyChannel: MethodChannel? = null
    private var pendingMemoryGalaxyResult: MethodChannel.Result? = null

    // The permission-protected alias carries no payload. Never interpret extras,
    // deep links or chat-launch flags from this entry, including on warm starts.
    private var pendingValleySettings = false

    private fun captureValleySettings(request: Intent?, restored: Boolean = false): Boolean {
        val alias = request?.component
        val matches = request != null && alias != null && alias.packageName == packageName &&
            alias.className == "com.aicompanion.localfirst.ValleyLinkSettings"
        pendingValleySettings = matches && !restored && android.os.Build.VERSION.SDK_INT >= 31 &&
            (request.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) == 0
        return matches
    }

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        if (captureValleySettings(intent, savedInstanceState != null)) {
            setIntent(Intent(this, MainActivity::class.java))
        }
        super.onCreate(savedInstanceState)
        // Volume buttons should adjust the stream used by both voice and cues,
        // including the interval before a new AudioTrack starts playing.
        volumeControlStream = AudioManager.STREAM_MUSIC
    }

    private var windowProbe: ChatWindowProbe? = null
    private var lastCaicaiTouch = 0L
    override fun dispatchTouchEvent(event: android.view.MotionEvent): Boolean {
        // Observe without consuming: Flutter text selection, buttons and scrolling retain ownership.
        val now = android.os.SystemClock.uptimeMillis()
        windowProbe?.touch(event, now)
        if (event.actionMasked == android.view.MotionEvent.ACTION_DOWN ||
            event.actionMasked == android.view.MotionEvent.ACTION_MOVE && now-lastCaicaiTouch >= 33) {
            lastCaicaiTouch = now
            val root = window.decorView
            com.catkiss.senlive2dcompanion.CaicaiRuntime.observeWindowTouch(
                event.x, event.y, root.width, root.height)
        }
        return super.dispatchTouchEvent(event)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "ai_companion/billing_browser")
            .setMethodCallHandler { call, result ->
                if (call.method != "open") {
                    result.notImplemented()
                } else {
                    val value = call.arguments as? String
                    val uri = value?.let { android.net.Uri.parse(it) }
                    if (uri == null || uri.scheme != "https" || uri.host.isNullOrBlank() ||
                        !uri.userInfo.isNullOrEmpty()) {
                        result.success(false)
                    } else {
                        result.success(runCatching {
                            androidx.browser.customtabs.CustomTabsIntent.Builder().build()
                                .launchUrl(this@MainActivity, uri)
                            true
                        }.getOrDefault(false))
                    }
                }
            }
        FishbowlChannel.attach(applicationContext, flutterEngine, background = false)
        valleyDecision = ValleyDecisionChannel(applicationContext, flutterEngine.dartExecutor.binaryMessenger, foreground = true)
        valleyFishing = ValleyFishingChannel(applicationContext, flutterEngine.dartExecutor.binaryMessenger)
        windowProbe = ChatWindowProbe(flutterEngine.dartExecutor.binaryMessenger)
        singingHost = com.aicompanion.localfirst.singing.SingingHost(this, flutterEngine.dartExecutor.binaryMessenger)
        sharedVideoHost = SharedVideoHost(this, flutterEngine.dartExecutor.binaryMessenger)
        lensHost = LensHost(this, flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "ai_companion/whale_ar")
            .setMethodCallHandler { call, result ->
                if (call.method != "open") {
                    result.notImplemented()
                } else if (android.os.Build.VERSION.SDK_INT < 29) {
                    result.error("unsupported", "小鲸鱼 AR 需要 Android 10 或更高版本", null)
                } else {
                    val palette = getSharedPreferences("companion_ar_theme", MODE_PRIVATE).edit()
                    for (name in listOf("surface", "text", "secondaryText", "primary", "onPrimary", "tonal", "onTonal")) {
                        call.argument<Number>(name)?.let { palette.putInt(name, it.toInt()) }
                    }
                    palette.apply()
                    startActivity(Intent().setClassName(this, "dev.littlewhale.ar.TableActivity"))
                    result.success(null)
                }
            }
        singingPlayback = SingingPlayback(applicationContext, flutterEngine.dartExecutor.binaryMessenger)
        generatedImages = GeneratedImageLibraryBridge(applicationContext, flutterEngine.dartExecutor.binaryMessenger, this)
        songLibrary = GeneratedImageLibraryBridge(
            applicationContext, flutterEngine.dartExecutor.binaryMessenger, this, DownloadLibrary.SONGS,
        )
        RetiredSongUpload.cleanupOnce(applicationContext)
        ChatMemoryExam.bind(applicationContext, flutterEngine.dartExecutor.binaryMessenger)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "ai_companion/task_navigation")
            .setMethodCallHandler { call, result ->
                if (call.method == "consumeValleySettings") {
                    val pending = pendingValleySettings
                    pendingValleySettings = false
                    result.success(pending)
                } else if (call.method == "background") {
                    if (wordSliceHost?.onBack() != true) moveTaskToBack(true)
                    result.success(null)
                } else result.notImplemented()
            }
        com.aicompanion.localfirst.qq.QqPrivateBridge(this, flutterEngine)
        CreativeBridge(this, flutterEngine)
        com.aicompanion.localfirst.memory.MemoryEmbeddingBridge(this, flutterEngine)
        bridge = SystemBridge(this, flutterEngine)
        ttsBridge = NativeTtsBridge(this, flutterEngine)
        emotionSoundBridge = EmotionSoundBridge(this, flutterEngine)
        live2DModelStorageBridge = Live2DModelStorageBridge(this, flutterEngine)
        caicaiLive2DBridge = CaicaiLive2DBridge(this, flutterEngine)
        roomDepthMotion = RoomDepthMotionBridge(this, flutterEngine)
        wordSliceHost = WordSliceHost(this, flutterEngine, roomDepthMotion)
        nativeFateWheelChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "ai_companion/fate_wheel_native",
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                if (call.method != "open") {
                    result.notImplemented()
                } else if (pendingFateWheelResult != null) {
                    result.error("already_open", "Native wheel is already open", null)
                } else {
                    pendingFateWheelResult = result
                    try {
                        startActivityForResult(
                            Intent(this, NativeFateWheelActivity::class.java),
                            REQUEST_NATIVE_FATE_WHEEL,
                        )
                    } catch (error: Exception) {
                        pendingFateWheelResult = null
                        result.error("open_failed", error.javaClass.simpleName, null)
                    }
                }
            }
        }
        nativeMemoryGalaxyChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "ai_companion/memory_galaxy_native",
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                if (call.method != "open") {
                    result.notImplemented()
                } else if (pendingMemoryGalaxyResult != null) {
                    result.error("already_open", "Memory galaxy is already open", null)
                } else {
                    try {
                        val dataFile = MemoryGalaxyFiles.snapshot(cacheDir, call.argument<String>("dataPath"))
                        pendingMemoryGalaxyResult = result
                        startActivityForResult(
                            Intent(this, NativeMemoryGalaxyActivity::class.java)
                                .putExtra(NativeMemoryGalaxyActivity.EXTRA_DATA_PATH, dataFile.path),
                            REQUEST_NATIVE_MEMORY_GALAXY,
                        )
                    } catch (error: Exception) {
                        pendingMemoryGalaxyResult = null
                        result.error("open_failed", error.javaClass.simpleName, null)
                    }
                }
            }
        }
    }

    override fun onStart() {
        super.onStart()
        CompanionRuntimeState.activityStarted()
        traceCaicaiLifecycle("activity_start")
        // Recents can pause an Activity while its chat SurfaceView remains visible.
        // Resume the GL thread only after it was stopped with the Activity.
        caicaiLive2DBridge?.onResume()
    }

    override fun onResume() {
        super.onResume()
        valleyDecision?.available(true)
        lensHost?.onResume()
        com.aicompanion.localfirst.qq.QqPrivateService.maybeRecover(this)
        roomDepthMotion?.onResume()
        wordSliceHost?.onResume()
        val reminderHost = reminderCardHost ?: CalendarReminderCardHost(this, {
            CalendarReminderAlarm.state(this)
            CalendarReminderRingingService.unconfirmed(this)
        }, { CalendarReminderAlarm.confirm(this, it) }).also { reminderCardHost = it }
        CalendarReminderAlarm.addListener(reminderChanged)
        reminderHost.start()
        CalendarReminderRingingService.refreshIfRunning(this)
        traceCaicaiLifecycle("activity_resume")
        // Returning from overlay/accessibility/notification settings is a
        // user-visible moment, so it is safe to reconcile an explicitly
        // enabled foreground companion service here. If the true floating
        // chat was expanded, collapse it so the full app never competes with
        // the overlay for input focus.
        // Collapse first so a full Activity never competes with an expanded
        // overlay for input. Reconcile afterwards is now lightweight unless a
        // prior system-cover transition explicitly marked input as suspect.
        OverlayBubbleService.collapseChatFromVisibleActivity(this)
        OverlayBubbleService.reconcileFromVisibleActivity(this)
    }

    override fun onNewIntent(intent: Intent) {
        if (captureValleySettings(intent)) {
            val clean = Intent(this, MainActivity::class.java)
            super.onNewIntent(clean)
            setIntent(clean)
            return
        }
        super.onNewIntent(intent)
        // Flutter keeps a single Activity for overlay launches. Retain the
        // newest intent so Dart can consume the requested destination after
        // onResume, whether the app was cold, backgrounded or already visible.
        setIntent(intent)
        bridge?.notifyOpenChatLaunch(intent)
    }

    override fun onStop() {
        singingPlayback?.pause()
        traceCaicaiLifecycle("activity_stop")
        caicaiLive2DBridge?.onPause()
        CompanionRuntimeState.activityStopped()
        super.onStop()
    }

    override fun onPause() {
        valleyDecision?.available(false)
        windowProbe?.pause()
        lensHost?.onPause()
        CalendarReminderAlarm.removeListener(reminderChanged)
        reminderCardHost?.stop()
        CalendarReminderRingingService.refreshIfRunning(this)
        wordSliceHost?.onPause()
        roomDepthMotion?.onPause()
        traceCaicaiLifecycle("activity_pause")
        super.onPause()
    }

    private fun traceCaicaiLifecycle(stage: String) {
        val runtime = com.catkiss.senlive2dcompanion.CaicaiRuntime
        if (!runtime.hasActiveView()) return
        val state = runtime.state()
        com.catkiss.senlive2dcompanion.CaicaiDiagnostics.record(
            this, stage, "owner=${state["execution_id"]} ${state["surface"].orEmpty()}",
        )
    }

    @Suppress("DEPRECATION")
    override fun onBackPressed() {
        if (wordSliceHost?.onBack() == true) return
        super.onBackPressed()
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        FishbowlChannel.detach(flutterEngine)
        valleyDecision?.dispose()
        valleyDecision = null
        valleyFishing?.dispose()
        valleyFishing = null
        windowProbe?.dispose()
        windowProbe = null
        singingHost?.dispose()
        singingHost = null
        sharedVideoHost?.dispose()
        sharedVideoHost = null
        lensHost?.dispose()
        lensHost = null
        singingPlayback?.dispose()
        singingPlayback = null
        generatedImages?.dispose()
        generatedImages = null
        songLibrary?.dispose()
        songLibrary = null
        wordSliceHost?.dispose()
        wordSliceHost = null
        CompanionRuntimeState.setImmersiveChatPageVisible(false)
        roomDepthMotion?.dispose()
        roomDepthMotion = null
        bridge?.dispose()
        bridge = null
        ttsBridge?.dispose()
        ttsBridge = null
        emotionSoundBridge?.dispose()
        emotionSoundBridge = null
        live2DModelStorageBridge?.dispose()
        live2DModelStorageBridge = null
        caicaiLive2DBridge?.dispose()
        caicaiLive2DBridge = null
        nativeFateWheelChannel?.setMethodCallHandler(null)
        nativeFateWheelChannel = null
        pendingFateWheelResult?.success(null)
        pendingFateWheelResult = null
        nativeMemoryGalaxyChannel?.setMethodCallHandler(null)
        nativeMemoryGalaxyChannel = null
        pendingMemoryGalaxyResult?.success(null)
        pendingMemoryGalaxyResult = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        lensHost?.permissionResult(requestCode)
        bridge?.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: android.content.Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQUEST_NATIVE_FATE_WHEEL) {
            pendingFateWheelResult?.success(
                if (resultCode == RESULT_OK) data?.getStringExtra(NativeFateWheelActivity.EXTRA_RESULT)
                else null,
            )
            pendingFateWheelResult = null
            return
        }
        if (requestCode == REQUEST_NATIVE_MEMORY_GALAXY) {
            val error = data?.getStringExtra(NativeMemoryGalaxyActivity.EXTRA_ERROR)
            if (error != null) {
                pendingMemoryGalaxyResult?.error("galaxy_failed", error, null)
            } else {
                pendingMemoryGalaxyResult?.success(resultCode == RESULT_OK)
            }
            pendingMemoryGalaxyResult = null
            return
        }
        if (generatedImages?.onActivityResult(requestCode, resultCode, data) == true) return
        if (songLibrary?.onActivityResult(requestCode, resultCode, data) == true) return
        if (sharedVideoHost?.onPickerResult(requestCode, resultCode, data) == true) return
        if (singingHost?.handleResult(requestCode, resultCode, data) == true) return
        if (caicaiLive2DBridge?.onActivityResult(requestCode, resultCode, data) == true) return
        bridge?.onActivityResult(requestCode, resultCode, data)
    }

    companion object {
        const val EXTRA_OPEN_CHAT = "ai_companion_open_chat"
        private const val REQUEST_NATIVE_FATE_WHEEL = 0xF217
        private const val REQUEST_NATIVE_MEMORY_GALAXY = 0xF218
    }
}
