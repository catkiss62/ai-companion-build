package com.catkiss.senlive2dcompanion;

import static org.junit.Assert.*;
import org.junit.Test;

public class DeepseekNewMotionTest {
    private static final class Pose implements DeepseekParameterPlan.Target {
        float peak;
        public boolean accepts(String id){return true;}
        public float current(String id){return 0;}
        public void write(String id,float v){
            assertTrue(id,id.matches("Angle[XYZ]|Position[XYZ]|ParamBrow[LR]Y|ParamEye[LR]Open|EyeSmile|[LR]EyeSquint|BrowInnerUp|ParamMouthForm|ParamMouthOpenY"));
            assertTrue(Math.abs(v)<=30);
            peak=Math.max(peak,Math.abs(v));
        }
    }
    private static final class Body implements DeepseekParameterPlan.Target {
        final float[] axes=new float[3];
        int writes;
        public boolean accepts(String id) {return id.startsWith("Position");}
        public float current(String id) {return axes[id.charAt(8)-'X'];}
        public void write(String id,float v) {axes[id.charAt(8)-'X']=v;writes++;}
    }
    @Test public void allSevenIdlesPreserveBodyInputThroughoutTheClip() {
        assertEquals(7,DeepseekNewIdle.NAMES.length);
        DeepseekNewIdle idle=new DeepseekNewIdle();
        assertFalse(idle.start("把玩狗尾草",true));
        for(String name:DeepseekNewIdle.NAMES) {
            Body a=new Body(), b=new Body();
            assertTrue(idle.start(name,true));
            for(int frame=0;frame<340 && idle.active();frame++) {
                java.util.Arrays.fill(a.axes,-10);
                java.util.Arrays.fill(b.axes,10);
                idle.update(1f/60,a,false,false,false,false,false);
                idle.update(0,b,false,false,false,false,false);
                for(int axis=0;axis<3;axis++)
                    assertTrue(name,b.axes[axis]-a.axes[axis]>=14.999f);
            }
            assertFalse(idle.active());
            if(name.equals("侧头张望") || name.equals("无声哼歌"))
                assertTrue(name,a.writes>0);
            else assertEquals(name,0,a.writes);
        }
    }
    @Test public void grassAndDrowsyIdlesNeverOverlapOrKeepEyesReserved() {
        DeepseekNewIdle idle=new DeepseekNewIdle();
        Pose p=new Pose();idle.start("打盹",false);
        for(int i=0;i<600;i++) idle.update(.1f,p,false,true,false,true,true);
        assertFalse(idle.active());assertEquals(0,idle.reservedEyeMask());
        assertEquals(0,p.peak,0);
        for(int i=0;i<24;i++) idle.update(.1f,p,false,false,false,true,false);
        assertTrue(idle.active());
    }
    @Test public void everyPreviewMovesAndEndsWithoutGazeWrites(){
        DeepseekNewIdle idle=new DeepseekNewIdle();
        for(String name:DeepseekNewIdle.NAMES) {
            Pose p=new Pose();assertTrue(idle.start(name,true));
            for(int i=0;i<400;i++) idle.update(.016f,p,false,false,false,false,false);
            assertTrue(name,p.peak>1);assertFalse(idle.active());
        }
        DeepseekNewReaction r=new DeepseekNewReaction();
        for(String name:DeepseekNewReaction.NAMES) {
            Pose p=new Pose();r.start(name,true,.2f);
            for(int i=0;i<170;i++) r.update(.016f,p);
            assertTrue(name,p.peak>1);assertFalse(r.active());
        }
        DeepseekNewDance dance=new DeepseekNewDance();
        for(String name:DeepseekNewDance.NAMES){
            Pose p=new Pose();dance.preview(name);
            for(int i=0;i<400;i++){dance.tick(.016f,false);dance.apply(p);}
            assertTrue(name,p.peak>1);assertFalse(dance.active());
        }
    }
    @Test public void pauseSeekAndLegacyDoNotLeakMouth(){
        byte[] vocal={(byte)255,0,0};
        assertEquals(.83f,DeepseekNewDance.mouth(vocal,10),.001f);
        assertEquals(0,DeepseekNewDance.mouth(vocal,35),0);
        assertEquals(-1,DeepseekNewDance.mouth(null,10),0);
        Object old=new Object(), now=new Object();
        DeepseekNewDance d=new DeepseekNewDance();
        DeepseekNewDance.sync(now,200,1000,0,0,null);
        DeepseekNewDance.release(old);
        d.tick(.1f,false);assertTrue(d.active());assertEquals(-1,d.opening(),0);
        DeepseekNewDance.release(now);
        d.tick(.5f,false);assertFalse(d.active());
    }

    @Test public void singingEyesRespectReservationsSilenceSeekAndOldTracks() {
        java.util.Map<String, Float> writes = new java.util.HashMap<>();
        DeepseekParameterPlan.Target face = new DeepseekParameterPlan.Target() {
            public boolean accepts(String id) { return true; }
            public float current(String id) { return id.endsWith("Open") ? 1f : 0f; }
            public void write(String id, float value) { writes.put(id, value); }
        };
        DeepseekNewDance dance = new DeepseekNewDance();
        byte[] vocal = new byte[150];
        java.util.Arrays.fill(vocal, 40, 100, (byte)245);
        try {
            DeepseekNewDance.sync(dance, 1300, 3000, 420, 0, vocal);
            dance.tick(.4f, false);
            dance.singingFace(face, 1);
            assertEquals(2, writes.size());
            assertFalse(writes.containsKey("ParamBrowLY"));
            assertTrue(writes.get("ParamBrowRY") > 0);
            assertFalse(writes.containsKey("ParamEyeLOpen"));
            assertTrue(writes.get("ParamEyeROpen") > 1f);
            writes.clear();
            DeepseekNewDance.sync(dance, 1300, 3000, 420, 880, vocal);
            dance.tick(.02f, false);
            dance.singingFace(face, 0);
            assertEquals(writes.get("ParamEyeLOpen"), writes.get("ParamEyeROpen"));
            assertTrue(writes.get("ParamEyeLOpen") > 1f);
            assertFalse(writes.containsKey("EyeSmile"));
            writes.clear();
            DeepseekNewDance.sync(dance, 80, 3000, 420, 0, vocal);
            dance.tick(.02f, false);
            dance.singingFace(face, 0);
            assertTrue(writes.isEmpty());
            DeepseekNewDance.sync(dance, 1300, 3000, 420, 0, null);
            dance.tick(.02f, false);
            dance.singingFace(face, 0);
            assertTrue(writes.isEmpty());
        } finally {
            DeepseekNewDance.release(dance);
        }
    }

    @Test public void singingKeeps560SoftLidsIndependentOfBeatPhase() {
        DeepseekNewDance dance = new DeepseekNewDance();
        java.util.Map<String, Float> writes = new java.util.HashMap<>();
        DeepseekParameterPlan.Target face = new DeepseekParameterPlan.Target() {
            public boolean accepts(String id) { return true; }
            public float current(String id) { return id.equals("ParamEyeLOpen") ? 1f : 0f; }
            public void write(String id, float value) { writes.put(id, value); }
        };
        byte[] vocal = new byte[150];
        try {
            for (int volume : new int[]{51,128,245}) {
                java.util.Arrays.fill(vocal, (byte)volume);
                float level = DeepseekNewDance.mouth(vocal, 1300);
                float expected = 1f + (level-.36f)*.32f*Math.min(1f, level*6f);
                for (int phase : new int[]{0, 100, 250, 360}) {
                    writes.clear();
                    DeepseekNewDance.sync(dance, 1300, 3000, 420, phase, vocal);
                    dance.tick(.5f, false);
                    dance.singingFace(face, 0);
                    assertEquals(expected, writes.get("ParamEyeLOpen"), .0001f);
                    assertEquals(0f, writes.get("ParamEyeROpen"), 0f);
                    assertFalse(writes.containsKey("EyeSmile"));
                    assertTrue(expected > .937f);
                }
            }
        } finally { DeepseekNewDance.release(dance); }
    }
}
