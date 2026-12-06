package com.catkiss.senlive2dcompanion;

/** 新动作 · JEV。参考 WHALEL2D 短促的语气动作与 DeepFish 的组合神态。
 * 整轮最多一次，作用于旧四拍或对应语音段。+555 加入眼睑和静默嘴形，保留眼球、播放口型和手势。 */
final class DeepseekNewReaction {
    static final String[] NAMES={"挑一下眉","轻摇头","连点两下","缩一下","叹气","害羞低头","得意扬头","偷笑","无语","吓一跳"};
    private int selected=-1;
    private float age,strength;
    boolean active(){return selected>=0;}
    void cancel(){selected=-1;}
    void start(String name,boolean strong,float delay) {
        cancel();
        for(int i=0;i<NAMES.length;i++) if(NAMES[i].equals(name)) {
            selected=i;age=-delay;strength=strong?1:.60f;break;
        }
    }
    void update(float dt,DeepseekParameterPlan.Target p) {
        update(dt,p,0,false);
    }
    void update(float dt,DeepseekParameterPlan.Target p,int reserved,boolean audio) {
        if(!active()||(age+=dt)<0) return;
        float t=age/(selected==0||selected==3||selected==9?.82f:selected==4?1.9f:1.38f);
        if(t>=1) {cancel();return;}
        float w=DeepseekNewIdle.envelope(t)*strength,s=DeepseekNewIdle.wave(t);
        float x=0,y=0,z=0,b=0,brow=0;
        switch(selected) {
            case 0:brow=.65f;z=3;break;
            case 1:x=10*DeepseekNewIdle.wave(t*1.6f);break;
            case 2:y=-5+5*(float)Math.cos(4*Math.PI*t);break;
            case 3:y=-7;b=-9;break;
            case 4:y=6*s-4;b=4*s-4;break;
            case 5:y=-10;z=6;b=-3;break;
            case 6:y=9;z=-5;b=5;brow=.3f;break;
            case 7:y=-5;z=6;b=7*DeepseekNewIdle.wave(t*2.5f)*Math.min(1,t*2.7f);break;
            case 8:z=-9;y=-3;brow=-.38f;break;
            case 9:y=10*(1-t);b=-11*(1-t);brow=.75f;break;
            default:return;
        }
        float lid=0,smile=0,mouth=0,opening=0;
        switch(selected) {
            case 0:lid=.16f;break;
            case 1:lid=-.10f;break;
            case 2:lid=y*.018f;break;
            case 3:lid=-.51f;mouth=-.32f;break;
            case 4:lid=-.45f;opening=.26f*(1-t);break;
            case 5:lid=-.26f;mouth=.20f;break;
            case 6:lid=-.23f;smile=.46f;mouth=.66f;break;
            case 7:lid=-.49f;smile=.83f;mouth=.87f;break;
            case 8:lid=-.43f;mouth=-.47f;break;
            case 9:lid=.44f;opening=.43f;break;
        }
        DeepseekSpeechMotion.lids(p,reserved,1+lid*w,smile*w);
        if(!audio) {
            if(mouth!=0) DeepseekNewIdle.mix(p,"ParamMouthForm",mouth,w);
            if(opening>0) DeepseekNewIdle.mix(p,"ParamMouthOpenY",opening,w);
        }
        offset(p,"AngleX",x*w);offset(p,"AngleY",y*w);offset(p,"AngleZ",z*w);
        offset(p,"PositionY",b*w);offset(p,"ParamBrowLY",brow*w);
        if(selected!=0) offset(p,"ParamBrowRY",brow*w);
    }
    private static void offset(DeepseekParameterPlan.Target p,String id,float change) {
        if(change==0||!p.accepts(id)) return;
        float cap=id.startsWith("ParamBrow")?1:30;
        p.write(id,Math.max(-cap,Math.min(cap,p.current(id)+change)));
    }
}
