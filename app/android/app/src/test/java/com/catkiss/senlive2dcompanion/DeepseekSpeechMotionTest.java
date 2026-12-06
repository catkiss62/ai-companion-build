package com.catkiss.senlive2dcompanion;

import static org.junit.Assert.*;
import java.util.HashMap;
import java.util.Random;
import org.junit.Test;

public class DeepseekSpeechMotionTest {
    private static final float DT=1f/60;
    private static class Pose implements DeepseekParameterPlan.Target {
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
    private static final class Face extends Pose {
        @Override public void write(String id,float value) {
            if (id.equals("BrowInnerUp") || id.equals("ParamEyeBallX") || id.equals("ParamEyeBallY")) {
                assertTrue(Float.isFinite(value) && Math.abs(value)<=1);
                values.put(id,value);
            } else super.write(id,value);
        }
    }
    @Test public void expressiveFaceHasFastDetailOverSlowerHeadMotion() {
        // Identical syllable train in both styles, no blink or JEV. Compare
        // changes in velocity of the vertical head motion and range of lids.
        double[] rough=new double[2],lidTravel=new double[2],tiltEnergy=new double[2];
        for(int mode=0;mode<=1;mode++) {
            Face p=new Face();
            DeepseekSpeechMotion m=new DeepseekSpeechMotion(new Random(17));
            m.setExpressive(mode==1);
            float y=0,dy=0,lid=0,low=1,high=1,lower=0;
            for(int i=0;i<3600;i++) {
                p.values.clear();
                m.advance(DT,.27f+.19f*(float)Math.sin(25*DT*i),true,true,"normal");
                m.apply(p,0);
                float nextY=p.current("AngleY"),nextLid=p.current("ParamEyeLOpen");
                if(i>90) {
                    low=Math.min(low,nextLid);high=Math.max(high,nextLid);
                    lower=Math.max(lower,p.current("LEyeSquint"));
                    lidTravel[mode]+=Math.abs(nextLid-lid);
                    rough[mode]+=Math.abs(nextY-y-dy);
                    tiltEnergy[mode]+=Math.pow(p.current("AngleZ"),2);
                }
                dy=nextY-y;y=nextY;lid=nextLid;
                assertEquals(nextLid,p.current("ParamEyeROpen"),0f);
                assertFalse(p.values.containsKey("ParamEyeBallX"));
            }
            if(mode==1) assertTrue(low<.84 && high>1.1 && lower>.1);
        }
        assertTrue(rough[1]<rough[0]*.60);
        assertTrue(lidTravel[1]>lidTravel[0]*1.6);
        assertTrue(tiltEnergy[1]>tiltEnergy[0]*1.3);
    }
    @Test public void gazeIsBoundedAroundCameraAndYieldsToReservedEyes() {
        Face p=new Face();
        DeepseekSpeechMotion m=new DeepseekSpeechMotion(new Random(2));
        m.setExpressive(true);
        float low=1,high=-1;
        for(int i=0;i<900;i++){
            m.advance(DT,.32f,true,true,"happy");
            p.values.clear();
            m.apply(p,1);
            assertFalse(p.values.containsKey("ParamEyeLOpen"));
            assertFalse(p.values.containsKey("LEyeSquint"));
            assertFalse(p.values.containsKey("ParamBrowLY"));
            assertFalse(p.values.containsKey("EyeSmile"));
            m.applyGaze(p,1,true);
            assertFalse(p.values.containsKey("ParamEyeBallX"));
            p.values.put("ParamEyeBallX",.48f);p.values.put("ParamEyeBallY",-.31f);
            m.applyGaze(p,1,false);
            float dx=p.current("ParamEyeBallX")-.48f;
            assertTrue(Math.abs(dx)<=.0641f);
            assertTrue(Math.abs(p.current("ParamEyeBallY")+.31f)<=.0431f);
            low=Math.min(low,dx);high=Math.max(high,dx);
        }
        assertTrue(low<-.02f && high>.02f);
        p.values.clear();p.values.put("ParamEyeLOpen",0f);
        m.apply(p,0);m.applyGaze(p,1,false);
        assertEquals(0,p.current("ParamEyeLOpen"),0);
        assertFalse(p.values.containsKey("ParamEyeBallX"));
        for(int i=0;i<240;i++) m.advance(DT,.9f,false,true,"happy");
        p.values.clear();m.apply(p,0);m.applyGaze(p,1,false);
        assertTrue(p.values.isEmpty());assertEquals(1,m.idleScale(),0);
    }
    @Test public void auditionOverridesStyleWithoutChangingIdleScale() {
        assertTrue(DeepseekSpeechMotion.expressiveMode(1,false));
        assertFalse(DeepseekSpeechMotion.expressiveMode(2,true));
        assertTrue(DeepseekSpeechMotion.expressiveMode(0,true));
        assertFalse(DeepseekSpeechMotion.expressiveMode(0,false));
        DeepseekSpeechMotion a=new DeepseekSpeechMotion(),b=new DeepseekSpeechMotion();
        a.setExpressive(true);
        for(int i=0;i<150;i++) {
            float v=i%67<33?.28f:.03f;
            a.advance(DT,v,true,false,"normal");b.advance(DT,v,true,false,"normal");
            assertEquals(a.idleScale(31),b.idleScale(31),0);
        }
        Face p=new Face();a.setExpressive(false);a.apply(p,0);a.applyGaze(p,1,false);
        assertTrue(p.values.isEmpty());
    }
    @Test public void genericSideTiltBalancesHeadAndBodyWithoutMirroringExplicitPlans() throws Exception {
        DeepseekParameterPlan plan=new DeepseekParameterPlan();
        Pose p=new Pose();
        String frames="[{\"time\":0,\"duration\":0.5,\"parameters\":{\"AngleZ\":10,\"PositionZ\":5}}]";
        for(int sign:new int[]{-1,-1,1}) {
            p.values.clear();p.write("AngleZ",-12);
            plan.replace(frames,p);plan.balanceSpeechTilt(p);
            for(int i=0;i<28;i++){p.values.clear();plan.apply(DT,p);}
            assertTrue(sign*p.current("AngleZ")>7);
            assertTrue(sign*p.current("PositionZ")>2);
        }
        plan.replace(frames,p);
        for(int i=0;i<28;i++){p.values.clear();plan.apply(DT,p);}
        assertTrue(p.current("AngleZ")>7);
        Face face=new Face();
        plan.replace("[{\"time\":0,\"duration\":0.5,\"parameters\":{\"ParamEyeBallX\":0.2}}]",face);
        plan.apply(DT,face);assertTrue(plan.reservesGaze());
        plan.release();plan.apply(DT,face);assertFalse(plan.reservesGaze());
    }
}
