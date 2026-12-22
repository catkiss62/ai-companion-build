package com.dsh.eye;

import android.app.Activity;
import android.graphics.Bitmap;
import android.os.SystemClock;
import android.widget.ImageView;
import android.widget.FrameLayout;
import android.view.TextureView;
import android.graphics.SurfaceTexture;
import android.graphics.Matrix;
import android.view.View;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.atomic.AtomicBoolean;

/** One object owns one camera generation. No frames are written to disk. */
public final class LensCamera implements CameraEngine.Sink {
    private static final int WIDTH = 240, HEIGHT = 320;
    private final Activity activity;
    private final FrameLayout host;
    private final TextureView live;
    private final ImageView preview;
    private final CameraEngine camera;
    private final CallStream stream = new CallStream();
    private final AtomicBoolean previewQueued = new AtomicBoolean();
    private final int[] pixels = new int[WIDTH * HEIGHT];
    private final long opened = SystemClock.elapsedRealtime();
    private volatile boolean active = true;
    private volatile String status = "正在打开相机";
    // CameraEngine calls preview then JPEG on its single camera handler.
    // Only this generation owns the scratch pixels. No entry retains them.
    private final byte[] scoreRgb = new byte[WIDTH * HEIGHT * 3];
    private boolean scoreReady;
    private byte[] latest, previousSheet;
    private long lastFrame, sheetAt, batches, frames;
    private int imageWidth, imageHeight;
    public synchronized boolean ready() { return active && latest != null; }

    public LensCamera(Activity activity, FrameLayout host, LensZoom zoom) {
        this.activity = activity;
        this.host = host;
        live = new TextureView(activity);
        preview = new ImageView(activity);
        preview.setScaleType(ImageView.ScaleType.FIT_CENTER);
        host.addView(live);
        host.addView(preview);
        Pipeline.Opts opts = new Pipeline.Opts();
        opts.width = WIDTH;
        opts.height = HEIGHT;
        opts.timeNormalizeFrames = true;
        stream.open(opts, 12, 1);
        camera = new CameraEngine(activity, this, zoom);
        camera.start();
        live.setSurfaceTextureListener(new TextureView.SurfaceTextureListener() {
            public void onSurfaceTextureAvailable(SurfaceTexture value, int w, int h) {
                adjustDisplay();
                camera.attachTexture(value);
            }
            public void onSurfaceTextureSizeChanged(SurfaceTexture value, int w, int h) { adjustDisplay(); }
            public boolean onSurfaceTextureDestroyed(SurfaceTexture value) {
                camera.attachTexture(null);
                return true;
            }
            public void onSurfaceTextureUpdated(SurfaceTexture value) {
                if (preview.getVisibility() == View.VISIBLE && camera.hasLivePreview()) {
                    preview.setVisibility(View.INVISIBLE);
                    preview.setImageDrawable(null);
                }
            }
        });
        if (live.isAvailable()) { adjustDisplay(); camera.attachTexture(live.getSurfaceTexture()); }
    }

    private void adjustDisplay() {
        int rotation = activity.getWindowManager().getDefaultDisplay().getRotation();
        float w = live.getWidth(), h = live.getHeight();
        if (w == 0 || h == 0) return;
        Matrix m = new Matrix();
        if (rotation % 2 != 0) m.setScale(h / w, w / h, w/2, h/2);
        m.postRotate(-90f * rotation, w/2, h/2);
        live.setTransform(m);
    }

    @Override public void onPreviewBitmap(Bitmap bitmap) {
        scoreReady = false;
        if (!active) { bitmap.recycle(); return; }
        Bitmap scaled = Bitmap.createScaledBitmap(bitmap, WIDTH, HEIGHT, true);
        scaled.getPixels(pixels, 0, WIDTH, 0, 0, WIDTH, HEIGHT);
        if (scaled != bitmap) scaled.recycle();
        byte[] color = scoreRgb;
        int i = 0;
        for (int pixel : pixels) {
            color[i++] = (byte)(pixel >> 16);
            color[i++] = (byte)(pixel >> 8);
            color[i++] = (byte)pixel;
        }
        scoreReady = true;
        if (camera.hasLivePreview() || !previewQueued.compareAndSet(false, true)) { bitmap.recycle(); return; }
        activity.runOnUiThread(() -> {
            previewQueued.set(false);
            if (active && !camera.hasLivePreview()) {
                preview.setVisibility(View.VISIBLE);
                preview.setImageBitmap(bitmap);
            }
            else bitmap.recycle();
        });
    }

    @Override public synchronized void onJpeg(byte[] jpeg, int w, int h, int rotation) {
        long now = SystemClock.elapsedRealtime();
        boolean sampled = scoreReady;
        scoreReady = false;
        if (!active || !sampled || jpeg == null || now - opened < CallCapture.WARMUP_MS) return;
        frames++;
        imageWidth = w; imageHeight = h;
        latest = jpeg;
        lastFrame = now;
        stream.push(System.currentTimeMillis(), scoreRgb, jpeg);
        if (!stream.ready()) return;
        Pipeline.Sheet sheet = stream.take();
        if (sheet == null) return;
        boolean changed = false;
        for (Pipeline.Entry frame : sheet.frames) {
            if ("mark".equals(frame.via) || "cut".equals(frame.via) || "start".equals(frame.via)) changed = true;
        }
        if (changed) {
            byte[] packed = Sheet.compose(sheet);
            if (packed != null) {
                previousSheet = packed;
                sheetAt = now;
                batches++;
            }
        }
    }

    @Override public void onEngineState(String message) { status = message; }

    /** Called on a worker, including user-triggered JPEG composition. */
    public synchronized Map<String,Object> take(boolean user, boolean statsOnly, boolean glance) {
        Map<String,Object> reply = new HashMap<>();
        reply.put("status", status);
        reply.put("width", imageWidth); reply.put("height", imageHeight);
        reply.put("frames", frames);
        reply.put("batches", batches);
        if (statsOnly || !active || latest == null || SystemClock.elapsedRealtime() - lastFrame > 2200) return reply;
        if (!user && !glance && !stream.hasNewScene()) return reply;
        if (glance) {
            stream.acknowledgeLiveFrame();
            reply.put("frame", latest);
            return reply;
        }
        byte[] context = SystemClock.elapsedRealtime() - sheetAt <= 60000 ? previousSheet : null;
        if (user) {
            Pipeline.Sheet current = stream.takeNow(System.currentTimeMillis(), "user");
            if (current != null && current.frames.size() > 1) {
                byte[] composed = Sheet.compose(current);
                if (composed != null) context = composed;
            }
        }
        reply.put("frame", latest);
        if (context != null) reply.put("sheet", context);
        stream.acknowledgeLiveFrame();
        return reply;
    }

    public void stop() {
        active = false;
        live.setSurfaceTextureListener(null);
        camera.stop();
        host.removeView(live);
        host.removeView(preview);
        preview.setImageDrawable(null);
        // Camera and its bounded pipeline become unreachable after queued callbacks finish.
    }
}
