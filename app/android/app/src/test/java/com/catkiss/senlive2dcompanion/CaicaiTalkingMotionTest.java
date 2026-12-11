package com.catkiss.senlive2dcompanion;

import java.util.HashMap;
import java.util.Map;
import org.junit.Test;
import static org.junit.Assert.*;

public class CaicaiTalkingMotionTest {
    @Test public void speechMovesHeadAndBodyAndYieldsToAuthoredActions() {
        Map<String, Float> writes = new HashMap<>();
        CaicaiParameterPlan.Target pose = new CaicaiParameterPlan.Target() {
            public boolean accepts(String id) { return true; }
            public float current(String id) { return 0; }
            public void write(String id, float value) { writes.put(id, value); }
        };
        CaicaiTalkingMotion motion = new CaicaiTalkingMotion();
        float largestTurn = 0;
        for (int i = 0; i < 360; i++) {
            writes.clear();
            motion.update(.016f, (i % 37) / 37f, true, false, pose);
            largestTurn = Math.max(largestTurn, Math.abs(writes.getOrDefault("ParamAngleX3", 0f)));
        }
        assertTrue(largestTurn > 2);
        assertTrue(writes.containsKey("ParamBodyAngleX"));
        assertFalse(writes.containsKey("ParamMouthOpenY"));
        assertTrue(writes.keySet().stream().allMatch(
            key -> key.startsWith("ParamAngle") || key.startsWith("ParamBodyAngle")));
        writes.clear();
        motion.update(.016f, 1f, true, true, pose);
        assertTrue(writes.isEmpty());
        motion.update(.016f, 0f, false, false, pose);
        assertTrue(writes.isEmpty());
    }

    @Test public void songFollowsPlaybackAndYieldsToSpeechAndManualActions() {
        Map<String, Float> writes = new HashMap<>();
        CaicaiParameterPlan.Target pose = new CaicaiParameterPlan.Target() {
            public boolean accepts(String id) { return true; }
            public float current(String id) { return 0; }
            public void write(String id, float value) { writes.put(id, value); }
        };
        DeepseekNewDance song = new DeepseekNewDance();
        byte[] vocal = new byte[200];
        java.util.Arrays.fill(vocal, 20, 50, (byte)220);
        try {
            DeepseekNewDance.sync(song, 510, 4000, 500, 0, vocal);
            song.tick(.5f, false);
            song.applyCaicai(pose);
            assertTrue(writes.get("ParamAngleX3") > 8);
            assertTrue(writes.get("ParamBodyAngleX") < -10);
            assertTrue(song.opening() > .6f);
            DeepseekNewDance.sync(song, 1510, 4000, 500, 0, vocal);
            song.tick(.016f, false);
            song.applyCaicai(pose);
            assertTrue(writes.get("ParamAngleX3") < -8);
            assertEquals(0f, song.opening(), 0f);
            song.tick(.016f, true);
            assertFalse(song.active());
            assertTrue(song.opening() < 0);
            DeepseekNewDance.sync(song, 510, 4000, 0, 0, null);
            song.tick(.5f, false);
            assertTrue(song.active());
            assertTrue(song.opening() < 0);
        } finally {
            DeepseekNewDance.release(song);
        }
        song.tick(.5f, false);
        assertFalse(song.active());
    }
}
