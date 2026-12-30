# 人格、双形态、情绪与感官

核对基线：2026-11-17 / +439。状态为源码入口核对，不等同真机通过。[目录](INDEX.md) · [更新规则](CHANGE_GUIDE.md)

## R29.7.15 区分事物喜好和相处反馈

[偏好边界](../../lib/core/models/personality_learning.dart)与[记忆准入](../../lib/core/memory/memory_admission_policy.dart)共用对象判断。节奏、幽默、主动单独出现时不决定对象。整理模型标出的本人内容引文不能再以相同或更短片段学习说话风格。另句明确反馈仍可独立记录，保留观察期和原有适用范围。回归见 [归属测试](../../test/r11_attribution_test.dart)。

## R29.7.14 重答、澄清与手动互动

[萌心观察](../../lib/core/integration/moe_reply_ownership.dart)为最新助手回复保留一份不含正文的撤回快照。撤回按消息、修订和当前状态同事务核对，其他有效观察晚到时也更新不含该回复的状态。保留显示偏好。旧档只有单事件且能一致复算时才逆转，缺少前态的多事件不猜、不叠加。核对[重答与恢复](../../test/moe_observation_source_v042104_test.dart)。

[心情](../../lib/core/mood/mood_state.dart)按修复后的有效余量排序。仍有效且未解决的事在四小时后仍可澄清。多件事在原判断请求内最多列三件，指向含糊就不指定。重置、角色扮演、明确拒读时不额外带回旧话。见[心情测试](../../test/persistent_mood_v04267_test.dart)。

[手动互动](../../lib/core/personality/playful_form_state.dart)按点击时间判断十分钟窗口。主动另起话题、点击后已有主动消息、重试过期或时钟倒拨都不说刚发生。准备提示和 WAIT 不消耗点击，不改形态、气焰及锁定。见[互动回归](../../test/r29714_motion_scope_test.dart)。

## 入口与职责

| 入口 | 用途 |
| --- | --- |
| [playful_form_state.dart](../../lib/core/personality/playful_form_state.dart) | 调皮形态状态 |
| [form_context_snapshot.dart](../../lib/core/personality/form_context_snapshot.dart) | 本轮形态快照 |
| [emotion_episode_engine.dart](../../lib/core/emotion/emotion_episode_engine.dart) | 情绪事件 |
| [mood_service.dart](../../lib/core/mood/mood_service.dart) | 持续心情 |
| [somatic_engine.dart](../../lib/core/somatic/somatic_engine.dart) | 用户触碰与助手事件 |
| [moe_shadow_coordinator.dart](../../lib/core/integration/moe_shadow_coordinator.dart) | 萌属性协调 |

## 状态与边界

气焰/形态、即时情绪、持续心情与萌属性不是一个数值。somatic 已有双向触碰事件，参考感官设计的全部设想并未因此实现。口吻、立绘、TTS 和入库描述应取同一轮正确状态。

## 小改动如何落点

调阈值前跟踪本轮开始→判定→提交→播放→退出；停止不能留下已取消轮的变化。不要全局替换人设中的“我”，其可能指用户。

私下对话有需要时以「主人」为基础，可省略称呼，也可按当下情境加前缀或起外号。短期称呼不因反复出现而升级成偏好。默认称呼与记忆整理提示见 [user_address_policy.dart](../../lib/core/rules/user_address_policy.dart)，验证覆盖普通聊天、主动消息、沉浸对白及绑定本人 QQ 私聊。

## 回归入口

- [user_address_policy_test.dart](../../test/user_address_policy_test.dart)
- [playful_integrity_v04265_test.dart](../../test/playful_integrity_v04265_test.dart)
- [form_context_continuity_test.dart](../../test/form_context_continuity_test.dart)
- [somatic_policy_test.dart](../../test/somatic_policy_test.dart)
- [small_form_presentation_test.dart](../../test/small_form_presentation_test.dart)

上述为定位起点，不代表覆盖全部调用者。历史教训及证据见 [回归索引](REGRESSIONS.md)；执行方式见 [验证导航](VERIFICATION.md)。

人工/真机重点：变身/回落最后一轮、停止、重生成，以及两套 Live2D 与语音同步。
