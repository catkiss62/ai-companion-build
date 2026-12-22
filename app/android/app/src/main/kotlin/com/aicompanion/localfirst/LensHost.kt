package com.aicompanion.localfirst

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.net.Uri
import android.os.Bundle
import android.provider.Settings
import android.speech.RecognitionListener
import android.speech.SpeechRecognizer
import android.speech.RecognizerIntent
import android.widget.FrameLayout
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import com.dsh.eye.LensZoom
import com.dsh.eye.LensCamera
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.util.concurrent.Executors

class LensHost(private val activity: Activity, engine: FlutterEngine) {
    private val channel = MethodChannel(engine.dartExecutor.binaryMessenger, "ai_companion/lens")
    private val worker = Executors.newSingleThreadExecutor()
    private var owner = -1
    private var preview: FrameLayout? = null
    private var camera: LensCamera? = null
    private var permission: MethodChannel.Result? = null
    private var voice: MethodChannel.Result? = null
    private var resumed = false
    private var recognizer: SpeechRecognizer? = null
    private var micPermission: MethodChannel.Result? = null
    private var zooms = sortedMapOf<Double,LensZoom>()
    private var selected = 1.0
    private val handler = Handler(Looper.getMainLooper())

    init {
        engine.platformViewsController.registry.registerViewFactory("ai_companion/lens_preview",
            object : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
                override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
                    detach()
                    val image = FrameLayout(context).apply {
                        // Flutter owns text editing; the preview is display-only.
                        descendantFocusability = android.view.ViewGroup.FOCUS_BLOCK_DESCENDANTS
                        isFocusableInTouchMode = false
                        isFocusable = false
                        setBackgroundColor(Color.BLACK)
                    }
                    owner = viewId
                    preview = image
                    return object : PlatformView {
                        override fun getView() = image
                        override fun dispose() { if (owner == viewId) detach() }
                    }
                }
            })
        channel.setMethodCallHandler { call, result ->
            if (call.argument<Int>("id") != owner || owner == -1) {
                result.error("ended", "本场镜头已结束", null)
                return@setMethodCallHandler
            }
            when (call.method) {
                "permissionStatus" -> {
                    // A lifecycle resume only observes grants. Never prompt or record here.
                    val grants = mutableMapOf("camera" to hasCamera())
                    if (call.argument<Boolean>("voice") == true) {
                        grants["mic"] = hasMic()
                        grants["speech"] = canRecognizeSpeech()
                    }
                    result.success(grants)
                }
                "permissionSettings" -> {
                    try {
                        activity.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                            Uri.fromParts("package", activity.packageName, null)))
                        result.success(null)
                    } catch (e: Exception) {
                        result.error("settings", "请在系统设置中打开本应用的权限管理", null)
                    }
                }
                "permission" -> {
                    if (hasCamera()) result.success(true)
                    else if (permission != null) result.error("busy", "正在等待相机权限", null)
                    else {
                        permission = result
                        activity.requestPermissions(arrayOf(Manifest.permission.CAMERA), CAMERA_REQUEST)
                    }
                }
                "start" -> {
                    if (!hasCamera() || !resumed) result.success(false)
                    else {
                        try {
                            if (zooms.isEmpty()) zooms = LensZoom.discover(activity)
                            val target = zooms[selected] ?: error("没有可用的后置摄像头")
                            if (camera == null) camera = LensCamera(activity, preview!!, target)
                            result.success(true)
                        } catch (e: Exception) { result.error("camera", "无法打开后置摄像头", null) }
                    }
                }
                "zoomInfo" -> result.success(mapOf("levels" to zooms.keys.toList(), "selected" to selected))
                "zoom" -> switchZoom(call.argument<Double>("level"), result)
                "pause" -> { stopCamera(); if (recognizer != null) finishVoice(); result.success(null) }
                "take" -> {
                    val source = camera
                    val user = call.argument<Boolean>("user") == true
                    val glance = call.argument<Boolean>("glance") == true
                    val statsOnly = call.argument<Boolean>("stats") == true
                    if (source == null) result.success(null)
                    else worker.execute {
                        try {
                            val data = source.take(user, statsOnly, glance)
                            activity.runOnUiThread { result.success(if (source === camera) data else null) }
                        } catch (e: Exception) {
                            activity.runOnUiThread { result.error("frame", "暂时取不到画面", null) }
                        }
                    }
                }
                "micPermission" -> {
                    if (!canRecognizeSpeech())
                        result.error("speech", "系统语音识别不可用，可以使用输入法语音", null)
                    else if (hasMic()) result.success(true)
                    else if (micPermission != null) result.error("busy", "正在等待麦克风权限", null)
                    else {
                        micPermission = result
                        activity.requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), MIC_REQUEST)
                    }
                }
                "startVoice" -> {
                    if (!hasMic()) result.error("mic", "使用语音输入需要麦克风权限，也可以打字", null)
                    else if (!canRecognizeSpeech()) result.error("speech", "系统语音识别不可用，可以使用输入法语音", null)
                    else if (!resumed || voice != null) result.error("voice", "暂时无法开始录音", null)
                    else { voice = result; listen() }
                }
                "endVoice" -> {
                    try { recognizer?.stopListening() } catch (e: Exception) { voiceError("语音识别已中断") }
                    result.success(null)
                }
                "cancelVoice" -> { finishVoice(); result.success(null) }
                else -> result.notImplemented()
            }
        }
    }

    private fun switchZoom(level: Double?, result: MethodChannel.Result) {
        val target = zooms[level]
        val image = preview
        if (target == null || image == null || camera == null || !resumed) {
            result.error("zoom", "当前倍率不可用", null)
            return
        }
        stopCamera()
        val attempt = LensCamera(activity, image, target)
        camera = attempt
        val deadline = SystemClock.elapsedRealtime() + 5500
        handler.post(object : Runnable {
            override fun run() {
                if (camera !== attempt) { result.success(null); return }
                if (attempt.ready()) {
                    selected = target.level
                    result.success(selected)
                } else if (SystemClock.elapsedRealtime() >= deadline) {
                    stopCamera()
                    camera = LensCamera(activity, image, zooms.getValue(selected))
                    result.error("zoom", "未收到新倍率画面，已切回原倍率", null)
                } else handler.postDelayed(this, 80)
            }
        })
    }

    private fun canRecognizeSpeech() = runCatching {
        SpeechRecognizer.isRecognitionAvailable(activity)
    }.getOrDefault(false)
    private fun hasMic() = activity.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
    private fun hasCamera() = activity.checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED
    private fun voiceIntent() = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH)
        .putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
        .putExtra(RecognizerIntent.EXTRA_PROMPT, "和小鲸鱼说话")

    private fun finishVoice(words: String? = null) {
        val old = recognizer
        recognizer = null
        old?.destroy()
        voice?.success(words)
        voice = null
    }
    private fun voiceError(message: String, code: String = "voice") {
        val pending = voice
        voice = null
        finishVoice()
        pending?.error(code, message, null)
    }
    private fun listen() {
        if (voice == null) return

        try {
            val listener = SpeechRecognizer.createSpeechRecognizer(activity)
            recognizer = listener
            listener.setRecognitionListener(object : RecognitionListener {
                override fun onResults(results: Bundle?) {
                    if (recognizer !== listener) return
                    val words = results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull()
                    if (words.isNullOrBlank()) voiceError("这次没有识别到语音，可以再说一次或打字")
                    else finishVoice(words)
                }
                override fun onError(error: Int) {
                    if (recognizer !== listener) return
                    if (error == SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS) {
                        voiceError("使用语音输入需要麦克风权限，也可以打字", "mic")
                    } else {
                        voiceError("这次没有识别到语音，可以再说一次或打字")
                    }
                }
                override fun onReadyForSpeech(params: Bundle?) {}
                override fun onBeginningOfSpeech() {}
                override fun onRmsChanged(rmsdB: Float) {}
                override fun onBufferReceived(buffer: ByteArray?) {}
                override fun onEndOfSpeech() {}
                override fun onPartialResults(partialResults: Bundle?) {}
                override fun onEvent(eventType: Int, params: Bundle?) {}
            })
            listener.startListening(voiceIntent())
        } catch (e: Exception) { voiceError("语音输入暂时不可用，可以使用输入法语音") }
    }
    fun onResume() {
        resumed = true

    }
    fun onPause() {
        resumed = false
        stopCamera()
        if (recognizer != null) finishVoice()
    }
    fun permissionResult(code: Int) {
        if (code == CAMERA_REQUEST) { permission?.success(hasCamera()); permission = null }
        if (code == MIC_REQUEST) { micPermission?.success(hasMic()); micPermission = null }
    }
    private fun stopCamera() { camera?.stop(); camera = null }
    private fun detach() {
        stopCamera()
        permission?.success(false); permission = null
        micPermission?.success(false); micPermission = null
        zooms.clear(); selected = 1.0
        finishVoice()
        preview = null
        owner = -1
    }
    fun dispose() { detach(); channel.setMethodCallHandler(null); worker.shutdown() }
    companion object {
        private const val CAMERA_REQUEST = 0x6510
        private const val MIC_REQUEST = 0x6512
    }
}
