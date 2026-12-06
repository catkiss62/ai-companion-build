package com.catkiss.senlive2dcompanion;

import java.util.Random;

/** +555 新动作 · 连续说话。借鉴 AHHOZP/DeepSidekick 的快慢语势分离思路。
 * 输入与口型共用实际播放位置。这里只合成小幅偏移，不编排关键帧，不输出眼球、嘴或手势。 */
final class DeepseekSpeechMotion {
    // 目标值、持续时间均变化，目标之间速度连续。头、身体和眼睑共用同一条语势。
    static final class Drift {
        private float t, span, from, to;
        float advance(float dt, Random random, float seconds) {
            t+=dt;
            if(t>=span) {
                t-=span;from=to;to=2*random.nextFloat()-1;
                span=seconds*(.62f+.82f*random.nextFloat());
            }
            float u=Math.min(1,t/span);
            return from+(to-from)*u*u*(3-2*u);
        }
    }
    private final Random random;
    private final Drift turn=new Drift(),tilt=new Drift();
    private float fast,mean,phrase,weight,x,y,z,bx,by,bz,brow,lid,smile;
    DeepseekSpeechMotion() {this(new Random());}
    DeepseekSpeechMotion(Random random) {this.random=random;}
    void reset() {fast=mean=phrase=weight=x=y=z=bx=by=bz=brow=lid=smile=0;}
    private static float follow(float old,float goal,float dt,float seconds) {
        return old+(goal-old)*(1-(float)Math.exp(-dt/seconds));
    }

    // 只压低原待机的摆动，不改变 JEV、前倾或注意力的幅度；短暂换气不中断。
    // +556 只改变语势最强时保留的基础摆幅；weight 平滑回零时恢复原待机。
    float idleScale() {return idleScale(15);}
    float idleScale(int retainedPercent) {
        return 1-(1-.01f*Math.max(0,Math.min(100,retainedPercent)))*weight;
    }
    void advance(float dt,float amplitude,boolean playing,boolean strong,String emotion) {
        float level=playing && Float.isFinite(amplitude) ?
            (float)Math.sqrt(Math.max(0,Math.min(1,amplitude)-.012f)):0;
        if(level==0 && weight<.002f && phrase<.002f) {reset();return;}
        fast=follow(fast,level,dt,.055f);
        mean=follow(mean,level,dt,.25f);
        phrase=follow(phrase,level,dt,level>phrase?.14f:(playing?.38f:.19f));
        float accent=Math.max(-.7f,Math.min(1,2.8f*(fast-mean)));
        float drive=Math.min(1,phrase*3);
        weight=follow(weight,drive,dt,drive>weight?.21f:.31f);
        float side=turn.advance(dt,random,.79f), roll=tilt.advance(dt,random,.54f);
        boolean warm="happy".equals(emotion)||"excited".equals(emotion)||
            "affection".equals(emotion)||"playful".equals(emotion);
        float strength=(strong?1:.59f)*("sad".equals(emotion)?.72f:1);
        float motion=drive*strength;
        x=follow(x,motion*(6*side+1.6f*roll),dt,.105f);
        y=follow(y,motion*(2.3f*roll-6.4f*accent-1.5f*phrase),dt,.087f);
        z=follow(z,motion*(4.8f*roll-2.1f*side),dt,.12f);
        bx=follow(bx,x*.51f,dt,.155f);
        by=follow(by,y*.52f-1.5f*motion*phrase,dt,.135f);
        bz=follow(bz,z*.58f,dt,.155f);
        brow=follow(brow,motion*(.22f*accent+.065f*side),dt,.085f);
        lid=follow(lid,motion*(.14f*accent+.055f*roll-.045f*phrase),dt,.068f);
        smile=follow(smile,warm?motion*.21f*phrase:0,dt,.14f);
    }

    void apply(DeepseekParameterPlan.Target p,int reserved) {
        if(weight==0) return;
        add(p,"AngleX",x,30);add(p,"AngleY",y,30);add(p,"AngleZ",z,30);
        add(p,"PositionX",bx,30);add(p,"PositionY",by,30);add(p,"PositionZ",bz,30);
        add(p,"ParamBrowLY",brow,1);add(p,"ParamBrowRY",brow*.93f,1);
        lids(p,reserved,1+lid,smile);
    }
    private static void add(DeepseekParameterPlan.Target p,String id,float delta,float cap) {
        if(!p.accepts(id)) return;
        float v=p.current(id);
        float headroom=Math.max(0,Math.min(1,(cap-Math.abs(v))/(cap*.30f)));
        p.write(id,Math.max(-cap,Math.min(cap,v+delta*headroom)));
    }
    // 开度乘在既有表情之上，闭眼仍为零。wink/显式闭眼按左右眼分别让路。
    static void lids(DeepseekParameterPlan.Target p,int reserved,float openness,float smile) {
        if((reserved&1)==0) eye(p,"ParamEyeLOpen","LEyeSquint",openness,smile);
        if((reserved&2)==0) eye(p,"ParamEyeROpen","REyeSquint",openness,smile);
        if(reserved==0 && smile>0) DeepseekNewIdle.mix(p,"EyeSmile",1,smile);
    }
    private static void eye(DeepseekParameterPlan.Target p,String eye,String squint,float scale,float smile) {
        if(p.accepts(eye)) p.write(eye,Math.min(1.5f,Math.max(0,p.current(eye)*scale)));
        if(smile>0) DeepseekNewIdle.mix(p,squint,1,smile);
    }
}
