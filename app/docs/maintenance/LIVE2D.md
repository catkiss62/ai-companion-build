# Live2D、桌宠与悬浮窗口

核对基线：2026-11-17 / +439。状态为源码入口核对，不等同真机通过。[目录](INDEX.md) · [更新规则](CHANGE_GUIDE.md)

## R29.7.14 双立绘动作输入

[两套立绘](../../lib/core/ai/live2d_chat_motion.dart)只从当前回复的已完成任务匹配当轮用户。主动和无配对消息不借用屏幕上最后一句用户话。舞台加载后及 JEV 发送前核对版本、重置与动作开关。回复本身已失效则放弃该次动作请求。保持原有表情、口型与播放归属。

[动作与正文回归](../../test/r29714_motion_scope_test.dart)比较两套控制器的模拟请求，含舞台加载和读取密钥期间重置、下一轮、开关关闭与连续主动消息。

## 入口与职责

| 入口 | 用途 |
| --- | --- |
| [caicai_live2d_stage.dart](../../lib/widgets/caicai_live2d_stage.dart) | 菜菜舞台 |
| [chat_portrait_stage.dart](../../lib/widgets/chat_portrait_stage.dart) | 聊天立绘舞台 |
| [OverlayBubbleService.kt](../../android/app/src/main/kotlin/com/aicompanion/localfirst/OverlayBubbleService.kt) | 悬浮窗口生命周期 |
| [OverlaySubmissionState.kt](../../android/app/src/main/kotlin/com/aicompanion/localfirst/OverlaySubmissionState.kt) | 悬浮提交状态 |
| [senlive2dcompanion](../../android/app/src/main/kotlin/com/catkiss/senlive2dcompanion) | 原生模型/动作接入 |

## 状态与边界

悬浮展开或重连先查已存在的任务。翻到历史后保留阅读位置，点「回到底部」恢复跟随。通知与角标分开核对所属消息。工作面板挡住主聊、悬浮加载失败或旧快捷回复不能核销新角标。Android 端同时检查 OverlayServiceRecoveryTest 和 OverlayNotificationReplyTest。

菜菜与 DeepSeek 两套模型参数、动作、中心点、保存及口型策略须隔离。悬浮窗口、桌宠、App 舞台生命周期不同；UI 可见不代表生成已提交。大素材和 Cubism 接入不为小修顺带重构。

## 小改动如何落点

位置问题先看预览/正式窗口坐标与缩放；动作问题检查参数所有者、持续时间与恢复。语音只移交嘴部时不能关闭其他表情。悬浮发送保留完整文字及提交回执。

## 回归入口

[r09_chat](../../test/r09_chat_test.dart) · [overlay_generation_snapshot](../../test/overlay_generation_snapshot_test.dart)

- [caicai_live2d_stage_test.dart](../../test/caicai_live2d_stage_test.dart)
- [portable_live2d_refresh_v04258_test.dart](../../test/portable_live2d_refresh_v04258_test.dart)
- [overlay_generation_snapshot_test.dart](../../test/overlay_generation_snapshot_test.dart)
- [live2d_settings_page_test.dart](../../test/live2d_settings_page_test.dart)

上述为定位起点，不代表覆盖全部调用者。历史教训及证据见 [回归索引](REGRESSIONS.md)；执行方式见 [验证导航](VERIFICATION.md)。

人工/真机重点：边缘拖动、输入法、回前台、导入导出后立绘、双形态与两模型语音口型。

## 悬浮只读请求恢复（+441）

历史加载、TTS/桌宠状态轮询、思考翻译使用有界只读桥调用：同步异常转换为失败，超时释放等待状态，每个请求只接收一个终态，迟到/重复结果不再更新界面。原有窗口epoch继续生效，后台通道更换不接受旧返回；历史分页还核对原列表起点，避免清空后旧页回灌。发送/停止等有副作用操作不使用这条超时路径。

回归：[OverlayServiceRecoveryTest.kt](../../android/app/src/test/kotlin/com/aicompanion/localfirst/OverlayServiceRecoveryTest.kt)。此修复证明异常与无回调可恢复，不能单凭源码归因某次真机闪退。日常使用仍观察服务退出/窗口关闭/进程崩溃的区别。

+560 菜菜语音播放时，在待机姿态上按音量和重音驱动头身，随后应用显式动作。DeepSeek 唱歌按当前播放时间读取人声包络来控制眉眼。

+561 两套模型独立跟随播放器时间、拍点与 20 ms 人声轨。菜菜说话、静态、手动动作、摸头优先。旧歌缺轨只摇摆。DeepSeek 以短长两段平均和乐拍驱动收眼、笑眼与眉毛，保留原眨眼时钟。回归见 CaicaiTalkingMotionTest、DeepseekNewMotionTest。
