package com.catkiss.senlive2dcompanion

import android.content.Context
import android.graphics.Color
import android.opengl.GLSurfaceView
import android.view.SurfaceHolder
import android.os.Handler
import android.os.Looper
import android.view.MotionEvent
import android.view.ScaleGestureDetector
import android.view.View
import android.widget.FrameLayout
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.lang.ref.WeakReference

class CaicaiPlatformViewFactory(private val messenger: BinaryMessenger) :
    PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
        return try { CaicaiPlatformView(context, messenger, viewId) }
        catch (error: Throwable) {
            CaicaiDiagnostics.record(context, "view_create_failed", error.stackTraceToString())
            CaicaiFailedPlatformView(context, messenger, viewId, error)
        }
    }

    companion object { const val VIEW_TYPE = "ai_companion/caicai_live2d_view" }
}

/** Host adapter only: all model update, accessory projection and rendering stay in Caicai. */
internal class CaicaiPlatformView(
    context: Context,
    messenger: BinaryMessenger,
    viewId: Int,
) : PlatformView, MethodChannel.MethodCallHandler, CaicaiCompanionView.Listener {
    private val main = Handler(Looper.getMainLooper())
    private val profile = Live2DProfiles.selected(context)
    private val profileGeneration = Live2DProfiles.generation
    private val deepseek = profile == Live2DProfiles.DEEPSEEK
    private val repository = CaicaiModelRepository(context, profile)
    private var loadSequence = 0L
    @Volatile private var loadIdentity = ""
    private val app = context.applicationContext
    private val root = FrameLayout(context).apply {
        setBackgroundColor(Color.TRANSPARENT)
        descendantFocusability = android.view.ViewGroup.FOCUS_BLOCK_DESCENDANTS
        isFocusable = false
    }
    private val companion = CaicaiCompanionView(context)
    private val channel = MethodChannel(messenger, "ai_companion/caicai_live2d/view/$viewId")
    @Volatile private var motionEpoch = 0L
    @Volatile private var speechLease = -1L
    @Volatile private var deepseekSpeechSequence=0L
    @Volatile private var interactionSequence=0L
    private val executionId = "caicai-$viewId-${android.os.SystemClock.uptimeMillis()}"
    @Volatile private var disposed = false
    @Volatile private var renderStatus = "created"
    @Volatile private var renderDetail = "等待画面连接"
    @Volatile private var awaitingModelStart = false
    @Volatile private var modelStarted = false
    @Volatile private var stageVisible = true
    @Volatile private var hostActive = true
    private var stageFrozen = false
    private val interactive get() = !disposed && hostActive && stageVisible
    private var keyboardVisible = false
    private var sceneRatio = 0f
    private val viewPrefs = app.getSharedPreferences(Live2DProfiles.stage(profile), Context.MODE_PRIVATE)
    private val initialPreferences = CaicaiStagePreferences.read(viewPrefs)
    private var motionGain = initialPreferences.motionGain
    private var motionSpeed = initialPreferences.motionSpeed
    private var legPivot = initialPreferences.legPivot
    private var stageAdjustment = false
    private var smallForm = false
    private var stageScale = initialPreferences.scale
    private var stageX = initialPreferences.x
    private var stageY = initialPreferences.y
    private var headBox = initialPreferences.headBox()
    @Volatile private var editSnapshot: FloatArray? = null
    private var strokeDistance = 0f
    private var patCandidate = false
    private var patTriggered = false
    private var patStartedAt = 0L
    private var lastX = 0f
    private var lastY = 0f
    private val scaleDetector = ScaleGestureDetector(context,
        object : ScaleGestureDetector.SimpleOnScaleGestureListener() {
            override fun onScale(detector: ScaleGestureDetector): Boolean {
                if (!stageAdjustment) return false
                val previous = stageScale
                stageScale = (previous * detector.scaleFactor).coerceIn(.35f, 6f)
                val focusX = detector.focusX * 2f / companion.width.coerceAtLeast(1) - 1f
                val focusY = 1f - detector.focusY * 2f / scenePixelHeight()
                stageX = focusX - (focusX - stageX) * stageScale / previous
                stageY = focusY - (focusY - stageY) * stageScale / previous
                applyStage()
                return true
            }
        })

    init {
        channel.setMethodCallHandler(this)
        companion.isFocusable = false
        companion.isFocusableInTouchMode = false
        companion.renderMode = GLSurfaceView.RENDERMODE_WHEN_DIRTY
        companion.setListener(this)
        companion.tuneCaicaiMotion(motionGain,motionSpeed,legPivot)
        companion.holder.addCallback(object : SurfaceHolder.Callback {
            override fun surfaceCreated(holder: SurfaceHolder) { CaicaiDiagnostics.record(app, "surface_created") }
            override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
                CaicaiDiagnostics.record(app, "surface_changed", "buffer=${width}x$height view=${companion.width}x${companion.height} ime=$keyboardVisible")
                if (renderStatus == "loading") companion.requestRender()
            }
            override fun surfaceDestroyed(holder: SurfaceHolder) { CaicaiDiagnostics.record(app, "surface_destroyed") }
        })
        // The standalone app's accepted front-hair connection and secondary motion.
        if (!deepseek) {
        companion.setGeometryConstraintEnabled(true)
        companion.setFrontHairPoint(FRONT_HAIR_POINT)
        companion.setFrontHairExperimentEnabled(true)
        }
        companion.setOnTouchListener { view, event -> handleStageTouch(view, event) }
        root.addView(companion, FrameLayout.LayoutParams(-1, -1))
        CaicaiDiagnostics.record(app, "lifecycle_owner", org.json.JSONObject(state()).toString())
        CaicaiRuntime.attach(this)
        companion.onHostResume()
    }

    override fun getView(): View = root

    override fun dispose() {
        motionEpoch++
        interactionSequence++
        if (disposed) return
        disposed = true
        CaicaiDiagnostics.record(app, "lifecycle_terminal", org.json.JSONObject(state()).toString())
        // Hide the SurfaceView immediately, before the hybrid PlatformView
        // teardown and GL thread release. Otherwise its last buffer can remain
        // visible over a newly selected Flutter tab on some compositors.
        companion.visibility = View.GONE
        root.visibility = View.GONE
        CaicaiRuntime.detach(this)
        channel.setMethodCallHandler(null)
        companion.setListener(null)
        // Queue global Cubism release before GLSurfaceView pauses/detaches.
        companion.release()
        companion.onPause()
        root.removeAllViews()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (disposed) return result.error("caicai_view_disposed", "Live2D view released", null)
        if (profile != Live2DProfiles.selected(app) || profileGeneration != Live2DProfiles.generation) {
            result.success(false); return
        }
        if (deepseek && call.method in setOf("claimMotion", "motionPlan", "speechCue", "setEmotion", "previewEmotion",
            "expression", "headSweep", "earTwitch", "headPat", "headPatRare")) {
            result.success(false); return // DeepSeek never consumes a Caicai performance.
        }
        val scoped = (call.arguments as? Map<*, *>)?.get("_motion_owner") as? Map<*, *>
        if (scoped != null && (scoped["execution_id"] != executionId || (scoped["epoch"] as? Number)?.toLong() != motionEpoch)) {
            result.success(false); return
        }
        if (call.method == "claimDeepseekMotion" || call.method == "claimMotion") {
            // A user freeze/editor is terminal for this turn. A rig still
            // loading can instead use the normal readiness retry.
            if (stageFrozen || editSnapshot != null) return result.success("frozen")
            if (!interactive) return result.success(false)
        }
        when (call.method) {
            "claimDeepseekMotion" -> {
                if(!deepseek || renderStatus!="ready" || !hostActive || !stageVisible) return result.success(false)
                motionEpoch++;speechLease=-1;deepseekSpeechSequence++
                companion.stopConversationPlan()
                result.success(mapOf("execution_id" to executionId,"epoch" to motionEpoch,"profile" to profile,
                    "profile_generation" to profileGeneration,"asset" to loadIdentity,"catalog" to "deepseek-v2"))
            }
            "deepseekMotionPlan", "deepseekSpeechCue", "setDeepseekEmotion", "stopDeepseekMotion", "stopDeepseekSpeechMotion" -> {
                val args=call.arguments as? Map<*,*> ?: return result.success(false)
                if(!deepseek || scoped==null || scoped["profile"]!=profile ||
                    (scoped["profile_generation"] as? Number)?.toLong()!=profileGeneration ||
                    scoped["asset"]!=loadIdentity || scoped["catalog"]!="deepseek-v2") return result.success(false)
                val epoch=motionEpoch;val asset=loadIdentity
                val valid={ !disposed && motionEpoch==epoch && loadIdentity==asset &&
                    profileGeneration==Live2DProfiles.generation && hostActive && stageVisible }
                when(call.method) {
                    "setDeepseekEmotion" -> companion.emotionDeepseek(args["event"]?.toString()?:"deepseek:$epoch",
                        args["emotion"]?.toString()?:"normal",valid)
                    "stopDeepseekMotion" -> {deepseekSpeechSequence++;speechLease=-1;companion.stopDeepseek(false,valid)}
                    "stopDeepseekSpeechMotion" -> {
                        val lease=(args["lease"] as? Number)?.toLong() ?: return result.success(false)
                        if(speechLease!=lease) return result.success(false)
                        val seq=++deepseekSpeechSequence
                        companion.stopDeepseek(true) {valid() && deepseekSpeechSequence==seq}
                    }
                    else -> {
                        if(!hostActive || !stageVisible || renderStatus!="ready" ||
                            !app.getSharedPreferences("deepseek_motion",Context.MODE_PRIVATE).getBoolean("jevEnabled",true)) return result.success(false)
                        val speech=call.method=="deepseekSpeechCue"
                        val lease=if(speech) (args["lease"] as? Number)?.toLong() ?: return result.success(false) else -1L
                        if(speech && !com.aicompanion.localfirst.PlaybackSessionRegistry.current(lease)) return result.success(false)
                        val seq=if(speech) ++deepseekSpeechSequence else deepseekSpeechSequence
                        if(speech) speechLease=lease
                        companion.performDeepseek(org.json.JSONObject(args).toString(),speech) {
                            valid() && (!speech || (deepseekSpeechSequence==seq && speechLease==lease &&
                                com.aicompanion.localfirst.PlaybackSessionRegistry.current(lease))) }
                    }
                }
                result.success(true)
            }
            "previewDeepseekPerformance" -> {
                if(!deepseek || renderStatus!="ready") return result.success(false)
                motionEpoch++;speechLease=-1;deepseekSpeechSequence++
                cancelDeepseekInteractions()
                setStageFrozen(false)
                val epoch=motionEpoch;val asset=loadIdentity
                companion.performDeepseek(org.json.JSONObject(call.arguments as? Map<*,*> ?: emptyMap<Any,Any>()).put("_preview",true).toString(),false) {
                    !disposed && motionEpoch==epoch && loadIdentity==asset && profileGeneration==Live2DProfiles.generation }
                result.success(true)
            }
            "speechCue" -> {
                val args = call.arguments as? Map<*, *> ?: return result.success(false)
                val lease = (args["lease"] as? Number)?.toLong() ?: return result.success(false)
                if (scoped == null || !hostActive || !stageVisible ||
                    !com.aicompanion.localfirst.PlaybackSessionRegistry.current(lease)) return result.success(false)
                speechLease = lease
                val epoch = motionEpoch
                val frames = org.json.JSONArray(args["frames"] as? List<*> ?: emptyList<Any>()).toString()
                companion.speechPerformance(args["cue"]?.toString().orEmpty(),
                    args["emotion"]?.toString() ?: "normal", frames,
                    args["face"]?.toString().orEmpty(), args["action"]?.toString().orEmpty(),
                    args["wink"]?.toString().orEmpty(), args["animate"] == true) {
                    !disposed && motionEpoch == epoch && speechLease == lease &&
                        com.aicompanion.localfirst.PlaybackSessionRegistry.current(lease)
                }
                result.success(true)
            }
            "stopSpeechMotion" -> {
                val args = call.arguments as? Map<*, *> ?: return result.success(false)
                val lease = (args["lease"] as? Number)?.toLong() ?: return result.success(false)
                if (scoped == null || speechLease != lease) return result.success(false)
                val epoch = motionEpoch
                companion.releaseSpeechPerformance { !disposed && motionEpoch == epoch && speechLease == lease }
                result.success(true)
            }
            "claimMotion" -> {
                motionEpoch++; companion.stopConversationPlan()
                result.success(mapOf("execution_id" to executionId, "epoch" to motionEpoch, "profile" to profile, "generation" to profileGeneration))
            }
            "previewParameters" -> {
                if (!deepseek) return result.success(false)
                motionEpoch++;speechLease=-1;deepseekSpeechSequence++
                cancelDeepseekInteractions();setStageFrozen(false)
                val seq=interactionSequence;val asset=loadIdentity
                companion.previewDeepseek(org.json.JSONObject(call.arguments as? Map<*, *> ?: emptyMap<Any,Any>()).toString()) {
                    interactionCurrent(asset,seq,true) }
                result.success(true)
            }
            "deepseekHeadPat", "deepseekHeadPatRare" -> {
                if(!deepseek || !interactionCurrent(loadIdentity,interactionSequence,true)) return result.success(false)
                pat(false,call.method=="deepseekHeadPatRare",true);result.success(true)
            }
            "previewDeepseekSpeech" -> result.success(deepseek && renderStatus=="ready" && hostActive && editSnapshot==null)
            "prepareDeepseekAudition" -> {
                val lease=(call.arguments as? Number)?.toLong() ?: return result.success(false)
                if(!deepseek || renderStatus!="ready" || !hostActive || !stageVisible || editSnapshot!=null ||
                    com.aicompanion.localfirst.PlaybackSessionRegistry.motionAudition(lease)==0)
                    return result.success(false)
                motionEpoch++;speechLease=-1;deepseekSpeechSequence++
                cancelDeepseekInteractions();setStageFrozen(false)
                val sequence=interactionSequence;val asset=loadIdentity
                companion.previewDeepseekIdle(false) {interactionCurrent(asset,sequence) &&
                    com.aicompanion.localfirst.PlaybackSessionRegistry.current(lease)}
                result.success(true)
            }
            "previewDeepseekIdle" -> {
                if(!deepseek || renderStatus!="ready" || !hostActive || editSnapshot!=null) return result.success(false)
                motionEpoch++;speechLease=-1;deepseekSpeechSequence++
                cancelDeepseekInteractions();setStageFrozen(false)
                val sequence=interactionSequence;val asset=loadIdentity
                companion.previewDeepseekIdle(call.arguments==true) {interactionCurrent(asset,sequence,true)}
                result.success(true)
            }
            "deepseekLook" -> {
                if(!deepseek) return result.success(false)
                val args=call.arguments as? Map<*,*> ?: return result.success(false)
                val x=(args["x"] as? Number)?.toFloat() ?: 0f
                val y=(args["y"] as? Number)?.toFloat() ?: 0f
                if(!x.isFinite() || !y.isFinite()) return result.success(false)
                lookDeepseek(args["active"]==true,x.coerceIn(-1f,1f),y.coerceIn(-1f,1f))
                result.success(true)
            }
            "setMorphAnchor" -> {
                if (!deepseek) return result.success(false)
                val args = call.arguments as? Map<*, *> ?: return result.success(false)
                val x = (args["x"] as? Number)?.toFloat() ?: return result.success(false)
                val y = (args["y"] as? Number)?.toFloat() ?: return result.success(false)
                if (!x.isFinite() || !y.isFinite() || x !in 0f..1f || y !in 0f..1f) return result.success(false)
                viewPrefs.edit().putFloat("anchorX",x).putFloat("anchorY",y).apply()
                companion.anchorDeepseek(x,y);result.success(true)
            }
            "setDeepseekAppearance" -> {
                if (!deepseek) return result.success(false)
                val args = call.arguments as? Map<*, *> ?: return result.success(false)
                val allowed = setOf("key11","key12","Clothes1","Clothes4","MouthPressLipOpen","smallForm")
                val normalized = mutableMapOf<String,Float>()
                for ((key,raw) in args) {
                    if (key !is String || key !in allowed) return result.success(false)
                    var value = (raw as? Number)?.toFloat() ?: return result.success(false)
                    if (!value.isFinite()) return result.success(false)
                    value = when(key) { "Clothes1" -> if(value<.75f) .5f else 1f
                        "MouthPressLipOpen" -> DeepseekAvatarModel.mouthStyle(value)
                        "smallForm" -> value.coerceIn(0f,1f)
                        else -> if(value>=.5f) 1f else 0f }
                    normalized[key]=value
                }
                val edit=app.getSharedPreferences("deepseek_appearance",Context.MODE_PRIVATE).edit()
                normalized.forEach { (key,value) -> edit.putFloat(key,value) };edit.apply()
                companion.appearanceDeepseek(org.json.JSONObject(normalized as Map<*, *>).toString());result.success(true)
            }
            "start" -> { loadCurrentModel(); result.success(state()) }
            "getState" -> result.success(state())
            "setBackground" -> {
                val asset = call.arguments as? String
                if (asset !in setOf("assets/lingchat/background/day.webp", "assets/lingchat/background/night.webp")) {
                    result.error("invalid_background", "Unsupported stage background", null)
                } else {
                    companion.setStageBackground(asset!!)
                    result.success(null)
                }
            }
            "setBackgroundDepth" -> {
                val args = call.arguments as? Map<*, *>
                val strength = (args?.get("strength") as? Number)?.toFloat() ?: .55f
                companion.setStageDepth(args?.get("enabled") == true, strength)
                result.success(null)
            }
            "reloadModel" -> { loadCurrentModel(); result.success(null) }
            "setVisible" -> {
                val visible = call.arguments == true
                if (stageVisible != visible) {
                    CaicaiDiagnostics.record(app, "stage_visibility", "visible=$visible")
                    stageVisible = visible
                    if (!visible && hostActive) suspendStageInputs()
                    CaicaiStageVisibility.apply(root, visible)
                    if (hostActive) {
                        if (visible) companion.onHostResume() else companion.onHostPause()
                    }
                }
                result.success(null)
            }
            "setKeyboardVisible" -> {
                setKeyboardVisible(call.arguments == true)
                result.success(null)
            }
            "resetStage" -> {
                stageScale = 1f; stageX = 0f; stageY = 0f
                applyStage(); result.success(null)
            }
            "idleContext" -> { companion.setIdleContext((call.arguments as? Number)?.toInt() ?: 0); result.success(true) }
            "setForm" -> { smallForm = call.arguments == true; companion.setSmallForm(smallForm); result.success(true) }
            "previewDeepseekForm" -> {
                if (!deepseek || renderStatus != "ready" || !hostActive || editSnapshot != null) return result.success(false)
                val preview = DeepseekAvatarModel.FormPreview.values().firstOrNull { it.name == call.arguments }
                    ?: return result.success(false)
                companion.previewDeepseekForm(preview)
                result.success(true)
            }
            "setSceneSize" -> {
                val a=call.arguments as? Map<*, *>
                val width=(a?.get("width") as? Number)?.toFloat() ?: 0f
                val height=(a?.get("height") as? Number)?.toFloat() ?: 0f
                if(width.isFinite() && height.isFinite() && width>0 && height>0) sceneRatio=height/width
                companion.setCaicaiScene(width,height)
                result.success(true)
            }
            "exportLive2DDiagnostics" -> result.success(org.json.JSONObject()
                .put("schema","caicai-runtime-v287").put("state",org.json.JSONObject(state()))
                .put("events",org.json.JSONArray(CaicaiDiagnostics.events(app)))
                .put("frames",org.json.JSONObject(companion.frameDiagnostics())).toString())
            "setEmotion" -> {
                val a=call.arguments as? Map<*, *>
                companion.presentCaicaiEmotion(a?.get("event")?.toString() ?: "manual-${System.nanoTime()}",
                    a?.get("emotion")?.toString() ?: call.arguments?.toString() ?: "normal")
                result.success(true)
            }
            "previewEmotion" -> { setStageFrozen(false); companion.setEmotion(call.arguments?.toString() ?: "normal"); result.success(true) }
            "parameters" -> companion.motionParameters { json -> main.post { result.success(json) } }
            "expression" -> {
                val name = call.arguments?.toString() ?: ""
                setStageFrozen(false)
                if (name in setOf("1白袜", "丝袜带子", "双马尾", "发带")) companion.persistCaicaiExpression(name)
                else companion.playTimedPreset(name)
                result.success(true)
            }
            "static" -> {
                motionEpoch++
                if (deepseek) cancelDeepseekInteractions()
                companion.stopConversationPlan()
                companion.clearParameterPlan()
                companion.setCompositeTestMotion("live")
                setStageFrozen(call.arguments == true)
                result.success(true)
            }
            "earTwitch" -> { companion.triggerEarTwitch(); result.success(true) }
            "getMotionTuning" -> result.success(mapOf("gain" to motionGain,"speed" to motionSpeed,"pivot" to legPivot))
            "setMotionTuning" -> {
                val a=call.arguments as? Map<*, *>
                fun bounded(key:String,old:Float,min:Float,max:Float):Float {
                    val v=(a?.get(key) as? Number)?.toFloat() ?: return old
                    return if(v.isFinite()) v.coerceIn(min,max) else old
                }
                motionGain=bounded("gain",motionGain,.5f,1.5f)
                motionSpeed=bounded("speed",motionSpeed,.65f,1.6f)
                legPivot=bounded("pivot",legPivot,.65f,.98f)
                viewPrefs.edit().putFloat("motionGain",motionGain).putFloat("motionSpeed",motionSpeed).putFloat("legPivot",legPivot).apply()
                companion.tuneCaicaiMotion(motionGain,motionSpeed,legPivot)
                result.success(true)
            }
            "stageTouch" -> {
                val a=call.arguments as? Map<*, *>
                val x=(a?.get("x") as? Number)?.toFloat()
                val y=(a?.get("y") as? Number)?.toFloat()
                val action=(a?.get("action") as? Number)?.toInt()
                if(x!=null && y!=null && action!=null && x.isFinite() && y.isFinite() && editSnapshot==null
                    && interactive && (!deepseek || renderStatus=="ready")) {
                    if(deepseek && (action==0 || action==2)) lookDeepseek(true,x*2-1,1-y*2)
                    trackHeadStroke(action,x*companion.width,y*companion.height)
                }
                result.success(null)
            }
            "headPat" -> { pat(false,false); result.success(true) }
            "headPatRare" -> { pat(false,true); result.success(true) }
            "headSweep" -> {
                setStageFrozen(false)
                companion.setCompositeTestMotion(call.arguments?.toString() ?: "live")
                result.success(true)
            }
            "beginEdit" -> {
                motionEpoch++
                if (deepseek) cancelDeepseekInteractions()
                companion.stopConversationPlan()
                companion.clearParameterPlan()
                editSnapshot = floatArrayOf(stageScale, stageX, stageY, *headBox)
                setStageFrozen(true)
                // Suspending DeepSeek invalidates its previous GL hit transform.
                // Ask for the new one only after the editor becomes visible.
                result.success(editState(readHead = !deepseek))
            }
            "readHeadBox" -> {
                if (!interactive || editSnapshot == null || renderStatus != "ready") return result.success(null)
                result.success(editState()["headRect"])
            }
            "previewStage" -> {
                val a = call.arguments as? Map<*, *>
                stageScale = (a?.get("scale") as? Number)?.toFloat()?.coerceIn(.35f, 6f) ?: stageScale
                stageX = (a?.get("x") as? Number)?.toFloat() ?: stageX
                stageY = (a?.get("y") as? Number)?.toFloat() ?: stageY
                applyStage(false); result.success(editState())
            }
            "previewHeadBox" -> {
                val a = call.arguments as? List<*>
                if (editSnapshot == null || !interactive || a?.size != 4) return result.success(false)
                val top = FloatArray(2); val bottom = FloatArray(2)
                if (!companion.screenToModelNormalized((a[0] as Number).toFloat(), (a[1] as Number).toFloat(), top)
                    || !companion.screenToModelNormalized((a[2] as Number).toFloat(), (a[3] as Number).toFloat(), bottom)) {
                    return result.success(false)
                }
                headBox = floatArrayOf(top[0],top[1],bottom[0],bottom[1])
                result.success(editState())
            }
            "finishEdit" -> {
                if (call.arguments != true) editSnapshot?.let {
                    stageScale=it[0]; stageX=it[1]; stageY=it[2]; headBox=it.copyOfRange(3,7)
                }
                editSnapshot=null; applyStage(call.arguments == true)
                if (call.arguments == true) viewPrefs.edit().putFloat("headLeft",headBox[0]).putFloat("headTop",headBox[1])
                    .putFloat("headRight",headBox[2]).putFloat("headBottom",headBox[3]).apply()
                setStageFrozen(false); result.success(true)
            }
            "adjustStage" -> { stageAdjustment = call.arguments == true; result.success(true) }
            "resetPresets" -> { if(deepseek) {motionEpoch++;companion.stopConversationPlan();companion.previewDeepseek("{}")} ; companion.clearParameterPlan(); companion.setSmallForm(smallForm); result.success(true) }
            "stopMotion" -> { motionEpoch++; companion.stopConversationPlan(); result.success(true) }
            "motionPlan" -> {
                val args = call.arguments as? Map<*, *>
                val plan = org.json.JSONArray(args?.get("frames") as? List<*> ?: emptyList<Any>()).toString()
                companion.startParameterPlan(plan, args?.get("face")?.toString() ?: "", args?.get("action")?.toString() ?: "", args?.get("wink")?.toString() ?: "")
                CaicaiDiagnostics.record(app, "motion_plan_submitted", org.json.JSONObject(args ?: emptyMap<Any, Any>()).toString())
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    fun backgroundMotion(x: Float, y: Float, reset: Boolean = false) {
        if (!disposed && (reset || hostActive && stageVisible)) companion.setStageMotion(x, y, reset)
    }

    fun stopForDeletion() { dispose() }

    fun reloadModel() { if (!disposed) main.post(::loadCurrentModel) }
    fun hostResume() {
        if (hostActive) return
        CaicaiDiagnostics.record(app, "host_resume")
        hostActive = true
        if (!disposed && stageVisible) {
            companion.onHostResume()
            companion.requestRender()
        }
    }
    private fun setStageFrozen(enabled: Boolean) {
        stageFrozen = enabled
        companion.setStaticMode(enabled)
    }

    private fun suspendStageInputs() {
        motionEpoch++
        speechLease = -1
        strokeDistance = 0f
        patCandidate = false
        patTriggered = false
        if (deepseek) cancelDeepseekInteractions() else companion.setLookTarget(false, 0f, 0f)
        companion.stopConversationPlan()
        // Drop any open mouth before pausing. While hidden, the PCM ticker
        // keeps tracking playback but cannot keep filling the GL queue.
        companion.setSpeechPlayback(false)
        companion.setSpeechAmplitude(0f)
    }

    fun hostPause() {
        if (!hostActive) return
        CaicaiDiagnostics.record(app, "host_pause")
        hostActive = false
        if (!disposed) {
            suspendStageInputs()
            companion.clearParameterPlan()
            if (stageVisible) companion.onHostPause()
        }
    }
    fun setKeyboardVisible(visible: Boolean) {
        if (!disposed && keyboardVisible != visible) {
            keyboardVisible = visible
            // Input never freezes the model. GLSurfaceView retains the tested native composition.
            companion.requestRender()
            CaicaiDiagnostics.record(app, if (visible) "keyboard_open" else "keyboard_closed")
        }
    }

    fun state(): Map<String, String> = mapOf(
        "status" to renderStatus, "detail" to renderDetail, "surface" to companion.surfaceDiagnostics(),
        "background" to companion.backgroundDiagnostics(),
        "feature" to "caicai_live2d", "execution_id" to executionId, "profile" to profile,
        "view_attached" to companion.isAttachedToWindow.toString(), "view_shown" to companion.isShown.toString(),
        "view_alpha" to companion.alpha.toString(), "keyboard_visible" to keyboardVisible.toString(),
        "scene_ratio" to sceneRatio.toString(),
        "right_ear_default_x" to CaicaiRightEarAdjustment.X.toString(),
        "right_ear_default_y" to CaicaiRightEarAdjustment.Y.toString(),
        "right_ear_default_rotation_degrees" to CaicaiRightEarAdjustment.ROTATION_DEGREES.toString(),
        "right_ear_default_units" to "unadjusted_ear_width; x:right y:up rotation:counterclockwise",
        "trigger_source" to "chat_stage", "continuation_owner" to "CaicaiGL",
        "phase" to if (disposed) "disposed" else if (!hostActive || !stageVisible) "paused" else renderStatus,
        "planning_rounds" to "0", "tool_calls" to "0", "committed_mutations" to "0",
        "continuation_requested" to "false", "terminal" to disposed.toString(),
        "preempt" to (!hostActive || !stageVisible).toString(), "late_write" to "false",
        "usage_lane" to "local_render_no_network",
    )

    private fun loadCurrentModel() {
        motionEpoch++
        if(deepseek) cancelDeepseekInteractions()
        if (disposed) return
        loadIdentity = "$executionId:${++loadSequence}"
        val models = repository.currentModels()
        if (!models.available) {
            renderStatus = "missing"
            renderDetail = models.detail
            CaicaiDiagnostics.record(app, "model_missing", models.detail)
            send("onModelMissing", mapOf("detail" to models.detail))
            return
        }
        renderStatus = "loading"
        renderDetail = if(deepseek) "正在加载DeepSeek原分辨率模型" else "正在加载菜菜女仆与三配件"
        awaitingModelStart = true
        modelStarted = false
        CaicaiDiagnostics.record(app, "render_loading")
        // A single requestRender may arrive before the hybrid view has a
        // nonzero SurfaceView size. Keep drawing until the model completes.
        companion.renderMode = GLSurfaceView.RENDERMODE_CONTINUOUSLY
        // Match MainActivity.loadModels() of the v0.1.42 lab. Do not pass all
        // ZIP expressions as startup expressions or change its motion engine.
        if (deepseek) companion.loadDeepseek(models.maid!!,loadIdentity) else companion.loadModels(
            models.maid!!, models.accessory!!, true,
            SenMotionMode.EV_FAITHFUL.id,
            SenRenderOptions.DEFAULT_EV_BODY_FOLLOW_STRENGTH,
            CompositeOutfit.MAID_WITH_SEN_ACCESSORIES.id,
        )
        // The editor may have paused continuous GL; one frame still needs to
        // consume the newly queued model request before it can report ready.
        applyStage()
        companion.requestRender()
    }

    private fun handleStageTouch(view: View, event: MotionEvent): Boolean {
        if (!interactive) return false
        if (!stageAdjustment) {
            // Flutter forwards the exposed stage's pointer stream. Native delivery can be
            // delayed by the platform-view gesture arena; do not process it a second time.
            return true
        }
        scaleDetector.onTouchEvent(event)
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> { lastX = event.x; lastY = event.y }
            MotionEvent.ACTION_MOVE -> {
                if (!scaleDetector.isInProgress && event.pointerCount == 1) {
                    stageX = (stageX + 2f * (event.x - lastX) / view.width.coerceAtLeast(1))
                        .coerceIn(-2f, 2f)
                    stageY = (stageY - 2f * (event.y - lastY) / scenePixelHeight())
                        .coerceIn(-2f, 2f)
                    applyStage()
                }
                lastX = event.x; lastY = event.y
            }
            MotionEvent.ACTION_POINTER_UP -> {
                val remaining = if (event.actionIndex == 0) 1 else 0
                if (remaining < event.pointerCount) { lastX = event.getX(remaining); lastY = event.getY(remaining) }
            }
            MotionEvent.ACTION_UP -> { lastX = event.x; lastY = event.y }
        }
        return true
    }

    private fun editState(readHead: Boolean = true): Map<String, Any?> {
        val a=FloatArray(2); val b=FloatArray(2)
        val valid=readHead && companion.screenToModelNormalized(0f,0f,a) && companion.screenToModelNormalized(1f,1f,b)
        val rect=if(valid && b[0]!=a[0] && b[1]!=a[1]) listOf(
            (headBox[0]-a[0])/(b[0]-a[0]), (headBox[1]-a[1])/(b[1]-a[1]),
            (headBox[2]-a[0])/(b[0]-a[0]), (headBox[3]-a[1])/(b[1]-a[1])) else null
        return mapOf("scale" to stageScale,"x" to stageX,"y" to stageY,"headRect" to rect)
    }
    private fun trackHeadStroke(action:Int,x:Float,y:Float) {
        val point=FloatArray(2)
        val inside=companion.screenToModelNormalized(x/companion.width.coerceAtLeast(1),y/companion.height.coerceAtLeast(1),point)
            && point[0] in headBox[0]..headBox[2] && point[1] in headBox[1]..headBox[3]
        when(action) {
            0 -> { lastX=x; lastY=y; strokeDistance=0f; patCandidate=inside;
                patTriggered=false; patStartedAt=android.os.SystemClock.uptimeMillis() }
            2 -> {
                // Once a stroke is accepted, the held gesture owns its face until
                // UP/CANCEL. Idle head movement may move the hit box away from
                // the finger; that is not a release.
                if(!inside && !patTriggered) patCandidate=false
                strokeDistance+=kotlin.math.hypot(x-lastX,y-lastY)
                lastX=x; lastY=y
                if(patCandidate && !patTriggered && android.os.SystemClock.uptimeMillis()-patStartedAt>=120
                    && strokeDistance>maxOf(34*root.resources.displayMetrics.density,companion.width*.075f)) {
                    patTriggered=true; pat(true,Math.random()<.10)
                }
            }
            1,3 -> {
                strokeDistance=0f;patCandidate=false;patTriggered=false
                if(deepseek) {
                    val seq=interactionSequence;val asset=loadIdentity
                    companion.releaseDeepseekPat {interactionCurrent(asset,seq)}
                } else companion.releaseHeadPat()
            }
        }
    }
    private fun pat(held:Boolean,rare:Boolean,preview:Boolean=false) {
        if(deepseek) {
            if(!interactionCurrent(loadIdentity,interactionSequence,preview)) return
            motionEpoch++;speechLease=-1;deepseekSpeechSequence++
            val seq=++interactionSequence;val asset=loadIdentity
            setStageFrozen(false)
            companion.beginDeepseekPat(held,rare) {interactionCurrent(asset,seq,preview)}
            CaicaiDiagnostics.record(app,"deepseek_head_pat_started","held=$held rare=$rare")
            return
        }
        setStageFrozen(false)
        companion.triggerEarTwitch()
        companion.beginCaicaiPat(held,rare)
        CaicaiDiagnostics.record(app,"head_pat_started","held=$held rare=$rare")
    }
    private fun interactionCurrent(asset:String,seq:Long,allowHidden:Boolean=false):Boolean = !disposed && hostActive && (stageVisible || allowHidden) &&
        renderStatus=="ready" && editSnapshot==null && loadIdentity==asset && interactionSequence==seq &&
        profileGeneration==Live2DProfiles.generation && profile==Live2DProfiles.selected(app)
    private fun lookDeepseek(active:Boolean,x:Float,y:Float) {
        val seq=interactionSequence;val asset=loadIdentity
        if(!interactionCurrent(asset,seq)) return
        companion.lookDeepseek(active,x,y) {interactionCurrent(asset,seq)}
    }
    private fun cancelDeepseekInteractions() {
        interactionSequence++;strokeDistance=0f;patCandidate=false;patTriggered=false
        companion.suspendDeepseek()
    }
    private val pointerWindowOrigin = IntArray(2)
    fun observeWindowTouch(x:Float,y:Float,width:Int,height:Int) {
        if (!interactive || editSnapshot != null) return
        val point = if (deepseek) {
            companion.getLocationInWindow(pointerWindowOrigin)
            Live2DTouchCoordinates.stage(x,y,pointerWindowOrigin[0],pointerWindowOrigin[1],companion.width,companion.height)
        } else Live2DTouchCoordinates.window(x,y,width,height)
        if (point != null) observeTouch(point[0],point[1])
    }
    fun observeTouch(x: Float, y: Float) {
        if (interactive && editSnapshot == null) {
            if(deepseek) lookDeepseek(true,x,y) else companion.setLookTarget(true,x,y)
        }
    }
    private fun scenePixelHeight(): Float = if(sceneRatio>0) companion.width.coerceAtLeast(1)*sceneRatio else companion.height.coerceAtLeast(1).toFloat()
    private fun applyStage(persist: Boolean = true) {
        val limit = .9f + .5f * stageScale
        stageX = stageX.coerceIn(-limit, limit); stageY = stageY.coerceIn(-limit, limit)
        companion.setStageTransform(stageScale, stageX, stageY)
        if (persist) viewPrefs.edit().putFloat("scale", stageScale).putFloat("x", stageX).putFloat("y", stageY).apply()
        companion.requestRender()
    }

    fun refreshPreferences() {
        if (disposed) return
        if (profile != Live2DProfiles.selected(app)) { dispose(); return }
        if (deepseek) {
            motionEpoch++;deepseekSpeechSequence++;speechLease=-1;cancelDeepseekInteractions()
            companion.anchorDeepseek(viewPrefs.getFloat("anchorX",.5f),viewPrefs.getFloat("anchorY",.21504237f))
            val restoredAppearance=app.getSharedPreferences("deepseek_appearance",Context.MODE_PRIVATE).all.toMutableMap()
            for (key in listOf("key11","key12","Clothes1","Clothes4","MouthPressLipOpen"))
                if(!restoredAppearance.containsKey(key)) restoredAppearance[key]=when(key) { "Clothes1" -> 1f; "MouthPressLipOpen" -> -1f; else -> 0f }
            if(!restoredAppearance.containsKey("smallForm")) restoredAppearance["smallForm"]=.55f
            companion.appearanceDeepseek(org.json.JSONObject(restoredAppearance).toString())
            // A settings-only restore can reuse this stage. Drop any temporary size.
            companion.setSmallForm(smallForm)
        }
        if (!deepseek) companion.restoreCaicaiAppearance()
        val restored = CaicaiStagePreferences.read(viewPrefs)
        val previous = CaicaiStagePreferences(motionGain, motionSpeed, legPivot,
            stageScale, stageX, stageY, headBox[0], headBox[1], headBox[2], headBox[3])
        val changed = restored != previous
        motionGain = restored.motionGain; motionSpeed = restored.motionSpeed; legPivot = restored.legPivot
        stageScale = restored.scale; stageX = restored.x; stageY = restored.y; headBox = restored.headBox()
        // An editor opened before restore must not later put its old snapshot back.
        editSnapshot?.let { editSnapshot = floatArrayOf(stageScale, stageX, stageY, *headBox) }
        if (changed) restored.applyTo(companion, previous)
        CaicaiDiagnostics.record(app, "stage_preferences_restored", "execution_id=$executionId changed=$changed")
    }

    fun speechPlayback(playing: Boolean, audition: Int = 0) { if (interactive) companion.setSpeechPlayback(playing, audition) }
    fun speechAmplitude(value: Float) { if (interactive) companion.setSpeechAmplitude(value) }
    fun speechMouth(value: Float, width: Float, opening: Float) {
        if (interactive) companion.setSpeechMouth(value, width, opening)
    }

    override fun onStatus(status: String) {
        if (!deepseek && awaitingModelStart && status.startsWith("原生渲染：准备加载菜菜女仆主模型")) {
            modelStarted = true
        }
        renderDetail = status
        CaicaiDiagnostics.record(app, "render_status", status)
        send("onStatus", mapOf("detail" to status))
    }
    override fun onProfileLoaded(identity: String) {
        if (!disposed && identity == loadIdentity && profile == Live2DProfiles.selected(app)
            && profileGeneration == Live2DProfiles.generation) modelStarted = true
    }
    override fun onReady(detail: String) {
        if (disposed || profile != Live2DProfiles.selected(app) || profileGeneration != Live2DProfiles.generation) return
        // A surface recreation can report the old model as ready before the
        // queued import load starts. That callback must not verify the ZIP.
        if (awaitingModelStart && !modelStarted) {
            CaicaiDiagnostics.record(app, "stale_surface_ready_ignored")
            return
        }
        val newlyLoaded = awaitingModelStart && modelStarted
        awaitingModelStart = false
        renderStatus = "ready"
        renderDetail = detail
        CaicaiDiagnostics.record(app, "render_ready", detail)
        CaicaiDiagnostics.record(app, "first_model_frame", companion.surfaceDiagnostics())
        if (newlyLoaded) {
            val confirmedIdentity = loadIdentity
            main.post {
                if (!disposed && loadIdentity == confirmedIdentity) runCatching {
                    if(Live2DProfiles.confirm(app,profile,profileGeneration)) repository.confirmPendingImport()
                }.onFailure { onError(it) }
            }
        }
        main.post {
            if (!disposed) companion.renderMode = GLSurfaceView.RENDERMODE_CONTINUOUSLY
        }
        send("onReady", mapOf("detail" to detail))
    }
    override fun onError(error: Throwable) {
        awaitingModelStart = false
        renderStatus = "error"
        renderDetail = error.message ?: error.javaClass.simpleName
        CaicaiDiagnostics.record(app, "render_error", error.stackTraceToString())
        send("onError", mapOf("detail" to renderDetail))
        // A GL/host failure is not proof that the imported ZIP is invalid.
        // Retain the package and the actual error for retry and diagnostics.
        main.post { if (!disposed) companion.renderMode = GLSurfaceView.RENDERMODE_WHEN_DIRTY }
    }
    override fun onMotionDiagnosticStep(label: String, index: Int, total: Int) = Unit
    override fun onMotionDiagnosticComplete(report: String) = Unit
    override fun onCompositeReport(report: String) = Unit
    override fun onMaidHairPointPicked(anchorJson: String, frontHairExperiment: Boolean) = Unit

    private fun send(name: String, payload: Any) {
        main.post { if (!disposed) channel.invokeMethod(name, payload) }
    }

    companion object {
        private const val FRONT_HAIR_POINT = "{\"drawableId\":\"ArtMesh386\"," +
            "\"triangleVertexIds\":[129,130,120]," +
            "\"barycentricWeights\":[0.010805397,0.35519314,0.6340015]}"
    }
}

/** A single native renderer owner for the chat stage. */
/** Keep creation failures observable through the same Dart channel, including start. */
private class CaicaiFailedPlatformView(context: Context, messenger: BinaryMessenger,
    viewId: Int, error: Throwable) : PlatformView {
    private val root = FrameLayout(context)
    private val channel = MethodChannel(messenger, "ai_companion/caicai_live2d/view/$viewId")
    init {
        channel.setMethodCallHandler { call, result ->
            if (call.method == "start" || call.method == "getState")
                result.success(mapOf("status" to "error", "detail" to
                    "原生画面创建失败：${error.javaClass.simpleName}"))
            else result.success(null)
        }
    }
    override fun getView(): View = root
    override fun dispose() { channel.setMethodCallHandler(null) }
}

object CaicaiRuntime {
    @Volatile private var active = WeakReference<CaicaiPlatformView>(null)

    @Synchronized internal fun attach(view: CaicaiPlatformView) {
        active.get()?.takeIf { it !== view }?.dispose()
        active = WeakReference(view)
    }
    @Synchronized internal fun detach(view: CaicaiPlatformView) {
        if (active.get() === view) active.clear()
    }
    fun observeTouch(x: Float, y: Float) = active.get()?.observeTouch(x,y)
    fun observeWindowTouch(x:Float,y:Float,width:Int,height:Int) = active.get()?.observeWindowTouch(x,y,width,height)
    fun hasActiveView(): Boolean = active.get() != null
    fun backgroundMotion(x: Float, y: Float, reset: Boolean = false) = active.get()?.backgroundMotion(x, y, reset)
    fun speechPlayback(playing: Boolean, audition: Int = 0) = active.get()?.speechPlayback(playing, audition)
    fun speechAmplitude(value: Float) = active.get()?.speechAmplitude(value)
    fun speechAmplitude(value: Float, width: Float, opening: Float) = active.get()?.speechMouth(value,width,opening)
    fun control(method: String, arguments: Any?, result: MethodChannel.Result) {
        val view = active.get()
        if (view == null) result.success(false) else view.onMethodCall(MethodCall(method, arguments), result)
    }
    fun releaseModel() = active.get()?.stopForDeletion()
    fun refreshPreferences() = active.get()?.refreshPreferences()
    fun reloadModel() = active.get()?.reloadModel()
    fun onHostResume() = active.get()?.hostResume()
    fun onHostPause() = active.get()?.hostPause()
    fun setKeyboardVisible(visible: Boolean) = active.get()?.setKeyboardVisible(visible)
    fun state(): Map<String, String> = active.get()?.state()
        ?: mapOf("status" to "not_open", "detail" to "请打开聊天画面验证模型")
}
