package com.catkiss.senlive2dcompanion;

import java.util.Random;

/** 新动作 · 待机。参考 DeepFish 普通版的短场景，改用本模型的输入参数。
 * +555 添加眼睑、笑眼，不写眼球方向，不改旧呼吸、手臂或物理输出。 */
final class DeepseekNewIdle {
    static final String[] NAMES={"侧头张望","慢歪头","发呆","无声哼歌","想一想","打哈欠","打盹"};
    private final Random random=new Random();
    private int selected=-1,previous=-1;
    private float age,wait=18,side=1;
    private boolean wasWaiting,preview;
    void cancel() {selected=-1;preview=false;}
    boolean active() {return selected>=0;}
    int reservedEyeMask(){return selected==5 || selected==6 ? 3:0;}
    boolean start(String name,boolean manual) {
        for(int i=0;i<NAMES.length;i++) if(NAMES[i].equals(name)) {
            selected=previous=i;age=0;preview=manual;
            side=random.nextBoolean()?1:-1;wait=24+random.nextFloat()*26;return true;
        }
        return false;
    }
    void update(float dt,DeepseekParameterPlan.Target p,boolean blocked,boolean grass,
                boolean happy,boolean waiting,boolean tired) {
        if(blocked || grass) {cancel();wait=Math.max(4,wait);wasWaiting=false;return;}
        if(waiting&&!wasWaiting&&!preview) {cancel();wait=1.7f;}
        wasWaiting=waiting;
        if(!preview&&((selected==4&&!waiting)||((selected==5||selected==6)&&!tired))) cancel();
        if(!active()&&(wait-=dt)<=0) {
            int pick=waiting?4:tired&&random.nextBoolean()?5+random.nextInt(2):
                    happy&&random.nextBoolean()?3:random.nextInt(3);
            if(pick==previous&&pick<3) pick=(pick+1)%3;
            start(NAMES[pick],false);
        }
        if(!active()) return;
        // 张望、哼歌约 3.4 秒，打盹约 5 秒。头领先，身体滞后。
        float t=(age+=dt)/(selected==6?5.2f:selected==1||selected==2?4.6f:3.4f);
        if(t>=1) {cancel();return;}
        float w=envelope(t),s=side*wave(t),late=side*wave(t-.08f);
        float x=0,y=0,z=0,b=0;
        switch(selected) {
            case 0:x=15*s;z=-4*s;b=7*late;break;
            case 1:z=14*side*wave(t*1.4f);break;
            case 2:z=8*side;y=-4+2*wave(t);break;
            case 3:z=11*wave(t*2.4f);b=-7*wave(t*2.4f-.12f);
                y=3*wave(t*4.8f);mix(p,"ParamMouthForm",.65f,w);break;
            case 4:y=9;z=10*side;mix(p,"BrowInnerUp",.42f,w);break;
            case 5:y=12;z=-4*side;mix(p,"ParamMouthOpenY",.68f,w*w);break;
            case 6:y=-18*Math.min(1,t*1.65f)+29*(float)Math.exp(-Math.pow((t-.71)/.085,2));
                z=6*side;break;
            default:return;
        }
        float lid=0,smile=0;
        switch(selected) {
            case 0:lid=.10f*s;break;
            case 1:lid=-.09f;break;
            case 2:lid=-.39f+.06f*s;break;
            case 3:lid=-.22f+.06f*s;smile=.55f;break;
            case 4:lid=-.17f;break;
            case 5:lid=-.91f*w;break;
            case 6: // 头垂下时合眼，惊醒时先睁眼。
                float wake=Math.max(0,Math.min(1,(t-.57f)/.11f));
                lid=-Math.min(1,t*2.7f)*(1-wake)+.25f*wake;break;
        }
        DeepseekSpeechMotion.lids(p,0,1+lid*w,smile*w);
        // +557 Only the head takes over. Do not aim an unused body axis at zero.
        // The two rhythmic idles blend at most 25% on the axes they actually move.
        angles(p,x,y,z,w);
        if(selected==0) mix(p,"PositionX",x*.38f,.25f*w);
        if(selected==0 || selected==3) mix(p,"PositionZ",b,.25f*w);
    }
    static float wave(float turns) {return (float)Math.sin(2*Math.PI*turns);}
    static float envelope(float t) {
        float u=Math.max(0,Math.min(1,Math.min(t,1-t)*4));
        return u*u*(3-2*u);
    }
    static void mix(DeepseekParameterPlan.Target p,String id,float goal,float weight) {
        if(p.accepts(id)) p.write(id,p.current(id)+(goal-p.current(id))*weight);
    }
    private static void angles(DeepseekParameterPlan.Target p,float x,float y,float z,float w) {
        mix(p,"AngleX",x,w);mix(p,"AngleY",y,w);mix(p,"AngleZ",z,w);
    }
    // Song choreography deliberately owns the full body.
    static void dancePose(DeepseekParameterPlan.Target p,float x,float y,float z,float body,float w) {
        angles(p,x,y,z,w);
        mix(p,"PositionX",x*.38f,w);mix(p,"PositionY",y*.45f,w);mix(p,"PositionZ",body,w);
    }
}
