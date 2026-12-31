# Cedar 游戏厅与定时陪玩

核对基线：2026-12-15 / +586。状态为源码入口核对，不等同真机通过。[目录](INDEX.md) · [更新规则](CHANGE_GUIDE.md)

## R29.9.1 共玩队列

[分享策略](../../lib/core/mcp/cedar_live_share_policy.dart)分开处理预选与送达。当前共玩结果 B 可并入尚未发出的 A，预选核对所属会话和待发来源。拿到主动写入租约后才刷新，正文和投递再核对最新结算。若此时又有 C，不能让旧文把 C 标成已送达。旧单机排在前面时，冷却开关两种状态都要让当前受邀共玩得到考虑。旧局不因此获得豁免。

同一局仅保留最近 24 条事件。新队列项记录起始会话和来源，兼容旧档仍可核实的待发事件。不能用同名游戏换局后的结果覆盖旧条目。见[排队顺序和窗口滚动测试](../../test/r2982_cedar_feedback_test.dart)。

## R29.9 山谷询问与视觉边界

[记录查询](../../lib/core/agent/game_record_query.dart)中的 `unsupported` 仍适用。游戏内识图开关、生活记录、自主游玩、主动分享均未向主 App 开放图片。复合提问分别处理能查的文字和无法提供的画面，不要把游戏厅战绩、鱼缸岛照片或旧消息当山谷新图。详见[山谷联动方案](../LLM_VALLEY_PLAN.md)与[核验步骤](VERIFICATION.md)。

## R29.8.2 即时投递与受托回报

[游戏厅分享策略](../../lib/core/mcp/cedar_live_share_policy.dart)区分排队、结果责任和用户要求。已入即时队列或单机终局仍可能是她自主发起的进展。仅实际待送的指定时长任务、已批准且匹配当前会话和最近结果的共玩反馈走豁免。受限进展保留在队列里，不能堵住后面的点名结果。已提交的消息只补回执，不再占一次联系。继续保留原轮次、证据和终局交付检查，见[主动消息维护卡](AUTONOMY.md)。

## R29.7.18 选游建议和真实进展

[近期聊天](../../lib/core/mcp/cedar_conversation_context.dart)把 24 小时内最近 12 条中的有效依据按顺序交给原选游模型，保留原话、提及和排除。检查重置时间、来源及 QQ 发言归属。提过再撤回不应继续算近期推荐，也不会永久禁玩。明确暂停、疲劳、偏好、实际目录及游戏权限仍单独生效。

[奖柜回执](../../lib/core/mcp/cedar_arcade_receipt.dart)由游戏事件复用。明确没换到、已经持有、余额或次数不足、只读查询均不能凭通用工具成功增加游戏进展。实际消耗与尝试照记，定时任务和中断恢复也走同一判断。未知成功文案仍有误判可能，不能靠反复下单确认。联查[主动联系](AUTONOMY.md)与[成组验证](VERIFICATION.md)。

## R29.7.13 按游戏来源处理拒读

[游戏记录查询](../../lib/core/agent/game_record_query.dart)可能早于规划器运行。本地直达、来源排除、上轮话题和重试复用[拒绝读取判断](../../lib/core/agent/read_instruction.dart)。明确要求“别核对山谷最近一竿”时不得从预判或旧话题恢复该查询。明确另查游戏厅时保留独立入口，不能因山谷被排除就把其他游戏也关闭。用[模拟设备](../../test/valley_fishing_test.dart)、[记录查询](../../test/game_record_query_test.dart)和[主聊执行](../../test/r2972_game_route_test.dart)一起核对。

## 入口与职责

| 入口 | 用途 |
| --- | --- |
| [cedar_toy_activity.dart](../../lib/core/mcp/cedar_toy_activity.dart) | 活动调度 |
| [cedar_game_protocol.dart](../../lib/core/mcp/cedar_game_protocol.dart) | 通用协议 |
| [cedar_toy_autonomy_engine.dart](../../lib/core/mcp/cedar_toy_autonomy_engine.dart) | 自主游戏 |
| [cedar_timed_play_task.dart](../../lib/core/mcp/cedar_timed_play_task.dart) | 定时任务 |

## 状态与边界

读取观察与有副作用的操作顺序不同。游戏服务返回任务后，需追 Agent 接收、执行、核验与恢复，不只改某个游戏提示词。显式停止、等待对手、定时等待和失败是不同状态；自主游戏已接入，帮助和自查已同步条件与分享边界。

## 小改动如何落点

按通用协议定位，不为单个棋局堆特判。保留恢复时“不确定已执行”的处理与回执去重；用户恢复的 3 次/30 分钟设计见历史证据，勿凭旧候选覆盖。

## 记事本和自主游玩

- R26.7.2 在 [局内记录](../../lib/core/mcp/cedar_receipt_book.dart) 中按账号、恢复世代、游戏、会话、槽位和重开事件区分事实。可在游戏记事本里删除某一槽的记录，保留原始游戏进度。信息来自新回执，不从旧聊天、分享或历史事件回填。换账号、回档和完整指南变化后重新核实。
- [街机回执](../../lib/core/mcp/cedar_arcade_receipt.dart) 分开处理奖柜、持有清单、兑换结果、抽奖和余额。展示商品不代表拥有。只有明确持有的编号或明确拒绝后额度仍不足，才在一小时内提醒自主规划纠正。真金钱、下注筹码和 winnings 不能混算。持有记录和验证过的查询方法可参考七天，余额、参数问题与失败条件至多一小时。跨槽的过程分享资料要和规划使用同一份筛选结果。没有新增购买权限或自动重试写操作。
- [记忆整理](../../lib/core/memory/cedar_memory_scope.dart) 按当轮用户证据区分临时请求和长期偏好。单次建议可以记为一次安排，已有明确偏好、纠正和共同经历继续保留。验证入口为 `test/r2672_*_test.dart`、`test/cedar_game_arrangements_v042110_test.dart` 和 `test/r2671_cedar_repair_test.dart`。

- 活动窗与设置页共用 [游戏记事本](../../lib/features/cedar/game_notebook.dart)。展开时读取 [同一份本地数据](../../lib/core/mcp/cedar_game_arrangements.dart)，不通过模型生成展示文案。总数为生效条数。删除前确认，再对照展示时的存档身份与笔记快照。已删除条目保留删除标记，避免导入旧数据时误复活。
- 游戏厅通用偏好只接收有明确原话依据的选游习惯，不能给单次动作授权。具体游戏的安排、经验和印象仍按真实游戏、会话、存档槽和存档世代处理。判断依据见[笔记归属与旧记录核验](../../lib/core/mcp/cedar_notebook_scope.dart)。旧笔记按条审核。若原话、资格、配对或目标存档不符，保留原始资料并排除出规划。仅符合旧版本相邻回复重复排队特征、能重建双边证据的非操作类记录可重新绑定。不得放松正常读取时的校验。
- [单人游戏选择](../../lib/core/mcp/cedar_solo_choice.dart)复用原来的规划请求，从近期真实成功动作汇总玩法，独立于笔记。普通单人游戏在有结算依据时可继续、尝试其他玩法、暂缓或回目录。选择本机暂离时不发送退出或重开。尚需操作的牌局、多人、解谜、用户指定的计时、远端续步和未明确的写入不能被自主换游戏打断。保留原有次数、时间、疲劳和防沉迷检查。

## 回归入口

- R26.7.1 区分游戏进度与传输权限。街机的单条余额、奖柜和持有清单查询不计游玩，同一槽位一小时内无进展时避免重复。首次访问仍可能产生平台写入。旧事件按原指令解释，保留未决写保护。成功查询核销对应临时建议，过期或没有时间依据的建议不进规划。长期记忆整理和游戏笔记扩展另排。
- 目录维护和聊天列目录按日刷新玩家参数说明。明确指令失效可限次重查当前指南，原局保留。三次明确拒绝后仅在上次实际动作已结算且满足原单人安全条件时允许暂离。核对[同日重查](../../test/cedar_guide_revision_test.dart)、[局内纠错](../../test/r2671_cedar_repair_test.dart)、[临时建议](../../test/cedar_rule_corrections_v042201_test.dart)和[协议更新](../../test/autonomy_game_repair_v042127_test.dart)。

- [旧记录、通用偏好和删除](../../test/cedar_notebook_v586_test.dart)
- [窄屏展示、归档和删除确认](../../test/cedar_notebook_window_v586_test.dart)
- [单人暂离和重选](../../test/cedar_solo_choice_v042342_test.dart)

- [cedar_end_to_end_state_machine_v04182_test.dart](../../test/cedar_end_to_end_state_machine_v04182_test.dart)
- [cedar_request_recovery_v042129_test.dart](../../test/cedar_request_recovery_v042129_test.dart)
- [cedar_control_commit_v042151_test.dart](../../test/cedar_control_commit_v042151_test.dart)
- [cedar_timed_recovery_v04261_test.dart](../../test/cedar_timed_recovery_v04261_test.dart)

上述为定位起点，不代表覆盖全部调用者。历史教训及证据见 [回归索引](REGRESSIONS.md)；执行方式见 [验证导航](VERIFICATION.md)。

人工/真机重点：用户先手、换游戏、等待恢复、停止后不重启与长时游玩。

## +445 游戏规则纠正

- [cedar_game_correction.dart](../../lib/core/mcp/cedar_game_correction.dart) 识别明确纠正，复用 `CedarGameSession.ruleCorrections` JSON；不新建数据库、不改分享记忆、不新增模型调用。每游戏最多6条，每条500字符，超长不截断后硬存。属于轻量规则识别，问句/假设/转述等保守跳过，不保证所有自然语言都能识别。
- 明确单一目录游戏优先，否则仅允许无目录歧义时绑定活动游戏；未知游戏/未有会话时不回退到其他游戏。重复文本更新来源，后来的明确更正按顺序核对旧说法；无自动语义合并。可用“撤回游戏规则纠正”或“撤回街机厅的规则纠正”清空对应游戏的纠正，短期玩法建议保留。
- `promptContext(includeRuleCorrections:true)` 仅用于用户游戏对话/游戏执行规划。默认关闭，分享、房间表达不新增该输入。来源为用户消息ID和时间，只记录用户纠正过；当前指南/最新工具状态核对优先，不把用户推断升级成平台事实或权限。
- 沿用现有最多8个游戏会话的保留策略，纠正随会话保存/导出/恢复，指南刷新不会抹除；不承诺被淘汰会话仍永久保留。继续使用 source fence 与三方合并，恢复存档后旧提交不得覆盖。
- 回归：[cedar_rule_corrections_v042201_test.dart](../../test/cedar_rule_corrections_v042201_test.dart)。CI及真机状态查唯一总账本批记录；真机观察纠正后继续游戏、切换与重启，不以分享正文作为此批记忆输入的验证。

+456：写入后缺少可验证回执按待核对处理；忙时同游戏没有队列项，跨游戏仅记录切换目标。
