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
}
