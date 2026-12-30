# 沉浸房间与模型对谈

核对基线：2026-11-17 / +439。状态为源码入口核对，不等同真机通过。[目录](INDEX.md) · [更新规则](CHANGE_GUIDE.md)

## R29.7.13 摘要限制从目录保持到正文

[本轮要求](../../lib/core/agent/read_instruction.dart)区分对谈话题和读取范围。目标尚未确认时依然先找目录。即使讨论的是拍照功能，明确只看摘要时，[预选目录](../../lib/core/agent/semantic_tool_route.dart)和[房间读取](../../lib/core/history/room_history_reader.dart)只用基本信息、已有摘要和发言时间。模型改要求原文或详细整理、再次提交相同目标时也沿用原限制。无归档摘要时说明缺失，不找末尾发言代替。

模型对谈的时间和正文存于同一 JSON 行。[时间投影](../../lib/core/model_dialogue/model_dialogue_repository.dart)只返回时间字段。旧 SQLite 若缺少 JSON 函数，摘要模式下不退回读取发言，此时时间可能未知，按日期定位可能需要补充信息。

## 入口与职责

| 入口 | 用途 |
| --- | --- |
| [immersive_room_page.dart](../../lib/features/immersive/immersive_room_page.dart) | 沉浸 UI 与会话 |
| [immersive_room_repository.dart](../../lib/core/immersive/immersive_room_repository.dart) | 房间记录 |
| [immersive_archive_worker.dart](../../lib/core/immersive/immersive_archive_worker.dart) | 归档处理 |
| [model_dialogue_repository.dart](../../lib/core/model_dialogue/model_dialogue_repository.dart) | 模型对谈记录 |
| [model_dialogue_time.dart](../../lib/core/model_dialogue/model_dialogue_time.dart) | 对谈时间 |

## 状态与边界

房间接续遵守主聊重置时间与扮演边界。重答失败保留原答和插图，截断后可选原答，旧窗口无权消费新版草稿。模型对谈点名按当前参与者解析，未知或不唯一时保留输入，各自使用对应通道的思考力度，禁止跨模型代答。归档按实际发言者标记。

两类房间的记录、总结与结束归档不能混入普通聊天进度。沉浸摘要从最早未处理完整消息推进；结束归档按原文分批，不能信任旧摘要已覆盖全部。模型对谈重试固定对应模型，不跨服务商兜底。

## 小改动如何落点

改上下文或整理限制须核对实际发送消息与游标增量；单条超大消息、批次累计时间和失败重试仍需关注。布局改动检查输入法、窄屏和房间状态持久化。

## 回归入口

[immersive_stop_commit_v042104](../../test/immersive_stop_commit_v042104_test.dart) · [r09_room_boundaries](../../test/r09_room_boundaries_test.dart) · [model_dialogue_dynamic_channel](../../test/model_dialogue_dynamic_channel_test.dart) · [model_dialogue_memory_v042114](../../test/model_dialogue_memory_v042114_test.dart) · [model_dialogue_page_v042113](../../test/model_dialogue_page_v042113_test.dart)

- [immersive_stop_commit_v042104_test.dart](../../test/immersive_stop_commit_v042104_test.dart)
- [model_dialogue_recovery_v042117_test.dart](../../test/model_dialogue_recovery_v042117_test.dart)
- [model_dialogue_memory_v042114_test.dart](../../test/model_dialogue_memory_v042114_test.dart)
- [room_history_v042115_test.dart](../../test/room_history_v042115_test.dart)

上述为定位起点，不代表覆盖全部调用者。历史教训及证据见 [回归索引](REGRESSIONS.md)；执行方式见 [验证导航](VERIFICATION.md)。

人工/真机重点：长房间结束、离开多日再结束、停止归档重试、固定模型失败。

### 房间插图

- 右上角「插图设置」默认关闭，手动和自动都调第一通道 Flash 选镜。只传可见正文、最多八条房内前文的末 3600 字与角色资料，不传思考或普通记忆。可爱、成熟两套均为成年非写实本体，Q 形态不生成。连接、密钥、模型由原生图服务管理。
- `room_art_service.dart` 先在流中预选一次（3 个完整段落且 160 字），正文事务成功才排队绘制。无提前窗口且达到 550 字时可选两幕。规划串行承接完整服装，局部换装仅改当前插图。换装后首次失败可重试。原图仅在新图落库时替换。重新打开不自动重发计费请求。
- `room_art_engine.dart` 负责角色分镜、服装事件和 NovelAI 请求。使用场景全员可见衣物的最高基础档，0–3 以 65/25/10 的权重上浮 0/1/2，封顶 3，同回复重复档调整，4 保持。默认衣服的露肩判 3 是预期行为。画面标签不反写剧情。
- `room_art_v1:` 保存按房间与消息绑定的批次，`room_art_media:` 绑定段号和共享媒体。消息重生成及删除房间同事务释放，模型归档和普通聊天只读正文。测试入口为 `test/room_art_engine_test.dart`、`test/room_art_service_test.dart`、`test/room_art_view_test.dart`。

### +609 插图中断与恢复

- 总生图关闭时，新回复不再提交分镜。设置页显式翻译保持独立。流式预判不授权绘图，最终正文提交后先记段落范围。退出只等本地写入，不等画图网络。
- 绘图发出前记录未确认状态。重进只可由用户决定继续，避免自动重发。重画失败保留旧图。核对 `test/room_art_service_test.dart` 和 `test/room_art_view_test.dart`。
