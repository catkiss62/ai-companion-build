package com.dsh.eye;

import android.content.Context;
import android.graphics.ImageFormat;
import android.graphics.Rect;
import android.hardware.camera2.*;
import android.os.Build;
import android.util.Range;
import android.util.SizeF;
import java.util.ArrayList;
import java.util.List;
import java.util.TreeMap;

/** Display magnification is relative to the rear main camera. Local ratio is relative to this ID. */
public final class LensZoom {
    public final String id;
    public final double level;
    private final float ratio;
    private final boolean ratioApi;
    private final Rect crop;

    private LensZoom(String id, double level, float ratio, CameraCharacteristics c) {
        this.id = id;
        this.level = level;
        this.ratio = ratio;
        ratioApi = Build.VERSION.SDK_INT >= 30 && c.get(CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE) != null;
        Rect sensor = c.get(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE);
        if (ratioApi || ratio == 1 || sensor == null) crop = null;
        else {
            int dx = Math.round(sensor.width() * (1 - 1 / ratio) / 2);
            int dy = Math.round(sensor.height() * (1 - 1 / ratio) / 2);
            crop = new Rect(sensor.left + dx, sensor.top + dy, sensor.right - dx, sensor.bottom - dy);
        }
    }

    void apply(CaptureRequest.Builder builder) {
        if (ratio == 1) return;
        if (ratioApi && Build.VERSION.SDK_INT >= 30) builder.set(CaptureRequest.CONTROL_ZOOM_RATIO, ratio);
        else if (crop != null) builder.set(CaptureRequest.SCALER_CROP_REGION, crop);
    }

    boolean confirmed(CaptureResult result) {
        if (ratio == 1) return true;
        if (ratioApi && Build.VERSION.SDK_INT >= 30) {
            Float value = result.get(CaptureResult.CONTROL_ZOOM_RATIO);
            return value != null && Math.abs(value - ratio) < 0.025f;
        }
        Rect actual = result.get(CaptureResult.SCALER_CROP_REGION);
        return crop != null && actual != null && Math.abs(actual.width() - crop.width()) <= Math.max(4, crop.width()/50);
    }
    boolean needsConfirmation() { return ratio != 1; }

    private static double relativeFocal(CameraCharacteristics c) {
        float[] focal = c.get(CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS);
        SizeF size = c.get(CameraCharacteristics.SENSOR_INFO_PHYSICAL_SIZE);
        if (size == null || focal == null || focal.length != 1 || size.getWidth() <= 0 || size.getHeight() <= 0) return 0;
        return focal[0] / Math.hypot(size.getWidth(), size.getHeight());
    }

    public static TreeMap<Double,LensZoom> discover(Context context) throws CameraAccessException {
        CameraManager manager = (CameraManager) context.getSystemService(Context.CAMERA_SERVICE);
        List<String> rear = new ArrayList<>();
        String main = null;
        for (String id : manager.getCameraIdList()) {
            CameraCharacteristics c = manager.getCameraCharacteristics(id);
            if (!Integer.valueOf(CameraCharacteristics.LENS_FACING_BACK).equals(c.get(CameraCharacteristics.LENS_FACING))) continue;
            android.hardware.camera2.params.StreamConfigurationMap map = c.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
            if (map == null || map.getOutputSizes(ImageFormat.JPEG) == null) continue;
            rear.add(id);
            if (main == null) main = id;
            Range<Float> range = Build.VERSION.SDK_INT >= 30 ? c.get(CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE) : null;
            if (range != null && range.getLower() < 0.95f && range.contains(1f)) { main = id; break; }
        }
        TreeMap<Double,LensZoom> choices = new TreeMap<>();
        if (main == null) return choices;
        CameraCharacteristics c = manager.getCameraCharacteristics(main);
        choices.put(1d, new LensZoom(main, 1, 1, c));
        Range<Float> range = Build.VERSION.SDK_INT >= 30 ? c.get(CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE) : null;
        Float max = range == null ? c.get(CameraCharacteristics.SCALER_AVAILABLE_MAX_DIGITAL_ZOOM) : range.getUpper();
        if (max != null && max >= 2 && (range != null || c.get(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE) != null))
            choices.put(2d, new LensZoom(main, 2, 2, c));
        if (range != null && range.getLower() < 0.95f) {
            double level = Math.round(range.getLower()*10)/10d;
            choices.put(level, new LensZoom(main, level, range.getLower(), c));
        } else {
            double normal = relativeFocal(c), widest = 0.85;
            LensZoom wide = null;
            for (String id : rear) {
                if (id.equals(main) || normal <= 0) continue;
                CameraCharacteristics other = manager.getCameraCharacteristics(id);
                double relative = relativeFocal(other)/normal;
                if (relative >= 0.2 && relative < widest) {
                    widest = relative;
                    wide = new LensZoom(id, Math.round(relative*10)/10d, 1, other);
                }
            }
            if (wide != null) choices.put(wide.level, wide);
        }
        return choices;
    }
}
