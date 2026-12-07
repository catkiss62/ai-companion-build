package com.catkiss.senlive2dcompanion;

/** 新动作 · 唱歌。参考 DeepFish 普通版的反向摇摆、歪头律动和慢摇。
 * 播放器只发布只读时间锚，GL 不触碰 MediaPlayer 或磁盘。只用头身输入带动肩，不写物理输出或眼部。 */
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
    // Read a short phrase from the recording by playback time, including after a seek.
    void singingFace(DeepseekParameterPlan.Target p, int reserved) {
        Anchor a = audio;
        if (!active() || opening < 0 || a == null || a.vocal == null) return;
        int ms = a.position + (int)Math.min(150, (System.nanoTime()-a.at)*1e-6);
        float level = 0;
        for (int i=0; i<10; i++) level += mouth(a.vocal, Math.max(0, ms-i*50)) / 10f;
        if (level < .025f) return;
        float brow = level * .25f * weight;
        if ((reserved & 1) == 0 && p.accepts("ParamBrowLY")) p.write("ParamBrowLY", Math.min(1,p.current("ParamBrowLY")+brow));
        if ((reserved & 2) == 0 && p.accepts("ParamBrowRY")) p.write("ParamBrowRY", Math.min(1,p.current("ParamBrowRY")+brow));
        float strength = Math.min(1f, level * 6f) * weight;
        DeepseekSpeechMotion.lids(p, reserved, 1f + (level-.36f)*.32f*strength, 0f);
    }
    float opening(){return opening;}
}
