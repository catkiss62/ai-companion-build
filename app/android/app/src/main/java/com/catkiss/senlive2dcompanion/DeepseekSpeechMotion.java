package com.catkiss.senlive2dcompanion;

import java.util.Random;

/** +555 新动作 · 连续说话。借鉴 AHHOZP/DeepSidekick 的快慢语势分离思路。
 * 输入与口型共用实际播放位置。+557 将语句、眉眼和注视分开。保留 +556 对比，始终不写嘴和手势。 */
public final class DeepseekSpeechMotion {
    public static final int DEFAULT_IDLE_PERCENT=80;
    public static int idlePercent(int stored) {
        return stored==60 || stored==100 ? stored : DEFAULT_IDLE_PERCENT;
    }
    // 随机目标之间连续过渡，供 +556、眉眼和小幅头部调整使用。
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
    // +558 转头与侧倾共享一次换姿势的时间。到位后维持方向，音频仍能带动点头。
    static final class HeadPose {
        private float elapsed, move, hold;
        private float fromSide,fromRoll,toSide,toRoll;
        float side,roll;
        void reset() {
            elapsed=move=hold=side=roll=0;
        }
        void advance(float dt,Random random,boolean voiced) {
            if(elapsed>=move+hold && voiced) {
                fromSide=side;
                fromRoll=roll;
                toSide=2*random.nextFloat()-1;
                toRoll=2*random.nextFloat()-1;
                float distance=Math.max(Math.abs(toSide-side),Math.abs(toRoll-roll));
                move=.14f+.075f*distance+.05f*random.nextFloat();
                hold=.44f+1.06f*random.nextFloat();
                elapsed=0;
            }
            if(move==0) return;
            elapsed+=dt;
            float u=clamp(elapsed/move,0,1);
            float progress=u*u*(3-2*u);
            side=fromSide+(toSide-fromSide)*progress;
            roll=fromRoll+(toRoll-fromRoll)*progress;
        }
    }

    // Continuous aperture through independently timed high/low points.
    // A down/up pair averages 1.5 s. Vary both endpoints so this is not
    // a repeated blink or a forced return to fully open on every syllable.
    static final class LidMotion {
        private float elapsed,span,from,depth;
        private boolean lowering,deep;
        void reset() {
            elapsed=span=from=depth=0;
            lowering=deep=false;
        }
        float advance(float dt,Random random) {
            elapsed+=dt;
            if(elapsed>=span) {
                elapsed-=span;
                from=depth;
                lowering=!lowering;
                if(lowering) {
                    deep=!deep && random.nextFloat()<.21f;
                    depth=deep ? .62f+.29f*random.nextFloat() : .21f+.32f*random.nextFloat();
                    span=.13f+.20f*random.nextFloat();
                } else {
                    depth=.14f*random.nextFloat();
                    span=.16f+.22f*random.nextFloat();
                }
            }
            float u=clamp(elapsed/span,0,1);
            return from+(depth-from)*u*u*(3-2*u);
        }
    }
    private final HeadPose head=new HeadPose();
    private final LidMotion lids=new LidMotion();
    private final Random random;
    private final Drift turn=new Drift(),tilt=new Drift();
    private final Drift face=new Drift(),glanceX=new Drift(),glanceY=new Drift();
    private boolean expressive;
    private float baseline,squint,lookX,lookY,asymmetry;
    private float fast,mean,phrase,weight,x,y,z,bx,by,bz,brow,lid,smile;
    DeepseekSpeechMotion() {this(new Random());}
    DeepseekSpeechMotion(Random random) {this.random=random;}
    void reset() {
        fast=mean=phrase=weight=x=y=z=bx=by=bz=brow=lid=smile=0;
        baseline=squint=lookX=lookY=asymmetry=0;
        head.reset();
        lids.reset();
    }
    // Positive preview modes bypass preferences only for the audition lease.
    static boolean expressiveMode(int audition,boolean saved) {
        return audition==1 || (audition==0 && saved);
    }
    void setExpressive(boolean enabled) {
        if(expressive==enabled) return;
        reset();expressive=enabled;
    }
    private static float follow(float old,float goal,float dt,float seconds) {
        return old+(goal-old)*(1-(float)Math.exp(-dt/seconds));
    }

    // 只压低原待机的摆动，不改变 JEV、前倾或注意力的幅度；短暂换气不中断。
    // +556 只改变语势最强时保留的基础摆幅；weight 平滑回零时恢复原待机。
    float idleScale() {return idleScale(DEFAULT_IDLE_PERCENT);}
    float idleScale(int retainedPercent) {
        return 1-(1-.01f*idlePercent(retainedPercent))*weight;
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
        boolean warm="happy".equals(emotion)||"excited".equals(emotion)||
            "affection".equals(emotion)||"playful".equals(emotion);
        float strength=(strong?1:.59f)*("sad".equals(emotion)?.72f:1);
        float motion=drive*strength;
        if(expressive) {
            advanceExpressive(dt,level,accent,motion,warm);
            return;
        }
        // +556 reference, independent of the selected retained idle percentage.
        float side=turn.advance(dt,random,.79f), roll=tilt.advance(dt,random,.54f);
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

    // +558 头部迅速响应短重音。换姿势有停留，肩部稍晚跟随。
    private void advanceExpressive(float dt,float level,float accent,float motion,boolean warm) {
        baseline=follow(baseline,level,dt,.86f);
        float stress=clamp(3.6f*(mean-baseline),-.65f,.90f);
        head.advance(dt,random,level>0);
        float side=head.side,roll=head.roll;
        float detail=turn.advance(dt,random,.52f);
        x=follow(x,motion*(8.4f*side+1.6f*roll+3.4f*detail),dt,.046f);
        y=follow(y,motion*(2.7f*roll-1.8f*stress-7.5f*accent),dt,.072f);
        z=follow(z,motion*(7.1f*roll-2.1f*side-2.6f*detail),dt,.051f);
        bx=follow(bx,x*.48f,dt,.14f);
        by=follow(by,y*.48f-1.2f*motion*phrase,dt,.13f);
        bz=follow(bz,z*.49f,dt,.15f);

        // 上下眼皮同步舒展。小幅重音修饰开度，避免短音节驱动眼皮快速抖动。
        float flutter=face.advance(dt,random,.30f);
        float dip=lids.advance(dt/3f,random);
        float depth=clamp(dip-.075f*accent-.038f*stress,0,.94f);
        lid=follow(lid,-motion*depth,dt,.036f);
        squint=follow(squint,motion*depth*.32f,dt,.065f);
        smile=follow(smile,warm?motion*phrase*(.22f-.085f*flutter):0,dt,.10f);
        brow=follow(brow,motion*(.32f*accent+.12f*flutter+.045f*side),dt,.071f);
        asymmetry=follow(asymmetry,.041f*motion*roll,dt,.11f);

        // Tiny binocular shifts relative to the final viewer compensation.
        lookX=follow(lookX,.064f*motion*glanceX.advance(dt,random,.46f),dt,.073f);
        lookY=follow(lookY,motion*(.034f*glanceY.advance(dt,random,.51f)+.009f*accent),dt,.08f);
    }
    private static float clamp(float v,float low,float high) {
        return Math.max(low,Math.min(high,v));
    }
    void applyGaze(DeepseekParameterPlan.Target p,float focus,boolean blocked) {
        if(!expressive || blocked || weight==0 || focus<=0) return;
        // Do not introduce a visible jump on the frame a closed eye opens.
        float shown=clamp(Math.min(p.current("ParamEyeLOpen"),p.current("ParamEyeROpen"))*2,0,1);
        if(shown==0) return;
        add(p,"ParamEyeBallX",lookX*focus*shown,1);
        add(p,"ParamEyeBallY",lookY*focus*shown,1);
    }

    void apply(DeepseekParameterPlan.Target p,int reserved) {
        if(weight==0) return;
        add(p,"AngleX",x,30);add(p,"AngleY",y,30);add(p,"AngleZ",z,30);
        add(p,"PositionX",bx,30);add(p,"PositionY",by,30);add(p,"PositionZ",bz,30);
        if(!expressive || (reserved&1)==0) add(p,"ParamBrowLY",brow+asymmetry,1);
        if(!expressive || (reserved&2)==0) add(p,"ParamBrowRY",brow*.93f-asymmetry,1);
        if(expressive) {
            if((reserved&1)==0 && p.current("ParamEyeLOpen")>0)
                DeepseekNewIdle.mix(p,"LEyeSquint",1,squint);
            if((reserved&2)==0 && p.current("ParamEyeROpen")>0)
                DeepseekNewIdle.mix(p,"REyeSquint",1,squint);
            if(reserved==0) DeepseekNewIdle.mix(p,"BrowInnerUp",1,Math.max(0,brow)*.36f);
        }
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
