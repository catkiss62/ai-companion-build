package com.catkiss.senlive2dcompanion;

/** 菜菜日常说话。语音重音带动头部和稍慢的身体，待机先写基姿，显式动作随后覆盖。 */
final class CaicaiTalkingMotion {
    private float fast, phrase, phase, turn, nod, lean;

    void update(float dt, float volume, boolean speaking, boolean blocked, CaicaiParameterPlan.Target target) {
        if (blocked || dt <= 0 || dt > .25f) {
            fast = phrase = turn = nod = lean = 0;
            return;
        }
        float level = speaking ? Math.min(1f, Math.max(0f, volume)) : 0f;
        fast = follow(fast, level, dt, .075f);
        phrase = follow(phrase, fast, dt, .28f);
        if (fast + phrase + Math.abs(turn) + Math.abs(nod) + Math.abs(lean) < .008f) return;
        phase += dt * (1.8f + 2.6f * phrase);
        float accent = fast - phrase;
        float side = .67f * (float)Math.sin(phase) + .33f * (float)Math.sin(phase * 1.73f + .9f);
        turn = follow(turn, side * phrase * 12f, dt, .10f);
        nod = follow(nod, accent * 17f + phrase * 6f * (float)Math.sin(phase * 1.24f), dt, .08f);
        lean = follow(lean, turn * .38f, dt, .20f);
        add(target, "ParamAngleX3", turn);
        add(target, "ParamAngleY2", nod);
        add(target, "ParamAngleZ", turn * .44f);
        add(target, "ParamAngleZ2", turn * .44f);
        add(target, "ParamBodyAngleX", lean);
        add(target, "ParamBodyAngleZ", -lean * .6f);
    }

    private static void add(CaicaiParameterPlan.Target target, String id, float delta) {
        if (target.accepts(id)) target.write(id, target.current(id) + delta);
    }

    private static float follow(float value, float goal, float dt, float seconds) {
        return goal + (value - goal) * (float)Math.exp(-dt / seconds);
    }
}
