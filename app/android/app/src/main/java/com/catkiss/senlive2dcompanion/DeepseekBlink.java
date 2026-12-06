package com.catkiss.senlive2dcompanion;

import java.util.Random;

/** +555 自主眼睑。眨眼之间开度也缓慢变化；始终乘在既有表情上。 */
final class DeepseekBlink {
    private static final String[] EYES={"ParamEyeLOpen","ParamEyeROpen"};
    private final Random random;
    private final DeepseekSpeechMotion.Drift flutter=new DeepseekSpeechMotion.Drift();
    private float wait,age=-1,depth,down,hold,up,skew;
    private boolean blocked,second;
    DeepseekBlink() {this(new Random());}
    DeepseekBlink(Random random) {this.random=random;reset();}
    void reset() {age=-1;second=false;wait=2.8f+random.nextFloat()*3.7f;}
    private void begin() {
        age=0;
        depth=second||random.nextFloat()>.80f?.12f+.59f*random.nextFloat():1;
        down=(.061f+.032f*random.nextFloat())*(.64f+.36f*depth);
        hold=.018f+.038f*random.nextFloat();
        up=(.11f+.092f*random.nextFloat())*(.64f+.36f*depth);
        skew=(random.nextFloat()-.5f)*.012f;
    }
    void update(float dt,boolean reserved,DeepseekParameterPlan.Target target) {
        update(dt,reserved?3:0,target);
    }
    void update(float dt,int reservedMask,DeepseekParameterPlan.Target target) {
        dt=Math.max(0,Math.min(.1f,dt));
        if(reservedMask==3) {if(!blocked) reset();blocked=true;return;}
        blocked=false;
        float rest=.976f+.024f*flutter.advance(dt,random,.43f);
        if(age<0 && (wait-=dt)<=0) begin();
        if(age>=0) age+=dt;
        for(int i=0;i<EYES.length;i++) {
            if((reservedMask & (1<<i))!=0 || !target.accepts(EYES[i])) continue;
            float close=0;
            if(age>=0) {
                float t=age-Math.max(0,i==0?skew:-skew);
                float u=Math.max(0,Math.min(1,Math.min(t/down,(down+hold+up-t)/up)));
                close=depth*u*u*(3-2*u);
            }
            target.write(EYES[i],target.current(EYES[i])*rest*(1-close));
        }
        if(age>=down+hold+up+Math.abs(skew)) {
            if(!second && random.nextFloat()>.90f) {second=true;age=-1;wait=.06f+.13f*random.nextFloat();}
            else reset();
        }
    }
}
