# 主动消息、欲望与感知

核对基线：2026-11-17 / +439。状态为源码入口核对，不等同真机通过。[目录](INDEX.md) · [更新规则](CHANGE_GUIDE.md)

## R29.9.16 暂停与分享时效

- [自主游玩](../../lib/core/valley/valley_play.dart)按绑定代次和独立许可复核。设置页先记住确认对象。写临时文件后、发布前后再核验，后台清理停止标记前再次核对原值。主 App 暂停后，普通行走与刚完成决策都要认本次最终存档。同分钟换档不能续原任务。已排动作仅在原凭据齐全时可结算，不能补发模型请求。
- [分享候选](../../lib/core/valley/valley_sharing.dart)和[图文写入](../../lib/core/valley/valley_share_media.dart)最终都核对原保存、钓鱼发生时的保存时间、最早涉及的日常和回放时效。旧版缺逐条时间时保留原保守起点。跨过 24 小时后不要送出或改成新经历，按需读取历史不受影响。[临界测试](../../test/r29910_valley_freshness_test.dart) · [双端验收](VERIFICATION.md#山谷联动验收)

## R29.9.15 正式交谈与暂停

手动和自主推进都要核对居民与镇民授权。由小鲸鱼决定是否开口，不新增主动搭话任务。镇民回复和可选整理与主控共用当前任务的调用余量，待交付的画面优先。三轮上限不限制主控总请求数。自主还要检查原任务、授权和日额度。单项撤权仅在明确未发送、原游戏授权有效时继续本地交谈。主控中断或回执不明时停止核对。

在同一游戏分钟交谈后暂停，限本次保存核对原检查点、任务分段、进度、调用数与授权，无待确认请求才可接续。恢复保留已用次数与游戏日，不能把手动接管或换档当作同一次暂停。[复现与验收](VERIFICATION.md#山谷联动验收)

## R29.9.14 分开核对自主、后台和分享

新镇暂停进入。手动后台、自主额度、居民决策和分享由各自的操作决定。旧在线档先停用旧设置再核对自主。山谷仅提示可提供的分享来源，实际绑定、[分享范围](../../lib/core/valley/valley_sharing.dart)和[配图许可](../../lib/core/valley/valley_share_pictures.dart)由主 App 核对。打开页面、读性格或切回前台都不触发游玩、分享、重发或重新授权。

[双端设置](../LLM_VALLEY_PLAN.md#r29914-创建与联动设置) · [验证入口](VERIFICATION.md#山谷联动验收)

## R29.9.13.1 自主发现整理和判断

[自主发现](../../lib/core/autonomy/public_web_discovery_engine.dart)、[历史页刷新](../../lib/core/autonomy/public_web_read_service.dart)和[分享前复读](../../lib/core/autonomy/public_web_share_coordinator.dart)保留各自的授权、版本和预算。Agnes 默认模型为 `agnes-3.0-flash`。已保存的旧模型无法区分手选和历史默认时只提示核对，保留地址和密钥。刷新发送原公开主题，不把本轮私聊当作整理题目。

[第一通道](../../lib/core/autonomy/public_web_first_channel.dart)只接手有原文但未完成整理的页面。每批整理最多 8 次逻辑请求、45 秒，使用现行第一通道服务配置。仅当全部段落整理成功才接受该页。[兴趣判断](../../lib/core/autonomy/public_web_deepseek_appraiser.dart)保留有效拒绝与已返回的判断，技术失败不归因为不感兴趣。未确认的付费结果不能按先前的提取错误自动重发。QQ 保持自己的权限和片段路径。[验收入口](VERIFICATION.md#联网查证与原文交接)

## R29.9.13 旁观、接管与续玩

[操作和边界](../LLM_VALLEY_PLAN.md#r29913-旁观与后台续玩) · [验证入口](VERIFICATION.md#山谷联动验收)

- 主 App 从 `autonomous_play.dart`、`valley_play.dart` 和 `valley_link_page.dart` 核对请求。派发前核对发起条件，派发后继续核对授权与绑定。离开控制页不能撤销已受理的游玩。暂停请求与已经停稳分开处理。
- 山谷从 `Background.java / Life.java / PlayService.java / PlayGate.java` 核对手动后台偏好、通知与自主服务。从 `engine.mjs / web.ts / town-session.ts` 核对观察、保存、暂停和接管。当前会话才能操作。旧页面、换档和覆盖已有新版本的快存必须拒绝。正常快存、临时断联和另一个写入方更新存档需分开判断。
- `auto-day.ts / auto-play.ts` 只接续已确认的持久化进度。核对 `fishing-link.ts` 保存片段和当前授权。首次实际推进计一次，原任务续玩保留已用次数。忙碌或再次预检中断不清除未改变的证据。时间推进或出现新调用后旧证据作废。`play-segments.ts` 保留手动和自主的分段来源。不要依赖页面可见性判断谁在玩。

## R29.9.12 山谷暂停与恢复

[操作和边界](../LLM_VALLEY_PLAN.md#r29912-手动暂停与异常恢复) · [验证入口](VERIFICATION.md#山谷联动验收)

- 主 App 在 `valley_decision.dart` 补充失败回执。先拿唯一请求记录，潜在计费前才可证明未发。视觉请求也计入。完整无效结果和未确认结果分开，保留旧端兼容。不得凭断流、取消、重复请求、旧版错误码或只看到发送前检查推断无费用。
- 山谷从 `web.ts` 的 `manualPause / advanceWorldStep / saveCheckpoint` 进入 `valley-decisions.ts`。暂停只管当前推进。先完成当前步骤，普通和社交回合均停在下一次调用前，保存后交还用户。自主任务回复失败时也保留手动暂停，不能变成超时自动续跑。只在活动步骤之间对短暂心跳中断尝试一次同任务预检。自主任务结束会在桥接关闭后再次检查本任务最后一次发布的存档版本，不能按同名存档或同一分钟直接覆盖。
- 查 `valley_decision` 的 `pause / reconnect / accepted / queued / settled / save / guard`。入队不能用作真实经历。结果未知继续沿用设备本机保护。仅本机打开当前绑定存档并核对后可确认这一笔，确认不会直接续跑。通知栏只收固定状态，不含凭据和回复内容。

## R29.9.11 山谷决策连接

先看[连接规则](../LLM_VALLEY_PLAN.md#r29911-决策连接与诊断)及[双端验收](VERIFICATION.md#山谷联动验收)。主 App 的 `ValleyDecisionChannel` 只公布可用端点，`ValleyDecisionService` 按对象身份固定执行方，`ValleyDecisionPolicy` 控制选择、心跳时限及诊断字段。后台已就绪时，切回主页面不应触发取消。相同角色的新引擎也不能接管旧请求。山谷侧依次看 `DecisionLink.java`、`valley-decisions.ts` 和 `web.ts`。

主 App 的 `cancel` 是发出取消，`cancel_receipt / dart_cancel` 仅确认 Dart 已取消本地请求，不推断上游扣费。

主 App 的 `send_ready` 只表示最后一次发送前检查通过，流结束和回传也不能证明游戏采纳、结算或存档。查 `valley_decision` 的 `epochFp / taskFp / requestFp` 及剩余时限，两端以原标识的 UTF-8 SHA-256 前 12 位十六进制对齐。诊断缺失不影响授权、扣费保护或执行。不得复用诊断标识做授权或重试。

## R29.9.10 结算时效

[分享候选](../../lib/core/valley/valley_sharing.dart)先核对档案、保存版本与进度，再按每条个人结果的时间筛选。游戏时间过了上次处理位置，且现实时间未满 24 小时才可参选。0、未来时刻和公共汇总不能作为新个人结果。候选复验和事务入库前还要核对时间与投影。既有钓鱼、图片和夜间机制各自生效。旧端限制见[兼容表](../LLM_VALLEY_PLAN.md#r29910-同档保存与分享依据)。

同档快速保存和多日清晨保存由山谷端 `saveProgress` 接续。单日晨停、接管、授权变更、失联或未知回执单独验证。明确未写出的超大请求不预留，已发出的请求不因存档变化而解锁。

## 山谷主控与主动分享的衔接

下文 R29.8.1 和 R29.8.2 说明自主开局和文字分享基础。参见[山谷方案](../LLM_VALLEY_PLAN.md#统一主控与游戏经历)及[验收入口](VERIFICATION.md#山谷联动验收)。已交付的 +637 由第一通道选择是否去山谷。开发分支还负责绑定居民的逐回合决策、按需识图和独立授权的回放配图。

- 分开核对谁发起推进、哪位居民行动、真实结算与用户收到的消息。手动推进也可留下获准查询与分享的角色经历，不占她的自主游玩额度，不产生主 App 自主游玩的满足或疲劳反馈。主控服务离线时暂停，关闭页面不等于离线。
- [图文分享目标](../LLM_VALLEY_PLAN.md#视觉与分享的目标)沿用夜间休眠和三款游戏的共同节奏。取图、识图、决定保留与实际发送分别处理。看过可以不发，未轮到不可当作拒发。提名和看图不计送达，不为配图另开一次主动联系。

## R29.9.8 山谷自主图文分享

- [主动引擎](../../lib/core/desire/proactive_engine.dart)沿用现有白天、忙碌、疲劳、未回复与三游戏节奏判断。新回放也能单独提供候选，不要求同一保存点必须有钓鱼或收获。以现有山谷候选参加竞争，不新开推送入口。夜间不推进分享位置。
- [配图提名](../../lib/core/valley/valley_share_pictures.dart)只在明确开启后读取清单。首通道按清单选择，一次至多一张。未胜出不处理为放弃。选择失败只记录短暂重试时间，明示不说和正文 WAIT 在核实来源后推进位置。识图、候选、选中、入聊和通知分开处理。
- [投递](../../lib/core/valley/valley_share_media.dart)核对同一图、选中来源与起床时间。用户插话、授权变化、跨日、文件不符或消息已存在时停止。只有实际图文入库后才记聊天提交。无主动绘图替代或事后另起消息补发。见[复跑](VERIFICATION.md#山谷联动验收)。

## R29.9.4 接管前的部分进度

[进度解析](../../lib/core/valley/valley_play.dart)限定接管凭据为已关闭且禁止续玩的 `failed / player_saved`，须有原任务和有效正分钟。普通失败与仅看见玩家前台均不结算。山谷先核对自主段和保存结果，手动继续不改原分钟数。[反馈](../../lib/core/desire/autonomous_play.dart)仍按首次有效任务去重，已经因暂停反馈过就不再加一次。主动分享只取已授权的本人结果，概要行不能单独触发。

## R29.9.3 绑定居民主控

[是否去玩](../../lib/core/desire/autonomous_play.dart)、[自主开局许可](../../lib/core/valley/valley_play.dart)与[游戏回合](../../lib/core/valley/valley_decision.dart)按顺序分别核对。手动只经过决策许可，不能借此生成自主发起或主动聊天。自主还需同一任务处于启动或运行中。状态未知、前台接管和旧任务均不接单。页面关闭后只有已就绪的后台执行方可继续。切换执行方允许暂停，禁止两端各自代玩。

## R29.9.2 自主进度与决策分开核对

[模拟回合](../LLM_VALLEY_PLAN.md#r2992-双端决策接口建议)只替换居民本轮的模型。手动开局没有自主任务回执。自主第一次推进才占日，切勿按请求数、工具数或恢复次数计算。用户接管会终止旧任务，已有实际进度仍可能显示失败。[进度解析](../../lib/core/valley/valley_play.dart)保留失败任务的分钟数，当时仅在任务已完成或已暂停且有实际进展时标记为可反馈，[反馈](../../lib/core/desire/autonomous_play.dart)按任务去重。不能把所有失败都当成玩过。后续增加的接管例外见上文，夜间规则照旧。

## R29.9.1 复核时点

山谷提名后仍可能撤权或切换存档。本机条件与模型实际发包前的山谷复验分开，不能让一次本机检查授权下一次重试。明确等待和真正投递前继续核对来源。投递事务内 [stageDelivery](../../lib/core/valley/valley_sharing.dart) 重验原档，失败不推进分享位置。游戏厅[队列预选和合并](CEDAR.md#r2991-共玩队列)只影响对应的共玩反馈，不改变日常间隔、夜间保护或自主游玩规则。

## R29.8.2 游戏主动分享

- [共同节奏](../../lib/core/desire/game_share_pace.dart)用已有发送记录与消息头按消息 ID 去重。游戏厅常规和即时进展、鱼缸岛独立消息与山谷消息，在提名前和聊天事务内都检查。安静、自然、频繁分别至少间隔 30、15、8 分钟，两小时内最多三条。当前对话最近八条里，用户上次发言后已主动联系两次就暂缓。用户回复能解除未回保护，不能清空时间窗。保留来源自己的额度，岛侧独立投递不额外写通用历史。补图属于另一次联系，仍不重复占同岛日额。
- [排序](../../lib/core/desire/proactive_selection_policy.dart)对已提名的来源分别评分。接近时的抽选只保留得分最高的游戏分享，避免来源变多就获得更多抽选机会。没有每日保底。保留不说、休息与其他行动。即时游戏厅进展已经过游戏决策，送达前仍需查节奏，只有经核实的点名结果和共玩现场可豁免。
- [山谷来源](../../lib/core/valley/valley_sharing.dart)由用户在本机另行授权。只读新存档，提名不把正文存入通用念头。按 valley_share 查 nominated、selected、model_wait、sent 与中断原因。正文明确等待或消息提交后才推进处理位置，提名失败和生成中断不冒充拒绝。投递前暂存无正文的编号和进度，重启按已提交消息恢复。详见[山谷联动](../LLM_VALLEY_PLAN.md)。

## R29.8.1 山谷自主游玩

[统一游玩选择](../../lib/core/desire/autonomous_play.dart)由 ProactiveEngine 发起。山谷可用时游戏厅与山谷共享一个候选，意愿胜出才由第一通道选已提供的去处或休息。单机游戏不强求轮换。沿用游戏厅写租约，检查正在执行、待处理记录、连续任务和用户接管。鱼缸岛不扣这份精力。已确认有进度的暂停或完成回执按任务只反馈一次，恢复跨设备状态不会恢复设备许可。

[控制与回执](../../lib/core/valley/valley_play.dart)要求本机标识、当前存档及游戏端额外许可。读取、绑定和启用不推进游戏。关闭时原生断开持有的游玩连接，在未确认停止前不启动另一局。暂停与当天续玩使用原任务。日上限由山谷独立维护，首次推进按北京时间计日，和模型费用分开。详见[联动方案](../LLM_VALLEY_PLAN.md)。

## R29.7.19 近期线索与自由探索

[选题入口](../../lib/core/autonomy/public_web_discovery_engine.dart)本地读取她已有的兴趣、可读偏好和近七天最近 32 条中的本人原话。近期聊天还要核对来源、上下文重置和引用归属。重置不删除已保存的有效偏好。称呼、否定或只提到某主题不应单独给它加分。分句线索可能漏掉隐晦表达，没有额外模型调用，向搜索提供固定目录主题。

[候选排序](../../lib/core/autonomy/recent_web_topics.dart)仍每五个六小时时段留一个开放时段，起点按开放时段自身的序号推进。核对十个领域均能排到首位，保留其他时段的兴趣权重及近期扣分。没有平均分配搜索次数的要求，也不强制换喜好。

## R29.7.18 游戏尝试与私聊联系

[主动引擎](../../lib/core/desire/proactive_engine.dart)保留选游意图和结果，近期记录投影读取已有 reason_tag。[分享冷却](../../lib/core/desire/proactive_selection_policy.dart)依据是否联系过用户。目录无可玩项、选择无效、仅在本机玩或查询都可能留下尝试，未发消息不应压低其他分享机会。继续计算投入、疲劳和重试限制。猜谜求助写入私聊、已送达、发送结果不确定以及无法区分的旧记录仍保守防重。不要由一次本机游戏推断已打扰用户，也不要由发送失败反推游戏未执行。

## R29.7.17 分享 QQ 见闻给本人

[领取和候选筛选](../../lib/integrations/qq_private/qq_share_store.dart)共用冷却检查。[当前 QQ 领取](../../lib/core/database/qq_share_contract.dart)在调用发送前遇到技术失败，记 generation_failed，其他见闻退避一分钟。明确 WAIT 记 skipped，发送前检查发现已失效按 interrupted 处理。原条目均不改道重发。已发、部分发送、归档未决、送达不明、权限失败与无法判断发送阶段的旧 failed 保留六小时保护。App 未发领取仍按 R29.7.16 处理。见[分享回放](../../test/qq_media_share_v042137_test.dart)。

## R29.7.16 主动消息、沉默与送达

- [防打扰](../../lib/core/desire/proactive_scene_continuity_policy.dart)保留最近普通对话 10 分钟的安静窗口。双方有休息线索才读取同一对话已完成的整理结果，核对来源和修订。没有可靠判断时按双方对白末尾明确道别处理。长保护从回复时起算，最多 90 分钟。新用户发言按新场景处理。独立夜间保护不变。
- [排序](../../lib/core/desire/proactive_selection_policy.dart)在全部候选中查原分最高项，休息领先或同分仍受保护。作品和 QQ 见闻区分来源，保留同意图、总体节奏和原多样性分组。重复提示只描述最终入选的同类意图。R29.7.11 仍要求主题和时间证据，核验后才知道确切来源的网页在同一提交中补记最终意图与主题哈希。
- [起草和送达](../../lib/core/desire/proactive_engine.dart)区分无候选、明确 WAIT、无可见输出、断流与被抢占。纯表情要有本轮可用候选和实际素材。私聊、额度和行为完成同事务，未读计数和通知另报。通知桥正常返回只表示调用完成。查看 [通知与生成诊断](../../lib/core/diagnostics/proactive_policy_telemetry.dart) 的 notification、delivery、generation。
- [首次回来](../../lib/core/desire/proactive_rhythm_engine.dart)只记时延。当前一组主动消息由[原有整理请求](../../lib/core/ai/memory_extractor.dart)判定回应归属，跨消息需编号和本人引文。无匹配时不逐条消耗更早的问题。见[验证导航](VERIFICATION.md)。

## R29.7.15 停催与完成

[今日原话候选](../../lib/core/memory/original_policy.dart)按明确对象和日期处理停催，未取也能停催。候选变化不结清事项、不删除历史、不改系统日程。[追问核验](../../lib/core/ai/memory_extractor.dart)复用既有提案，口语短答仍需真实前问、唯一对象与结果依据。反悔、转述、问句或不可靠引文不结清。对照 [日期](../../test/r12_date_test.dart)和[追问](../../test/r14_feedback_test.dart)。

## R29.7.14 环境感知与送达

[感知采样](../../lib/core/perception/perception_engine.dart)和[当前观察](../../lib/core/perception/current_device_context_refresher.dart)共用同一段开启期。[设置写入](../../lib/core/database/app_database.dart)在真正切换时换期，结束旧 Android 观察的时效，清掉上期摘要去重值。保留采样间隔、历史快照与独立来源。开关关闭或没有本期有效采样时，心跳用原中性值，不向正文断言用户空闲。开启但未到再采样时间时，15 分钟内的本期快照仍可用。请求和提交沿用同一开启期，关后立刻重开也会使旧任务失效。

[岛上经历](../FISHBOWL_TOWN_PLAN.md)的忙碌与疲劳用于提名。送入 App 时复核跨日、每日起床时间、沉浸页和新用户消息，不使用普通主动额度。[兴趣诊断](../../lib/core/database/app_database.dart)的 `topicSelectionEnabled` 仅对应常规兴趣消费。`recentWebInterestAllowedBySetting` 单列近期路线受公开网页总开关允许与否，不表示已选中、搜索或分享，也不更改兴趣证据。

回归用[感知](../../test/r23_awareness_test.dart)、[主动请求](../../test/proactive_source_fence_g3_test.dart)、[岛侧送达](../../test/island_share_quality_v595_test.dart)。

## 入口与职责

| 入口 | 用途 |
| --- | --- |
| [desire_engine.dart](../../lib/core/desire/desire_engine.dart) | 欲望状态 |
| [desire_core_policy.dart](../../lib/core/desire/desire_core_policy.dart) | 驱动与策略 |
| [perception_engine.dart](../../lib/core/perception/perception_engine.dart) | 感知事件入口 |
| [phone_activity_evidence.dart](../../lib/core/presence/phone_activity_evidence.dart) | 手机活动证据 |
| [daily_continuity_engine.dart](../../lib/core/continuity/daily_continuity_engine.dart) | 日常连续性 |
| [grounding_engine.dart](../../lib/core/grounding/grounding_engine.dart) | 现实状态依据 |
| [proactive_engine.dart](../../lib/core/desire/proactive_engine.dart) | 主动候选及后台创作调度入口 |
| [island_stories.dart](../../lib/core/fishbowl/island_stories.dart) | 岛侧去重、提名、意愿和独立投递 |
| [proactive_selection_policy.dart](../../lib/core/desire/proactive_selection_policy.dart) | 同类反馈、来源、行为冷却及候选排序 |

## 状态与边界

驱动、Thought、Intent、Outcome 与实际发送须分开看。手机活动是证据，不能把长期闲置累计直接当作刚拿起手机的强刺激。普通主动额度、夜间约束、游戏分享各有规则。历史欲望备份不能替代当前策略。

白天近况核对近 4 小时最多 6 条合格用户原话，超过 1 小时的原话只作历史。[话题证据读取](../../lib/core/desire/proactive_topic_evidence.dart) 在三通道共同上下文组装前核对所选话题的真实更新时间。本地向量只提名候选，按对象、角色及关系验证。没证据时状态标为最后已知。游戏、公开网页、夜间和独立 QQ 分享沿用自己的资料。

## 小改动如何落点

调整频率先查资格、冷却、配额、去重及当前上下文，避免只改一个概率。新的感知字段需检查来源时间及是否意外触发新想法。

鱼缸岛先看用户是否忙碌、夜间与起床时间、疲劳，以及最近 8 条中用户上次发言后是否已有两条主动消息。近 6 小时最多四件经历合为一个候选。按 shareCandidate、shareSelected、shareSkipped / shareNotRich、shareSent 分辨提名、胜出、不说与写入私聊。提名不能证明实际送达。岛侧独立投递不写通用反馈与行为表，核对同一经历须查岛侧记录。

对游戏主动分享候选，若已完成的游戏厅、山谷或网页分享与连续 social_share 反馈的非空主题哈希相同，且发送时间落在该行为的起止区间，则同类连续扣分与该条意图冷却取较重的一项。不能按反馈和行为行号配对。记录缺失、其他行为、同源与同主题冷却照旧。游戏厅即时投递仍独立，不能用它的指定分来比较胜率。

## 回归入口

- [desire_core_policy_v031_test.dart](../../test/desire_core_policy_v031_test.dart)
- [perception_snapshot_test.dart](../../test/perception_snapshot_test.dart)
- [proactive_topic_evidence_test.dart](../../test/proactive_topic_evidence_test.dart)
- [proactive_final_reply_retry_test.dart](../../test/proactive_final_reply_retry_test.dart)
- [鱼缸岛参选与意愿回放](../../test/island_share_quality_v595_test.dart) · [投递与计数](../../test/fishbowl_sharing_v588_test.dart) · [通用排序](../../test/proactive_selection_policy_v0403_test.dart)

上述为定位起点，不代表覆盖全部调用者。历史教训及证据见 [回归索引](REGRESSIONS.md)；执行方式见 [验证导航](VERIFICATION.md)。

人工/真机重点：闲置后拿起手机、夜间与跨日、已下班场景，以及失败重试是否重复发送。

愿望评审按来源指纹去重。仅审查已有愿望的结果不能消耗同份材料在下次允许生成时的机会。曾允许提案且材料相同则跳过。活跃上限 4 个，不设共同愿望配额。

### +610 的追问回复

- “什么时候能做完”不结题，“没取消”不取消，“别再提醒”只停止对应追问。明确的简短答复须有实际发出的、能对应具体事项的上一问。普通回应和转移话题均不取消已有提醒。
- `MemoryExtractor` 和 `AppDatabase.applyProactiveThreadOutcomeOnce` 处理证据与目标，不能再按相同话题批改其他事实、念头或事项。回归见 `proactive_outcome_v610_test.dart`。
