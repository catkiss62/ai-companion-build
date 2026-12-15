package com.catkiss.senlive2dcompanion;

import android.content.Context;
import android.graphics.Color;
import android.graphics.PixelFormat;
import android.opengl.GLSurfaceView;
import android.util.AttributeSet;
import android.view.View;

import java.io.BufferedReader;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.util.Collections;
import java.util.List;

/**
 * Transparent Sen portrait layer that can be copied into the AI companion's middle stage.
 *
 * <p>This class owns OpenGL configuration, render-thread dispatch and Cubism resource lifetime.
 * The current Android app is only a test harness around this view. A host should call
 * {@link #onHostResume()}, {@link #onHostPause()} and {@link #release()} from the matching owner
 * lifecycle. One released instance must not be reused.</p>
 */
public final class CaicaiCompanionView extends GLSurfaceView implements SenCompanionController {
    public interface Listener {
        // Renderer callbacks arrive on the GL thread. UI hosts must marshal them to their UI
        // thread; the included MainActivity demonstrates that boundary.
        void onStatus(String status);
        void onReady(String detail);
        default void onProfileLoaded(String identity) { }
        void onError(Throwable error);
        void onMotionDiagnosticStep(String label, int index, int total);
        void onMotionDiagnosticComplete(String report);
        void onCompositeReport(String report);
        void onMaidHairPointPicked(String anchorJson, boolean frontHairExperiment);
    }

    public static final String DEFAULT_PROFILE_ASSET = "sen-default-profile-v1.json";

    private static final Listener NO_OP_LISTENER = new Listener() {
        @Override public void onStatus(String status) { }
        @Override public void onReady(String detail) { }
        @Override public void onError(Throwable error) { }
        @Override public void onMotionDiagnosticStep(String label, int index, int total) { }
        @Override public void onMotionDiagnosticComplete(String report) { }
        @Override public void onCompositeReport(String report) { }
        @Override public void onMaidHairPointPicked(String anchorJson,
                                                    boolean frontHairExperiment) { }
    };

    private static final java.util.concurrent.Semaphore FRAMEWORK_OWNER =
            new java.util.concurrent.Semaphore(1, true);
    private volatile boolean ownsFramework;
    private boolean surfaceThreadDetached;
    private volatile int contexts, surfaces;
    private static final java.util.concurrent.atomic.AtomicInteger NEXT_VIEW_ID =
            new java.util.concurrent.atomic.AtomicInteger();
    private final int diagnosticViewId = NEXT_VIEW_ID.incrementAndGet();
    private volatile long resumeNanos, firstModelFrameMs = -1;
    private volatile long ownerWaitMs, contextInitMs, surfaceChangedMs;
    private volatile String renderSize="0x0";
    public String renderSize() { return renderSize; }
    private volatile long frames;
    private long nextFrameNanos;
    private final java.util.concurrent.CountDownLatch releaseComplete =
            new java.util.concurrent.CountDownLatch(1);
    private String readyAfterDraw;
    private String profileAfterDraw;
    private boolean frameFailed;
    private final CaicaiFrameDiagnostics frameDiagnostics=new CaicaiFrameDiagnostics();
    public String frameDiagnostics() { return frameDiagnostics.export(); }
    public void setCaicaiScene(float w,float h) { queueRenderer(()->renderer.setCaicaiScene(w,h)); }
    public void setStageBackground(String asset) { queueRenderer(()->renderer.setCaicaiBackground(asset)); }
    public void setStageDepth(boolean enabled, float strength) { queueRenderer(()->renderer.setCaicaiDepth(enabled,strength)); }
    public void setStageMotion(float x,float y) { setStageMotion(x,y,false); }
    public void setStageMotion(float x,float y,boolean reset) {
        queueRenderer(()->renderer.setCaicaiBackgroundMotion(x,y,reset));
    }
    public String backgroundDiagnostics() { return renderer.caicaiBackgroundDiagnostics(); }
    public void presentCaicaiEmotion(String id,String emotion) { queueRenderer(()->renderer.presentCaicaiEmotion(id,emotion)); }
    public void beginCaicaiPat(boolean held,boolean rare) { queueRenderer(()->renderer.beginCaicaiPat(held,rare)); }
    private final SenRenderer renderer;
    private volatile Listener listener = NO_OP_LISTENER;
    private volatile boolean released;

    public CaicaiCompanionView(Context context) {
        this(context, null);
    }

    public CaicaiCompanionView(Context context, AttributeSet attrs) {
        super(context, attrs);
        setBackgroundColor(Color.TRANSPARENT);
        getHolder().setFormat(PixelFormat.TRANSLUCENT);
        setEGLContextClientVersion(2);
        setEGLConfigChooser(8, 8, 8, 8, 24, 0);
        renderer = new SenRenderer(context, new SenRenderer.Listener() {
            @Override public void onStatus(String status) {
                listener.onStatus(status);
            }

            @Override public void onProfileLoaded(String identity) { profileAfterDraw=identity; }

            @Override public void onReady(String detail) {
                readyAfterDraw = detail;
            }

            @Override public void onError(Throwable error) {
                frameFailed = true;
                readyAfterDraw = null;
                profileAfterDraw = null;
                listener.onError(error);
            }

            @Override public void onMotionDiagnosticStep(String label, int index, int total) {
                listener.onMotionDiagnosticStep(label, index, total);
            }

            @Override public void onMotionDiagnosticComplete(String report) {
                listener.onMotionDiagnosticComplete(report);
            }

            @Override public void onCompositeReport(String report) {
                listener.onCompositeReport(report);
            }
            @Override public void onMaidHairPointPicked(String anchorJson,
                                                        boolean frontHairExperiment) {
                listener.onMaidHairPointPicked(anchorJson, frontHairExperiment);
            }
        });
        setRenderer(new GLSurfaceView.Renderer() {
            @Override public void onSurfaceCreated(javax.microedition.khronos.opengles.GL10 gl,
                    javax.microedition.khronos.egl.EGLConfig config) {
                if (released) return;
                long started = System.nanoTime();
                if (!ownsFramework) {
                    FRAMEWORK_OWNER.acquireUninterruptibly();
                    ownsFramework = true;
                }
                ownerWaitMs = (System.nanoTime() - started) / 1_000_000L;
                if (released) return;
                contexts++;
                started = System.nanoTime();
                renderer.onSurfaceCreated(gl, config);
                contextInitMs = (System.nanoTime() - started) / 1_000_000L;
            }
            @Override public void onSurfaceChanged(javax.microedition.khronos.opengles.GL10 gl,
                    int width, int height) {
                if (!released) {
                    surfaces++;
                    long started = System.nanoTime();
                    renderer.onSurfaceChanged(gl, width, height);
                    surfaceChangedMs = (System.nanoTime() - started) / 1_000_000L;
                    renderSize=width+"x"+height;
                }
            }
            @Override public void onDrawFrame(javax.microedition.khronos.opengles.GL10 gl) {
                if (released) return;
                long delay = nextFrameNanos - System.nanoTime();
                if (delay > 0) java.util.concurrent.locks.LockSupport.parkNanos(delay);
                if (released) return;
                nextFrameNanos = System.nanoTime() + 16_666_667L;
                frameFailed = false;
                renderer.onDrawFrame(gl);
                frames++;
                if (!frameFailed && renderer.hasCaicaiModel() &&
                        resumeNanos > 0 && firstModelFrameMs < 0) {
                    firstModelFrameMs = (System.nanoTime() - resumeNanos) / 1_000_000L;
                }
                frameDiagnostics.frame(System.nanoTime(),!frameFailed && renderer.hasCaicaiModel(),
                    ()->renderer.caicaiFrameTrace());
                // Resource-ready alone is not a successful model frame.
                if (!frameFailed && readyAfterDraw != null) {
                    String detail = readyAfterDraw;
                    readyAfterDraw = null;
                    if(profileAfterDraw!=null) {String identity=profileAfterDraw;profileAfterDraw=null;listener.onProfileLoaded(identity);}
                    listener.onReady(detail);
                }
            }
        });
        setRenderMode(RENDERMODE_CONTINUOUSLY);
        setPreserveEGLContextOnPause(true);
    }

    public void setListener(Listener listener) {
        this.listener = listener == null ? NO_OP_LISTENER : listener;
    }

    /** Loads the imported model with Sen's bundled baseline and a built-in outfit ID. */
    public void loadModel(File modelFile, boolean autoIdle, String outfitId) {
        loadModel(modelFile, Collections.emptyList(), autoIdle,
                SenMotionMode.ORIGINAL.id, outfitId);
    }

    /** Loads the model with one of the isolated autonomous motion modes. */
    public void loadModel(File modelFile, boolean autoIdle, String motionModeId,
                          String outfitId) {
        loadModel(modelFile, Collections.emptyList(), autoIdle, motionModeId, outfitId);
    }

    public void loadModel(File modelFile, boolean autoIdle, String motionModeId,
                          float evBodyFollowStrength, String outfitId) {
        loadModel(modelFile, Collections.emptyList(), autoIdle, motionModeId,
                evBodyFollowStrength, outfitId);
    }

    /** Loads the imported model and optionally enables named ZIP expressions at startup. */
    public void loadModel(File modelFile, List<String> startupExpressions,
                          boolean autoIdle, String outfitId) {
        loadModel(modelFile, startupExpressions, autoIdle, SenMotionMode.ORIGINAL.id, outfitId);
    }

    public void loadModel(File modelFile, List<String> startupExpressions,
                          boolean autoIdle, String motionModeId, String outfitId) {
        loadModel(modelFile, startupExpressions, autoIdle, motionModeId,
                SenRenderOptions.DEFAULT_EV_BODY_FOLLOW_STRENGTH, outfitId);
    }

    public void loadModel(File modelFile, List<String> startupExpressions,
                          boolean autoIdle, String motionModeId,
                          float evBodyFollowStrength, String outfitId) {
        if (released) {
            listener.onError(new IllegalStateException("CaicaiCompanionView 已释放，不能再次加载"));
            return;
        }
        if (modelFile == null || !modelFile.isFile()) {
            listener.onError(new IOException("Sen model3 文件不存在"));
            return;
        }
        final SenVtsProfile profile;
        try {
            profile = loadBundledProfile(getContext());
        } catch (IOException error) {
            listener.onError(error);
            return;
        }
        CompositeOutfit outfit = CompositeOutfit.fromId(outfitId);
        List<String> expressions = startupExpressions == null
                ? Collections.emptyList() : startupExpressions;
        queueRenderer(() -> renderer.requestModel(
                modelFile, modelFile, expressions, SenOutfitPresets.MAID.appearance, profile,
                new SenRenderOptions(autoIdle, SenMotionMode.fromId(motionModeId),
                        evBodyFollowStrength), outfit));
    }

    /** Loads the maid as the only primary model and Sen as a filtered three-accessory donor. */
    public void loadModels(File maidModelFile, File senModelFile,
                           boolean autoIdle, String motionModeId,
                           float evBodyFollowStrength, String outfitId) {
        if (released) {
            listener.onError(new IllegalStateException("CaicaiCompanionView 已释放，不能再次加载"));
            return;
        }
        if (maidModelFile == null || !maidModelFile.isFile()) {
            listener.onError(new IOException("菜菜女仆 model3 文件不存在"));
            return;
        }
        if (senModelFile == null || !senModelFile.isFile()) {
            listener.onError(new IOException("Sen model3 文件不存在"));
            return;
        }
        final SenVtsProfile profile;
        try {
            profile = loadBundledProfile(getContext());
        } catch (IOException error) {
            listener.onError(error);
            return;
        }
        CompositeOutfit outfit = CompositeOutfit.fromId(outfitId);
        queueRenderer(() -> renderer.requestModel(
                maidModelFile, senModelFile, Collections.emptyList(),
                SenOutfitPresets.MAID.appearance, profile,
                new SenRenderOptions(autoIdle, SenMotionMode.fromId(motionModeId),
                        evBodyFollowStrength), outfit));
    }

    public void persistCaicaiExpression(String name) {queueRenderer(()->renderer.persistCaicaiExpression(name));}
    public void restoreCaicaiAppearance() {queueRenderer(renderer::restoreCaicaiAppearance);}
    public void loadDeepseek(File file,String identity) {
        queueRenderer(()->renderer.requestDeepseek(file,identity));
    }
    public void previewDeepseek(String values) {queueRenderer(()->renderer.previewDeepseek(values));}
    public void previewDeepseek(String values,java.util.function.BooleanSupplier valid) {
        queueRenderer(()->{if(valid.getAsBoolean()) renderer.previewDeepseek(values);});
    }
    public void performDeepseek(String json,boolean speech,java.util.function.BooleanSupplier valid) {
        queueRenderer(()->{if(valid.getAsBoolean()) renderer.performDeepseek(json,speech);});
    }
    public void emotionDeepseek(String event,String value,java.util.function.BooleanSupplier valid) {
        queueRenderer(()->{if(valid.getAsBoolean()) renderer.emotionDeepseek(event,value);});
    }
    public void stopDeepseek(boolean speech,java.util.function.BooleanSupplier valid) {
        queueRenderer(()->{if(valid.getAsBoolean()) renderer.stopDeepseek(speech);});
    }
    public void appearanceDeepseek(String values) {queueRenderer(()->renderer.appearanceDeepseek(values));}
    public void anchorDeepseek(float x,float y) {queueRenderer(()->renderer.anchorDeepseek(x,y));}
    public void beginDeepseekPat(boolean held,boolean rare,java.util.function.BooleanSupplier valid) {
        queueRenderer(()->{if(valid.getAsBoolean()) renderer.beginDeepseekPat(held,rare);});
    }
    public void releaseDeepseekPat(java.util.function.BooleanSupplier valid) {
        queueRenderer(()->{if(valid.getAsBoolean()) renderer.releaseDeepseekPat();});
    }
    public void lookDeepseek(boolean active,float x,float y,java.util.function.BooleanSupplier valid) {
        queueRenderer(()->{if(valid.getAsBoolean()) renderer.setCaicaiLook(active,x,y);});
    }
    public void suspendDeepseek() {queueRenderer(renderer::suspendDeepseek);}
    public void setIdleContext(int flags) {queueRenderer(()->renderer.setIdleContext(flags));}
    public void previewDeepseekIdle(boolean grass,java.util.function.BooleanSupplier valid) {
        queueRenderer(()->{if(valid.getAsBoolean()) renderer.previewDeepseekIdle(grass);});
    }

    // BEGIN AI_COMPANION_HOST_EXTENSION
    public void motionParameters(java.util.function.Consumer<String> callback) {
        queueRenderer(() -> callback.accept(renderer.motionParameters()));
    }
    public void setSmallForm(boolean small) { queueRenderer(() -> renderer.setSmallForm(small)); }
    void previewDeepseekForm(DeepseekAvatarModel.FormPreview preview) {
        queueRenderer(() -> renderer.previewDeepseekForm(preview));
    }
    public void startParameterPlan(String json, String face, String action, String wink) {
        queueRenderer(() -> renderer.startParameterPlan(json, face, action, wink));
    }

    public void startParameterPlan(String json, String face, String action) {
        queueRenderer(() -> renderer.startParameterPlan(json, face, action));
    }
    public void clearParameterPlan() { queueRenderer(renderer::clearParameterPlan); }

    // END AI_COMPANION_HOST_EXTENSION
    @Override
    public void setEmotion(String emotionId) {
        presentCaicaiEmotion("manual-"+System.nanoTime(),emotionId);
    }

    @Override
    public void playAction(String actionId) {
        queueRenderer(() -> renderer.playAction(actionId));
    }

    public void setSpeechPlayback(boolean playing, int audition) {
        queueRenderer(() -> renderer.setSpeechPlayback(playing, audition));
    }
    public void setSpeechPlayback(boolean playing) {
        queueRenderer(() -> renderer.setSpeechPlayback(playing));
    }

    @Override
    public void setSpeechAmplitude(float amplitude) {
        queueRenderer(() -> renderer.setLipSyncValue(amplitude));
    }

    public void setSpeechMouth(float amplitude,float width,float opening) {
        // A single GL command keeps the shape on the same playback-head frame.
        queueRenderer(() -> renderer.setSpeechMouth(amplitude,width,opening));
    }

    @Override
    public void setLookTarget(boolean active, float normalizedX, float normalizedY) {
        queueRenderer(() -> renderer.setCaicaiLook(active, normalizedX, normalizedY));
    }

    @Override
    public void setAutoIdle(boolean enabled) {
        queueRenderer(() -> renderer.setAutoIdle(enabled));
    }

    public void setMotionMode(String motionModeId) {
        SenMotionMode mode = SenMotionMode.fromId(motionModeId);
        queueRenderer(() -> renderer.setMotionMode(mode));
    }

    public void setEvBodyFollowStrength(float strength) {
        queueRenderer(() -> renderer.setEvBodyFollowStrength(strength));
    }

    public void startMotionDiagnostic(String motionModeId) {
        SenMotionMode mode = SenMotionMode.fromId(motionModeId);
        queueRenderer(() -> renderer.startMotionDiagnostic(mode));
    }

    public void stopMotionDiagnostic() {
        queueRenderer(renderer::stopMotionDiagnostic);
    }

    @Override
    public void setVisible(boolean visible) {
        setVisibility(visible ? View.VISIBLE : View.INVISIBLE);
    }

    public void setOutfit(String outfitId) {
        CompositeOutfit outfit = CompositeOutfit.fromId(outfitId);
        queueRenderer(() -> renderer.selectOutfit(outfit));
    }

    public void setStageTransform(float scale, float translateX, float translateY) {
        if (!released) renderer.setStageTransform(scale, translateX, translateY);
    }

    public void setOverlayCalibration(String calibrationJson) {
        if (!released) renderer.setOverlayCalibration(
                OverlayCalibration.fromJson(calibrationJson));
    }

    public void setCompositeTestMotion(String motionId) {
        CompositeTestMotion motion = CompositeTestMotion.fromId(motionId);
        queueRenderer(() -> renderer.setCompositeTestMotion(motion));
    }

    public void setGeometryConstraintEnabled(boolean enabled) {
        queueRenderer(() -> renderer.setGeometryConstraintEnabled(enabled));
    }

    public void setMaidHairPoint(String anchorJson) {
        queueRenderer(() -> renderer.setMaidHairPointJson(anchorJson));
    }

    public void setFrontHairPoint(String anchorJson) {
        queueRenderer(() -> renderer.setFrontHairPointJson(anchorJson));
    }

    public void setFrontHairExperimentEnabled(boolean enabled) {
        queueRenderer(() -> renderer.setFrontHairExperimentEnabled(enabled));
    }

    public void pickMaidHairPoint(float x, float y) {
        queueRenderer(() -> renderer.pickMaidHairPoint(x, y));
    }

    public void tuneCaicaiMotion(float gain,float speed,float pivot) {
        queueRenderer(() -> renderer.tuneCaicaiMotion(gain,speed,pivot));
    }
    public void stopConversationPlan() { queueRenderer(renderer::stopConversationPlan); }
    public void speechPerformance(String key, String emotion, String frames,
            java.util.function.BooleanSupplier valid) {
        queueRenderer(() -> { if (valid.getAsBoolean()) renderer.speechPerformance(key, emotion, frames); });
    }
    public void speechPerformance(String key, String emotion, String frames,
            String face, String action, String wink, boolean animate,
            java.util.function.BooleanSupplier valid) {
        queueRenderer(() -> { if (valid.getAsBoolean())
            renderer.speechPerformance(key, emotion, frames, face, action, wink, animate); });
    }
    public void releaseSpeechPerformance(java.util.function.BooleanSupplier valid) {
        queueRenderer(() -> { if (valid.getAsBoolean()) renderer.releaseSpeechPerformance(); });
    }
    public void cancelCaicaiPat() { queueRenderer(renderer::releaseHeadPat); }
    public void setStaticMode(boolean enabled) {
        queueRenderer(() -> renderer.setStaticMode(enabled));
    }

    public void requestCompositeReport() {
        queueRenderer(renderer::emitCompositeReport);
    }

    public void runPresetMixTrial() {
        queueRenderer(renderer::runPresetMixTrial);
    }

    public boolean screenToModelNormalized(float screenX, float screenY, float[] result) {
        return !released && renderer.screenToModelNormalized(screenX, screenY, result);
    }

    public void onHostResume() {
        if (!released) {
            resumeNanos = System.nanoTime();
            firstModelFrameMs = -1;
            onResume();
        }
    }

    public void onHostPause() {
        if (!released) {
            queueRenderer(renderer::releaseHeadPat);
            onPause();
        }
    }

    @Override
    public void release() {
        if (released) return;
        released = true;
        setRenderMode(RENDERMODE_WHEN_DIRTY);
        // GLSurfaceView executes queued events on its GL thread even while paused. This keeps
        // texture deletion and Cubism renderer teardown on the context-owning thread.
        Runnable teardown = () -> {
            // A view removed before its first frame never owned Cubism globals.
            try { if (ownsFramework) renderer.release(); }
            finally {
                if (ownsFramework) { ownsFramework = false; FRAMEWORK_OWNER.release(); }
                releaseComplete.countDown();
            }
        };
        if (surfaceThreadDetached) {
            // Flutter can detach before calling PlatformView.dispose(). The old
            // GL thread and its EGL resources are already gone; dispose the remaining
            // Cubism CPU objects under this view's ownership, then allow a new owner.
            new Thread(teardown, "CaicaiFinalRelease").start();
        } else queueEvent(teardown);
        listener = NO_OP_LISTENER;
    }

    @Override protected void onDetachedFromWindow() {
        CaicaiDiagnostics.INSTANCE.record(getContext(), "view_detaching",
                "view_id=" + diagnosticViewId + " contexts=" + contexts
                        + " released=" + released + " display=" + getDisplay()
                        + " caller=" + android.util.Log.getStackTraceString(new Throwable()));
        // A virtual display resize/reparent is not terminal disposal. Retain CPU
        // models and framework ownership so GLSurfaceView can recreate its context.
        // Only an explicitly released owner must drain teardown before thread exit.
        if (released) {
            try {
                if (!releaseComplete.await(3, java.util.concurrent.TimeUnit.SECONDS)) {
                    android.util.Log.e("CaicaiGL", "Timed out releasing detached renderer");
                }
            } catch (InterruptedException error) { Thread.currentThread().interrupt(); }
        }
        super.onDetachedFromWindow();
        surfaceThreadDetached = true;
        CaicaiDiagnostics.INSTANCE.record(getContext(), "view_detached",
                "view_id=" + diagnosticViewId + " contexts=" + contexts);
    }

    @Override protected void onAttachedToWindow() {
        super.onAttachedToWindow();
        surfaceThreadDetached = false;
        CaicaiDiagnostics.INSTANCE.record(getContext(), "view_attached",
                "view_id=" + diagnosticViewId + " contexts=" + contexts
                        + " display=" + getDisplay());
    }

    public String surfaceDiagnostics() {
        return "glsurface view_id=" + diagnosticViewId + " contexts=" + contexts
                + " surfaces=" + surfaces + " buffer=" + renderSize + " view="
                + getWidth()+"x"+getHeight()+" frames=" + frames
                + " resume_first_model_frame_ms=" + firstModelFrameMs
                + " owner_wait_ms=" + ownerWaitMs
                + " context_init_ms=" + contextInitMs
                + " surface_changed_ms=" + surfaceChangedMs
                + " " + renderer.textureTimingSummary() + " " + frameDiagnostics.summary();
    }

    void playTimedPreset(String name) { queueRenderer(() -> renderer.playTimedPreset(name)); }

    void setTouchFollowEnabled(boolean enabled) {
        queueRenderer(() -> renderer.setTouchFollowEnabled(enabled));
    }

    void triggerEarTwitch() {
        queueRenderer(renderer::triggerEarTwitch);
    }

    void triggerHeadPat(boolean confused) {
        queueRenderer(() -> renderer.triggerHeadPat(confused));
    }

    void releaseHeadPat() {
        queueRenderer(renderer::releaseHeadPat);
    }

    void applyExpression(String name) {
        queueRenderer(() -> renderer.applyExpression(name));
    }

    void resetNativePresets() {
        queueRenderer(renderer::resetNativePresets);
    }

    void playNativeMotion(String name) {
        queueRenderer(() -> renderer.playNativeMotion(name));
    }

    void stopNativeMotion() {
        queueRenderer(renderer::stopNativeMotion);
    }

    private void queueRenderer(Runnable command) {
        if (!released) queueEvent(command);
    }

    private static SenVtsProfile loadBundledProfile(Context context) throws IOException {
        try (InputStream input = context.getAssets().open(DEFAULT_PROFILE_ASSET);
             BufferedReader reader = new BufferedReader(
                     new InputStreamReader(input, StandardCharsets.UTF_8))) {
            StringBuilder result = new StringBuilder();
            String line;
            while ((line = reader.readLine()) != null) result.append(line).append('\n');
            return SenVtsProfile.parse(result.toString());
        }
    }
}
