package com.dsh.eye;

import java.util.Arrays;

public final class R16LensReplay {
    private static final int W = 240, H = 320, FPS = 5;
    private static final byte[] A = solid(240, 40, 10);
    private static final byte[] B = solid(12, 60, 230);

    private static byte[] solid(int r, int g, int b) {
        byte[] rgb = new byte[W * H * 3];
        for (int i = 0; i < rgb.length; i += 3) {
            rgb[i] = (byte) r;
            rgb[i + 1] = (byte) g;
            rgb[i + 2] = (byte) b;
        }
        return rgb;
    }

    private static void check(boolean condition, String message) {
        if (!condition) throw new AssertionError(message);
    }

    private static CallStream open() {
        CallStream stream = new CallStream();
        Pipeline.Opts opts = new Pipeline.Opts();
        opts.width = W;
        opts.height = H;
        opts.timeNormalizeFrames = true;
        stream.open(opts, 12, 1);
        check(!stream.hasNewScene(), "no input");
        return stream;
    }

    // push/takeNow use time relative to open(). Sampling the wall clock a
    // second time can shift one replay by 1 ms at a frame boundary. Read
    // the baseline without changing the stream or its production clock.
    private static long openedAt(CallStream stream) {
        try {
            java.lang.reflect.Field start = CallStream.class.getDeclaredField("t0Ms");
            start.setAccessible(true);
            return start.getLong(stream);
        } catch (ReflectiveOperationException error) {
            throw new AssertionError("CallStream replay clock unavailable", error);
        }
    }

    private static void sceneAt(int start, int duration, boolean manual) {
        CallStream stream = open();
        long origin = openedAt(stream);
        int calls = 0, next = 2, seenAt = -1;
        for (int i = 0; i < 90 * FPS; ++i) {
            int second = i / FPS;
            boolean changed = second >= start && second < start + duration;
            stream.push(origin + i * 200L, changed ? B : A, new byte[]{(byte)second});
            if (stream.ready()) stream.take();
            if (manual && i == start * FPS) {
                stream.acknowledgeLiveFrame();
                next = second + 12;
            }
            if (i % (2 * FPS) != 0 || second < next || !stream.hasNewScene()) continue;
            calls++;
            if (changed && seenAt < 0) seenAt = second;
            next = second + 12;
            stream.acknowledgeLiveFrame();
            check(!stream.hasNewScene(), "change consumed once");
        }
        if (manual || start > 90) {
            check(calls == 1, "static, start sheet or already viewed frame triggered again");
        } else {
            check(seenAt >= start && seenAt <= start + 2, "missed scene at " + start + ", saw " + seenAt);
            check(calls == (duration == 8 ? 3 : 2), "unexpected calls " + calls);
        }
        stream.close();
        stream.push(origin + 100000, B, new byte[]{1});
        check(!stream.hasNewScene(), "late callback after close");
    }

    private static String trace(boolean reuse, boolean changing, boolean manual, int offsetMs) {
        CallStream stream = open();
        long origin = openedAt(stream) + offsetMs;
        StringBuilder out = new StringBuilder();
        byte[] scratch = new byte[A.length];
        for (int i = 0; i < 300; i++) {
            byte[] frame = changing && i % 27 >= 14 ? B : A;
            if (reuse) System.arraycopy(frame, 0, scratch, 0, frame.length);
            long at = origin + i * 200L;
            stream.push(at, reuse ? scratch : frame.clone(), new byte[]{(byte)i});
            if (reuse) Arrays.fill(scratch, (byte)0);
            Pipeline.Sheet sheet = manual && i % 40 == 39 ? stream.takeNow(at, "user")
                    : stream.ready() ? stream.take() : null;
            if (sheet != null) {
                out.append(i).append(':').append(sheet.why);
                for (Pipeline.Entry f : sheet.frames) {
                    out.append('/').append(f.number).append(',').append(f.jpeg[0])
                        .append(',').append(f.score).append(',').append(f.via).append(',').append(f.tier);
                }
            }
        }
        return out.toString();
    }

    public static void main(String[] args) {
        sceneAt(100, 90, false);
        sceneAt(42, 90, true);
        for (int t = 35; t <= 64; t++) {
            sceneAt(t, 90, false);
            sceneAt(t, 8, false);
        }
        for (boolean changed : new boolean[]{false, true}) {
            for (boolean manual : new boolean[]{false, true}) {
                for (int offsetMs : new int[]{0, 1}) {
                    check(trace(true, changed, manual, offsetMs).equals(trace(false, changed, manual, offsetMs)),
                            "RGB aliasing, changed=" + changed + ", manual=" + manual + ", offsetMs=" + offsetMs);
                }
            }
        }
        System.out.println("R16 lens replay OK: 30 sustained and 30 temporary scenes within 2 s, " +
                "static, manual, close, 8 RGB comparisons");
    }
}
