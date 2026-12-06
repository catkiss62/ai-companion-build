package com.catkiss.senlive2dcompanion;

import static org.junit.Assert.*;
import java.util.HashMap;
import java.util.Random;
import org.junit.Test;

public class DeepseekSpeechMotionTest {
    private static final float DT=1f/60;
    private static final class Pose implements DeepseekParameterPlan.Target {
        final HashMap<String,Float> values=new HashMap<>();
        public boolean accepts(String id) {return true;}
        public float current(String id) {return values.getOrDefault(id,id.endsWith("Open")?1f:0f);}
        public void write(String id,float v) {
            assertTrue(id,id.matches("Angle[XYZ]|Position[XYZ]|ParamBrow[LR]Y|ParamEye[LR]Open|EyeSmile|[LR]EyeSquint"));
            assertTrue(id,Float.isFinite(v)&&Math.abs(v)<=30);
            values.put(id,v);
        }
    }
    private static int[] peak(int onset) {
        // Subtract an identical constant voice to isolate the one shifted stress.
        DeepseekSpeechMotion a=new DeepseekSpeechMotion(new Random(17)),b=new DeepseekSpeechMotion(new Random(17));
        Pose p=new Pose(),q=new Pose();
        int h=0,k=0;float head=0,body=0;
        for(int i=0;i<240;i++) {
            p.values.clear();q.values.clear();
            a.advance(DT,i>=onset&&i<onset+14?.84f:.15f,true,true,"normal");
            b.advance(DT,.15f,true,true,"normal");
            a.apply(p,0);b.apply(q,0);
            float dy=q.current("AngleY")-p.current("AngleY");
            float db=q.current("PositionY")-p.current("PositionY");
            if(dy>head){head=dy;h=i;}
            if(db>body){body=db;k=i;}
        }
        assertTrue(head>2 && body>1 && body<head);
        assertTrue(h>onset && h<onset+20 && k>h);
        return new int[]{h,k};
    }
    @Test public void stressMovesWithAudioAndBodyFollowsHead() {
        int[] early=peak(60),late=peak(120);
        assertEquals(60,late[0]-early[0],2);
        assertEquals(60,late[1]-early[1],2);
        System.out.println("Stress at frames 60/120; head "+early[0]+"/"+late[0]+", body "+early[1]+"/"+late[1]);
    }
    @Test public void quietLongUtteranceStillVariesAndRealStopSettles() {
        Pose p=new Pose();DeepseekSpeechMotion m=new DeepseekSpeechMotion(new Random(19));
        float low=2,high=0;
        for(int i=0;i<3600;i++) {
            p.values.clear();p.values.put("AngleX",29.99f);
            m.advance(DT,.075f,true,true,"sad");m.apply(p,1);
            assertFalse(p.values.containsKey("ParamEyeLOpen"));
            assertFalse(p.values.containsKey("EyeSmile"));
            low=Math.min(low,p.current("ParamEyeROpen"));high=Math.max(high,p.current("ParamEyeROpen"));
        }
        assertTrue(high-low>.04f);
        assertTrue(m.idleScale()<.6f);
        for(int i=0;i<7;i++) m.advance(DT,0,true,true,"sad");
        assertTrue(m.idleScale()<.65f);
        for(int i=0;i<210;i++) m.advance(DT,1,false,true,"happy");
        p.values.clear();m.apply(p,0);
        assertTrue(p.values.isEmpty());assertEquals(1,m.idleScale(),0);
        m.advance(DT,Float.NaN,true,true,"happy");m.apply(p,0);
        assertTrue(p.values.isEmpty());
    }
    @Test public void speakingIdleFloorIsIndependentOfVoiceAndReturnsToFull() {
        DeepseekSpeechMotion m=new DeepseekSpeechMotion(new Random(32));
        for(int i=0;i<300;i++) m.advance(DT,.75f,true,true,"normal");
        assertEquals(.15f,m.idleScale(),.001f);
        assertEquals(.31f,m.idleScale(31),.001f);
        assertEquals(.60f,m.idleScale(60),.001f);
        assertEquals(1,m.idleScale(100),0f);
        for(int i=0;i<250;i++) m.advance(DT,1,false,true,"normal");
        assertEquals(1,m.idleScale(),0f);
    }
    @Test public void strengthChangesMovementAndResetLeavesNoResidue() {
        DeepseekSpeechMotion a=new DeepseekSpeechMotion(new Random(23)),b=new DeepseekSpeechMotion(new Random(23));
        Pose p=new Pose(),q=new Pose();
        for(int i=0;i<75;i++) {
            a.advance(DT,.56f,true,true,"happy");b.advance(DT,.56f,true,false,"happy");
        }
        a.apply(p,0);b.apply(q,0);
        assertEquals(.59f*p.current("AngleX"),q.current("AngleX"),.0001f);
        assertTrue(q.current("EyeSmile")>0);
        a.reset();p.values.clear();a.apply(p,0);assertTrue(p.values.isEmpty());
    }
    @Test public void reactionRespectsWinkAndAudioAndDoesNotReopenClosedEyes() {
        DeepseekNewReaction reaction=new DeepseekNewReaction();
        Pose p=new Pose();
        for(String name:DeepseekNewReaction.NAMES) {
            reaction.start(name,true,0);
            p.values.clear();p.values.put("ParamEyeLOpen",0f);
            reaction.update(.4f,p,2,true);
            assertEquals(0,p.current("ParamEyeLOpen"),0);
            assertFalse(p.values.containsKey("ParamEyeROpen"));
            assertFalse(p.values.containsKey("REyeSquint"));
            assertFalse(p.values.containsKey("EyeSmile"));
        }
    }
    @Test public void blinkHasContinuousBaselineFullAndPartialClosures() {
        Pose p=new Pose();DeepseekBlink blink=new DeepseekBlink(new Random(13));
        float lower=1,upper=0,min=1;int full=0,partial=0;
        for(int i=0;i<12000;i++) {
            p.values.clear();blink.update(DT,2,p);
            assertFalse(p.values.containsKey("ParamEyeROpen"));
            float v=p.current("ParamEyeLOpen");
            if(i<155){lower=Math.min(lower,v);upper=Math.max(upper,v);}
            if(v<.93f) min=Math.min(min,v);
            else {
                if(min<.04f) full++;
                if(min>.20f && min<.90f) partial++;
                min=1;
            }
        }
        assertTrue(lower>.94f && upper-lower>.012f);
        assertTrue(full>5 && partial>2);
    }
}
