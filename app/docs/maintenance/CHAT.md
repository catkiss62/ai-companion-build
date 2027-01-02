# 聊天、模型路由与上下文

核对基线：2026-11-17 / +439。状态为源码入口核对，不等同真机通过。[目录](INDEX.md) · [更新规则](CHANGE_GUIDE.md)

## R30.2 私有读取的有效期

[主聊执行器](../../lib/core/ai/durable_generation_runner.dart)用本人原话确定[记忆范围](MEMORY.md#r302-区分长期检索与旧聊天)。[手机查询](PHONE.md#r302-按栏目读取)的开关版本随工具结果保留到本次请求、重试及最终提交。和山谷私有读取共用发送前检查及中间草稿保护。结果已混入回复且授权失效时丢弃该次生成，不能把旧正文写入历史或重试日志。对照[带切换的主聊回归](../../test/r302_source_turn_test.dart)。

## R29.9.13.1 网页原文交接

[分段](../../lib/core/autonomy/web_page_evidence.dart)优先保留同一段落、问答与表格。目录和明确指定的段号使用同一份正文。正文通道只重排本次已有的工具回执，网页作为不可信资料，不带走上一个模型的推理内容。

[投放](../../lib/core/ai/web_answer_evidence.dart)在[实际发送](../../lib/core/ai/deepseek_client.dart)前按目标模型和服务估算余量，扣除既有人设、对话、记忆、工具及输出。短页尽量完整，长页保留正文片段、目录、限制、出处和读取时间。多来源分配空间，资料不够时标出缺段。接口未提供可信的实时上限，估算不代表真实 token 数。切换通道从初始材料重新选择。重开任务清除旧尝试的临时来源，按新权限重新获取。

核对 `generation_request_state_v1.webDelivery` 的页数、完整页、已投放段和节选。不要把提取成功当作模型读完。[验收入口](VERIFICATION.md#联网查证与原文交接)

## R29.9.10 看图后的原话来源

主聊核对识图成功、摘要实际送入最终正文请求、回答短句与观察相符。主动分享只在准备好附件后匹配对应帧。使用[山谷来源](../../lib/core/memory/valley_memory_origin.dart)的既有分句摘要，和独立核验的生活记录合并去重。标注用于区分游戏与现实，不证明模型把画面认对了。不存整段识图稿，不把整轮现实内容一起排除。核对省略山谷名、同句现实约定、清单无图、识图失败和其他游戏。

## R29.9.8 山谷分享入聊

[消息生成](../../lib/core/desire/proactive_engine.dart)只把选中经历的事实和有来源的识图摘要交给正文模型，保留 WAIT。游戏原图不进入正文模型。配图时只依据被选经历给相关回答片段加游戏来源标记，不能借用同一次存档里其他鱼获或收成的证据。图片来自[同一次帧校验](../../lib/core/valley/valley_replay.dart)，作为普通聊天附件与正文写入同一条消息。核对缺图、跨午夜、用户插话、重启和已有投递。主聊问画面仍走独立查看入口。

## R29.9.7 主聊回看

[问句与选帧](../../lib/core/valley/valley_view_query.dart)分开当前画面与历史经历。问能力、界面、纯文字日记或战绩不自动回看。第一通道只从符合本次问题的清单选同一事件的帧。紧邻追问核对原问答、事件和回看授权代次，不能按清单顺序套用上一轮的编号。清单与回放摘要沿用主聊私有来源校验，不放进诊断。这类问答不会自动发图。

## R29.9.6 主聊看山谷

[问题范围](../../lib/core/valley/valley_view_query.dart)与[文字查询](../../lib/core/agent/game_record_query.dart)分开。明确的视角直接选，只有已指向山谷画面但视角不清时才考虑调用第一通道规划。问功能、问界面、转述、拒看或只问战绩时不传图。无游戏名的追问要核对紧邻问答与当前绑定。角色扮演和附件不借此读取山谷图片。

[生成入口](../../lib/core/ai/durable_generation_runner.dart)在请求、重试与落库前验证来源。只将可见信息交给正文，注明示意和视角回退。识图摘要不进召回快照，问答标记只保存视角与校验值。测试「能看 3D 吗」「看看山谷 3D 和最近一竿」「换个角度呢」及删除前一句后重试。

## R29.9.5 主聊里的山谷笔记

[主聊生成](../../lib/core/ai/durable_generation_runner.dart)在明确谈山谷或紧接上轮同一绑定的指代时，按相关性选至多 3 条，只给正文。拒读、跨游戏、角色扮演、附带资料与无关聊天不带入。单项游戏记录查询继续按原授权核对。正在使用笔记的回复延迟展示，发送、重试、交付和最后提交均重验。主聊票据在原有回合元数据中只占一个摘要，不含笔记正文。角色认知与执行结果仍需分别核对。

## R29.9.4 绑定身份与游戏经历

[居民决策](../../lib/core/valley/valley_decision.dart)将主 App 的简短身份和[已采用性格](../../lib/core/personality/personality_catalog.dart)的目录描述并入第一条系统消息。仅用确认过的性格、相处方式与本次发起方式，保留山谷规则、角色名和工具回执。空选项或未知键回落自然表达，不照抄设置值。发送及返回均核对设置，变更后拒收迟到结果。普通私聊不额外规划。游戏内旧口吻停用，既往经历保留。

## R29.9.3 游戏专用第一通道

[决策服务](../../lib/core/valley/valley_decision.dart)沿用第一通道订阅与官方客户端，按 `valley_decision` 记收到的用量，[日费用分类](../../lib/core/diagnostics/daily_spend.dart)为 `valley`。游戏调用不经过正文、JEV 或工作模式。不再委托主聊 Agent 执行工具。普通聊天问起山谷仍走原有只读查询。订阅明确拒绝额度时可转官方，模糊失败不补发，不能按收到的回复数反推费用。见[主控方案](../LLM_VALLEY_PLAN.md#r2993-第一通道主控)。

## R29.9.2 第一通道游戏回合验证

[模拟测试](../../test/r2992_valley_decision_test.dart)使用第一通道客户端和分段工具参数，按任务与请求号核对用量。当轮仅测试请求和用量对齐。不要把居民的每次工具调用放进正文路由、私聊历史或主动消息队列。接入前看[双端接口建议](../LLM_VALLEY_PLAN.md#r2992-双端决策接口建议)。

## R29.9.1 山谷摘录与发送

[对话生成](../../lib/core/ai/durable_generation_runner.dart)遍历本轮所有已核实的山谷读取，避免跨游戏混问只验最后一个工具。携带摘录的请求由[一、二通道](../../lib/core/ai/deepseek_client.dart)及[第三通道](../../lib/core/ai/third_channel_client.dart)在每次实际发包前调用 `sourceCurrent`，包括重试、换服务与去掉可选工具后的重发。不要把跨应用读取放进流式片段轮询。

普通查询不提前展示、暂存或保留可日后确认的含摘录半截稿。收完回复和写入事务末尾再验，失效时不把原问题自动带到新档。事务内只查设备绑定文件和山谷提供器，禁止重入主库。服务错误可能回显原文，失败记录只用通用信息。核对[网络重试](../../test/r2991_source_retry_test.dart)及[迟到回复回滚](../../test/r2991_valley_read_guard_test.dart)。

## R29.7.16 对话结束与系统通知

只在已有后台整理请求中按需询问 `scene_closure`。重答或来源变化后，旧判断不能决定当前场景。详见[主动消息](AUTONOMY.md)。入聊后 Android 未读计数和通知各自容错。诊断中 `bridge_returned` 只表示调用返回，`scope_unavailable` 表示没有有效的通知回复范围，`setup_failed`、`bridge_failed`、`unread_failed` 分别指准备、桥接和未读计数异常。均不重新发起生成。

## R29.7.15 正文所见的事项与约定

[正文提示](../../lib/core/ai/prompt_builder.dart)只用本人输入提供事项线索，保留整句和上下文判断条件、结果与对象的空间。[关系摘要](../../lib/core/relationship/relationship_context.dart)按用户原话时间区分同一约定的更正和另一场活动，原话时间不能当履约时间。提取与撤回对照见 [关系测试](../../test/r13_relationship_test.dart)。

## R29.7.14 对话失效后的派生输入

[正文](../../lib/core/ai/prompt_builder.dart)与[同批判断](../../lib/core/ai/nsfw_context_router.dart)共用本轮拒读旧聊天的限定，不再从心情原因单独补查旧话，仍保留当前心情和近期对话。重置后立绘只用可核实的本轮配对。重答撤回旧观察与退役原回复同事务。回归见[拒读原文](../../test/original_recall_test.dart)、[立绘](LIVE2D.md)和[人格与心情](PERSONALITY.md)。

## 入口与职责

| 入口 | 用途 |
| --- | --- |
| [chat_controller.dart](../../lib/features/chat/chat_controller.dart) | 普通聊天生成与提交入口 |
| [prompt_builder.dart](../../lib/core/ai/prompt_builder.dart) | 组装人设、世界书、记忆与当前状态 |
| [first_channel_model.dart](../../lib/core/ai/first_channel_model.dart) | 第一通道模型及力度读取 |
| [final_reply_route.dart](../../lib/core/ai/final_reply_route.dart) | 正文通道路由 |
| [final_reply_failure_policy.dart](../../lib/core/ai/final_reply_failure_policy.dart) | 终止原因与失败分类 |
| [reference_library.dart](../../lib/core/reference/reference_library.dart) | 按启用、作用域、模式和概率选取规则 |

## 状态与边界

主聊重答保留旧答及其来源，最后一次提交同时替换旧影响。处理草稿要核对版本和当前尝试。流中出现显式错误时不能按结束标记发布正文，工具参数不完整不得执行。第一通道选择与实际响应接口分别记录。明确拒绝权限后仅恢复可安全重试的任务。

内部系统调用与正文调用有不同职责和费用边界。改提示词前查装配位置与调用者；字符裁剪不是准确 token 计数，模型输出额度也不是上下文总容量。length 或缺终止标记不能当成功正文。普通、沉浸、QQ、模型对谈分别核对；对谈不采用普通聊天的跨模型兜底。

普通聊天遇到换档或重生成，识图结果依赖当前租约与存档代次；配图任务和结果卡依赖本次回复修订；外语译文还须对应实际提交的正文、段落及目标语种。旧气泡撤下时保留相册已经收藏的原图。待确认草稿只在同一次等待确认期间接收翻译。回归入口见 [回复修订与写入归属](../../test/reply_revision_ownership_test.dart)。

## 小改动如何落点

文案改对应提示词来源；预算改动同时检查输入选片、游标推进、输出终止判定及重试。不要通过扩大每轮规划次数解决单一工具漏触发。第一通道统一力度与部分旧直接读取路径仍需专项核对，不能直接视为已修复。

## 回归入口

[r09_completed_reply](../../test/r09_completed_reply_test.dart) · [r09_chat](../../test/r09_chat_test.dart) · [r10_access](../../test/r10_access_test.dart) · [first_channel_generation_v594](../../test/first_channel_generation_v594_test.dart) · [r10_delivery](../../test/r10_delivery_test.dart)

- [model_routing_v042123_test.dart](../../test/model_routing_v042123_test.dart)
- [final_reply_failure_policy_test.dart](../../test/final_reply_failure_policy_test.dart)
- [json_completion_limits_test.dart](../../test/json_completion_limits_test.dart)
- [generation_cancellation_test.dart](../../test/generation_cancellation_test.dart)

上述为定位起点，不代表覆盖全部调用者。历史教训及证据见 [回归索引](REGRESSIONS.md)；执行方式见 [验证导航](VERIFICATION.md)。

人工/真机重点：多轮长资料尾部问题、停止/重生成、服务商截断与第三通道失败提示。


## 聊天挂件与切字（+454）

- [word_slice_bridge.dart](../../lib/features/chat/word_slice_bridge.dart)：聊天框顶部/气焰值中心/输入区边界的实际布局坐标，仅在WordSliceText正文边界内读取可见RenderEditable/RenderParagraph，按字素复制实际坐标，排除时间/图标/工具详情；不写入聊天数据，不调用AI。
- [WordSliceHost.kt](../../android/app/src/main/kotlin/com/aicompanion/localfirst/WordSliceHost.kt)：本地透明WebView；空闲只拥有挂件手势，游戏时拦截底层操作。沿用MainActivity窗口观察保持两套Live2D注视，不派发摸头事件。
- 源码：`app/tools/word_slice/template.html`与`assets.json`为已实测v6原型；`app/tools/build_word_slice.py`生成Android bundle。改游戏后重跑构建器及两套Node回归，不直接修改生成HTML。
- 挂点=聊天面板上边缘，横向=气焰值中心；下拉66逻辑像素切换。正式版无下拉常驻文字、音效开关、试听按钮。奖励3秒，50条五字横排，游戏音效总线增益为 0.975（+452 的 1.5 倍）。
- 后台/路由离开/键盘展开静默结束当前局并停止音效，显示真实聊天；下拉主动退出才播放退出音。不会自动恢复一局。渲染器退出/捕获超时/心跳丢失释放交互，避免透明层锁屏。复用 RoomDepthMotionBridge 传感器，挂点随聊天框，挂件响应屏幕平面重力并可整圈旋转及摆出画面，命中区跟随挂件中心。隐藏时解绑，独立于背景立体开关。未接悬浮窗、Agent工具、存档新字段。
- 开场和游戏中的字采用细描边，左上角 HUD 无文字阴影。炸弹飞出时轻转，沿划动方向受击弹飞，首次落地即结算，哭泣继续播，结算卡保留分数和再来一次。受击红字保留上浮与淡出并平滑放大，连切、受击提示和爱字连切提示使用纯色，爱意连切状态行显示标题和倒计时。
- 开场为有界分帧字形贴图预热及约 0.2 秒原位放大，准备期间原聊天可见，飞行复用贴图；原刀声仅起划及明显转向时播放。返回聊天时等路由位移动画结束后再配置原生挂点。
- 验证：`node app/tools/word_slice/test.cjs`、`node app/tools/test_word_slice_host.cjs`、`app/test/word_slice_bridge_test.dart`；真机重点：面板调高调低、Live2D跟随、游戏结束/再次下拉/系统返回、打开侧栏/设置、前后台及输入法。

第一组复查补充：手动重播缓存外语前，从当前存档重读已提交消息或待确认草稿的译文。旧气泡不能抢占新播放；识图取得租约后，准备阶段的失败也须释放。回归入口为 reply_revision_ownership_test.dart。

+456：四条操作提示出现四秒后独立清除；普通错误、第三通道和识图带关闭键的通知继续保留。

普通对话的历史消息保留原生角色，形态映射旁列每条发言的本地日期与时间。跨午夜的相对日以发言时为准，承诺以说话人原话为据。测试入口为 turn_recall_trace_test.dart。

跨引擎同步比较最近消息的修订和有序附件（含识图状态）；Android 聊天页面使用实际遮挡状态暂停景深与 Live2D。切字捕获超时作废旧回包，宿主或文档不可见时停止画帧。
