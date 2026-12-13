package com.catkiss.senlive2dcompanion;

/** 新动作 · 唱歌。参考 DeepFish 普通版的反向摇摆、歪头律动和慢摇。
 * 播放器只发布只读时间锚，GL 不触碰 MediaPlayer 或磁盘。按两套模型分别写头身输入，表情让出被占用的眼睛。 */
public final class DeepseekNewDance {
    static final String[] NAMES={"反向摇摆","歪头律动","慢摇"};
    private static final class Anchor {
        final Object owner;
        final long at=System.nanoTime();
        final int position,duration,period,phase;
        final byte[] vocal;
        Anchor(Object o,int pos,int len,int beat,int start,byte[] track) {
            owner=o;position=pos;duration=len;period=beat;phase=start;vocal=track;
        }
    }
    private static volatile Anchor audio;
    public static synchronized void sync(Object owner,int position,int duration,int period,int phase,byte[] vocal) {
        audio=new Anchor(owner,position,duration,period,phase,vocal);
    }
    public static synchronized void release(Object owner) {
        if(audio!=null && audio.owner==owner) audio=null;
    }
    private int preview=-1;
    private float age,weight,x,y,z,b,opening=-1;
    void cancel(){preview=-1;weight=0;opening=-1;}
    boolean active(){return weight>.001f;}
    void preview(String name){
        for(int i=0;i<NAMES.length;i++) if(NAMES[i].equals(name)) {preview=i;age=0;return;}
    }
    static float mouth(byte[] data,float ms) {
        if(data==null||data.length==0) return -1;
        float u=Math.max(0,ms/20-.5f);
        int i=(int)u;
        if(i>=data.length) return 0;
        int a=data[i]&255,b=i+1<data.length?data[i+1]&255:0;
        return .83f*(a+(b-a)*(u-i))/255;
    }
    void tick(float dt,boolean blocked) {
        if(blocked){cancel();return;}
        Anchor a=audio;
        float elapsed=a==null?0:(System.nanoTime()-a.at)*1e-6f;
        float ms=a==null?0:a.position+Math.min(150,elapsed);
        boolean playing=a!=null&&elapsed<350&&ms<a.duration;
        opening=playing?mouth(a.vocal,ms):-1;
        if(playing) preview=-1;
        if(preview>=0&&(age+=dt)>5.4f) preview=-1;
        if(!playing&&preview<0) {
            weight=Math.max(0,weight-dt*2.4f);
            return;
        }
        weight=Math.min(1,weight+dt*2.4f);
        // 旧歌或拍点不确定时使用舒缓节奏。每 16 拍换一组，在交界处归零。
        float beats=playing?(ms-a.phase)/(a.period>0?a.period:620f):age/.58f;
        int style=playing?(int)(Math.max(0,beats)/16)%3:preview;
        float t=beats*(style==2?.125f:.25f);
        float s=DeepseekNewIdle.wave(t),pulse=DeepseekNewIdle.wave(style==2?beats*.5f:beats);
        x=(style==0?12:5)*s;y=(style==2?2:4)*pulse;
        z=(style==1?14:8)*s;b=-(style==0?15:9)*s;
    }
    void apply(DeepseekParameterPlan.Target p){
        if(!active()) return;
        DeepseekNewIdle.dancePose(p,x,y,z,b,weight);
        DeepseekNewIdle.mix(p,"PositionX",-x*.6f,weight);
    }
    // 菜菜与 DeepSeek 共用只读播放时钟，每个模型独立淡入、淡出。
    void applyCaicai(CaicaiParameterPlan.Target p) {
        if (!active()) return;
        mixCaicai(p, "ParamAngleX3", x);
        mixCaicai(p, "ParamAngleY2", y);
        mixCaicai(p, "ParamAngleZ", z);
        mixCaicai(p, "ParamAngleZ2", z);
        mixCaicai(p, "ParamBodyAngleX", b);
        mixCaicai(p, "ParamBodyAngleZ", -.58f * z);
    }
    private void mixCaicai(CaicaiParameterPlan.Target p, String id, float value) {
        if (p.accepts(id)) p.write(id, p.current(id) * (1 - .82f * weight) + value * weight);
    }
    // Read a short phrase from the recording by playback time, including after a seek.
    void singingFace(DeepseekParameterPlan.Target p, int reserved) {
        Anchor a = audio;
        if (!active() || opening < 0 || a == null || a.vocal == null) return;
        int ms = a.position + (int)Math.min(150, (System.nanoTime()-a.at)*1e-6);
        // +560: a half-second vocal contour, independent of beat and brow accents.
        // Multiply the current opening so a natural blink stays closed.
        float lidLevel = 0;
        for (int i = 0; i < 10; i++) {
            lidLevel += mouth(a.vocal, Math.max(0, ms - i * 50)) / 10f;
        }
        if (lidLevel >= .025f) {
            float lidStrength = Math.min(1f, lidLevel * 6f) * weight;
            DeepseekSpeechMotion.lids(p, reserved,
                    1f + (lidLevel - .36f) * .32f * lidStrength, 0f);
        }

        // Keep the newer short attack and phrase timing for the brows only.
        float level = 0, attack = 0;
        for (int i = 0; i < 20; i++) {
            float sample = ms < i * 20 ? 0 : mouth(a.vocal, ms - i * 20);
            level += sample / 20f;
            if (i < 5) attack += sample / 5f;
        }
        if (level < .025f) return;
        float strength = Math.min(1f, (level - .025f) * 3.6f) * weight;
        float beats = (ms - a.phase) / (a.period > 0 ? a.period : 620f);
        float phrase = .5f + .5f * DeepseekNewIdle.wave(beats * .25f);
        float accent = Math.max(0, Math.min(1, (attack - level) * 3f));
        float soften = phrase * phrase * (1f - .65f * accent);
        float brow = (.12f + .27f * level + .19f * accent - .22f * soften) * strength;
        if ((reserved & 1) == 0 && p.accepts("ParamBrowLY")) p.write("ParamBrowLY", Math.min(1,p.current("ParamBrowLY")+brow));
        if ((reserved & 2) == 0 && p.accepts("ParamBrowRY")) p.write("ParamBrowRY", Math.min(1,p.current("ParamBrowRY")+brow));
    }
    float opening(){return opening;}
}
