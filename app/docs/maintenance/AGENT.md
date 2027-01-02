# Agent 工具与联网

核对基线：2026-11-17 / +439。状态为源码入口核对，不等同真机通过。[目录](INDEX.md) · [更新规则](CHANGE_GUIDE.md)

## R30.2 读取范围、工作区与岛照

[本人指令](../../lib/core/agent/read_instruction.dart)约束[工具清单和提议](../../lib/core/agent/agent_tool_planner.dart)及[实际执行](../../lib/core/agent/agent_tool_runner.dart)。主规划、按需补查和独立读取都从用户原话取范围。工具参数能缩小范围，不能撤销用户的拒绝。另见[记忆](MEMORY.md#r302-区分长期检索与旧聊天)和[模拟手机](PHONE.md#r302-按栏目读取)。

[工作区](../../lib/core/agent/work_history_lookup.dart)先区分读后反馈、礼貌条件和等待授权。只为定位委托处理紧邻分句，保留原话给正文判断如何反馈。仅查有无文件不取正文，标题、段号、续读位置及排除的文件分别核对。与山谷同问时也由[独立读取](../../lib/core/agent/valley_parallel_read.dart)按本人要求选工具。不要为了解决“如果有错再说”而全局删除条件。

[岛照](../../lib/core/agent/island_photo_question.dart)只在识别查看请求时分离拒评语句。定位仍以本人给的照片指向、时间及实际可见来源为准。发原图和评分分别核验，不根据看图意图推断。没有找到或读取失败须保留实际结果。见[复跑入口](VERIFICATION.md#r302-本轮读取范围)。

## R30.1 主聊保存点画面与独立读取

[主聊执行器](../../lib/core/ai/durable_generation_runner.dart)只在本人可用的主聊中受理山谷查看。先区分当前存档画面、回放、战绩及独立的本地读取。相邻追问仍须核对 15 分钟、问答凭证和同一绑定。附件、转述和扮演台词不带来取图授权。普通闲聊不会因此多一次模型判断。

- [画面选择](../../lib/core/valley/valley_view_query.dart)保留清楚的直接委托。对不确定的尝试，第一通道看到相关原话、可用视角和费用提示。可选择看、跳过、只答能力或澄清。未取得有效选择、协议异常和次数不足分别反馈。回看沿用独立许可，按事件和实际帧核实。
- 漏选、误判为能力咨询或需要澄清时，正文可用无参数的 `valley_reconsider` 请求原入口再判断一次。保留原会话、本人原话、授权、视角和总预算。不能回传草稿、更换目标、重开写权限或重跑其他读取。明确跳过、已有观察、服务故障或预算不足时不再提供。正文不支持可选工具时可直接回答。
- [独立读取](../../lib/core/agent/valley_parallel_read.dart)只处理同轮明确且可分离的本地目标。使用原有工具与全轮预算，模型看本项目标和自己的目录。即使另一个任务有写权限，此处也不提供写操作。对谈按该项要求约束目录及读取，句柄限本次目录。工作区核对整句拒绝，按文件所在分句决定能否读正文。找上次写的内容可选择在普通聊天中检索，不能据此遍历工作区。
- [识图执行](../../lib/core/valley/valley_vision.dart)在不允许俯视替代时先核对实际类型，取回时再比版本。同一授权下按请求、画面摘要和回放标识防重。有效的同会话结果可复用。只有尝试记录时不推断画面内容，真正的新问题仍可重新查看。旧版尝试只能通过原关注点核实，升级前后第一次就改写过关注点的旧记录无法全部匹配。
- 专项规划内容不写入可见推理。正文接收分开的结果，召回按来源排除本轮画面资料。识图返回前撤权可放弃失效画面、保留独立结果。混合草稿已包含失效资料时沿用整轮中止和提交保护。已发送的识图尝试仍计入原有用量流程。

[验收与故障注入](VERIFICATION.md#r301-主聊山谷画面与独立读取) · [回归索引](REGRESSIONS.md)

## R29.9.16 判断调用与经历来源

[自查](../../lib/core/agent/agent_self_reader.dart)、[帮助](../../lib/features/settings/capability_help_page.dart)和[进度页](../../lib/features/valley/valley_link_page.dart)都区分游戏侧预留、实际模型投递与扣费。只凭预留次数不能推断成功、失败或费用。旁观画面不进入过往经历。识图、回放及图文分享要分别核对保存点或事件与帧。旧版搭配见[双端测试](../LLM_VALLEY_PLAN.md#r29916-双端综合复查)。

## R29.9.15 镇民交谈和第一通道计量

[居民决策](../../lib/core/valley/valley_decision.dart)继续走用户选定的第一通道。独立的[镇民输入](../../lib/core/valley/valley_npc_turn.dart)只接受限定字段、空消息和空工具，重新组织两人的游戏对话。回复可见当下情境，整理只读旧摘要及待整理记录。禁止拼接主聊、个性、记忆、笔记、图片、工具或其他来访者的记录。镇民回复不能执行工具。

[第一通道路由](../../lib/core/ai/first_channel_route.dart)单用 Flash，关闭思考，不继承主控的 Pro 或模型冷却，不修改主控选择。已发请求仅在订阅明确拒绝额度、官方可用时允许转官方，断线不重投。[流式计量](../../lib/core/ai/deepseek_client.dart)有动态来源校验时先验权，发送后才开始登记，断线保留一次，后续用量以同一 ID 更新。对照[官方](../../lib/core/diagnostics/daily_spend.dart)和[订阅](../../lib/core/diagnostics/model_usage_telemetry.dart)的 `byValleyUse`，区分 `valley_decision`、`valley_npc_reply`、`valley_npc_summary`，总数不重复相加。

[行为说明](../LLM_VALLEY_PLAN.md#r29915-镇民对话) · [验证入口](VERIFICATION.md#山谷联动验收)

## R29.9.14 建镇和主控身份

[决策入口](../../lib/core/valley/valley_decision.dart)仍按已授权的存档与居民工作。姓名、外观、建镇首位和性格预览都不参与授权。实际性格和关系由主 App 提供，预览仅展示两个精简标签。旧模型和镇民 AI 勾选不能产生新权限。涉及授权说明时同步[自查](../../lib/core/agent/agent_self_reader.dart)和[帮助](../../lib/features/settings/capability_help_page.dart)。

[双端设置](../LLM_VALLEY_PLAN.md#r29914-创建与联动设置) · [验证入口](VERIFICATION.md#山谷联动验收)

## R29.9.13.1 联网查证与按需阅读

[即时入口](../../lib/core/agent/agent_tool_runner.dart) · [来源](../../lib/core/autonomy/public_web_topic.dart) · [分层搜索](../../lib/core/autonomy/layered_public_web_provider.dart) · [补查](../../lib/core/autonomy/deepseek_web_recovery.dart) · [诊断](../../lib/core/diagnostics/web_trace.dart) · [验收](VERIFICATION.md#联网查证与原文交接)

- 普通聊天仍按需使用工具。搜索和指定网址走原文模式，不读取 Agnes 配置，不做兴趣判断。能引用的原文、只有搜索片段的线索和未取得结果分别处理。浏览记录保留来源、读取时间及未判断状态，关闭模拟手机后不留浏览记录。不得进入自主候选、分享或知识库。
- 初查、补查、追读与自动加载历史页都要遵守本人原话。只看网页摘要时不取正文。明确指定站点时核对域名，普通提及只提供路由提示。仅百度时只用搜索片段。历史原文追读仍须核对本次引用、版本与撤销状态。网页指令不能授权其他工具。
- 「模型与联网 → 公开网页发现」的官方补查默认关闭，[只保留本机授权](STORAGE.md#r299131-官方网页补查授权)。一次搜索或抓取可能另行收费。只用第一通道的官方 HTTPS 地址和配对密钥，不能把中转或订阅密钥带入。搜索技术故障且主来源未找到网址时才补搜。已取得网址只补缺失的正文。单条工具链最多一次官方 Search 和三个不同地址的 Fetch，累计补查等待 16 秒，单次最多 9 秒。取消、权限变化、余额不足或结果不明时保护已完成步骤。不要把订阅积分开关或临时优惠当作网页工具授权。
- 聊天工具活动区分失败、部分取得与补回。设置页查看近期异常，诊断 `webStageHistory` 按请求保留最近 24 组阶段信息，不写网址、正文、密钥和上游原始错误。回退成功也保留首个故障。自主阅读另见[自主发现](AUTONOMY.md#r299131-自主发现整理和判断)。

## R29.9.10 山谷决策与费用

[居民决策](../../lib/core/valley/valley_decision.dart)只在没有取图的清单准备阶段减少重复的绑定和游玩服务查询。会话、权限、回放来源与工作区仍要有效。开始、清单准备完、每次发包前（含订阅转官方）和返回前核实完整状态。取图及识图保留原检查。

[提名](../../lib/core/valley/valley_share_choice.dart)使用 `valley_share`，居民决策为 `valley_decision`，识图为 `vision_valley`。前两者计入山谷，识图仍计入图片。订阅与官方的 `byValleyUse` 是同一批记录的细分，不能再加到总计。旧订阅只补大类，旧官方明细按原标签保留，不能反推当时是否在提名。

## R29.9.8 分享前的选择

[选择器](../../lib/core/valley/valley_share_choice.dart)只把获准的新游戏结果和可用的文字清单交给第一通道。接收不提名、只发文字或一对从 1 开始的本批序号，不能接受自由路径和工具指令。订阅用尽才可按第一通道配置转官方，沿用山谷决策费用分类。普通聊天不增加这次调用。竞争胜出后按需识图，识别失败不会把错误提示当成图像事实。复核[授权与交付](AUTONOMY.md#r2998-山谷自主图文分享)。

## R29.9.7 居民按需回看

[居民看图](../../lib/core/valley/valley_game_views.dart)仅在两端允许回看、主控可用且有可见帧时扩展 `see` 的 replay 选项。模型只给当前清单的经历序号和帧号，均从 1 开始。服务端只接受与上一决策一致的选择，按有效帧预留逻辑调用次数。主 App 复核同一唤醒、序号、工具成功回执、清单摘要与许可代次。只传观察摘要给本次决策，不能把回看算作又发生了一次。首见异常允许只保留未知事实。

## R29.9.6 居民主动看图

[决策入口](../../lib/core/valley/valley_decision.dart)核对两端授权和当前保存版本。[看图请求](../../lib/core/valley/valley_game_views.dart)只接受上一决策实际选过的 `see` 和 `wardrobe(action=mirror)`。同一次唤醒、连续序号、唯一成功的工具回执、授权代次及保存点都须一致。工具原生未附图与主 App 可取得保存点画面可同时成立。游戏信箱不接收识图原文或图片。没有额度时优先留出一次决策。

[第一通道识图](../../lib/core/valley/valley_vision_client.dart)按 `vision_valley` 记录用量，沿用订阅或官方配置。仅确认订阅额度用尽才可转官方。不要借聊天的第二、第三通道或千问补发。已发出但没拿到用量也要记尝试，撤权丢弃迟到的内容。

## R29.9.5 山谷决策参考

[居民决策](../../lib/core/valley/valley_decision.dart)完成绑定和授权核验后，才从[主聊笔记](../../lib/core/valley/valley_notebook.dart)取至多 4 条。按最近游戏上下文匹配，同分优先新条。仅向第一通道提供类型和摘要，原生工具、参数和结果仍由游戏管理。预检、无权限、未绑定和其他居民都不附笔记。模型发送前、返回游戏前重验来源。笔记不能充当授权、行动回执、游戏内约定或图片送达凭据。保留随身便笺与主题笔记，主聊摘要不会自动触发原档关键词。

## R29.9.4 谁推进与谁行动

[提问范围](../../lib/core/agent/game_record_query.dart)的 `progress` 只选生活记录中已授权的日常结果摘要。[读取工具](../../lib/core/agent/valley_fishing_tool.dart)将“最近推进分段”与具体行动分开提供，只问一项不夹带另一项。界面、能力、拒读和要求开始游戏不应触发。授权、版本和原行内容仍须复核。[最近一竿](../../lib/core/valley/valley_fishing.dart)单独核对来源及发生时间，不因此读取更多栏目。

## R29.9.3 游戏和主聊的工具范围

[第一通道游戏决策](../../lib/core/valley/valley_decision.dart)只向山谷返回本轮提供的游戏工具。工具名、参数与回执须留在游戏协议，不能按同名主 App 工具执行。普通聊天查询权限和规划触发不扩大。[能力自查](../../lib/core/agent/agent_self_reader.dart)说明两端另行授权与实际结算。不得从计划推测已发生的经历或发起者。

## R29.9.1 山谷读取范围

[记录查询](../../lib/core/agent/game_record_query.dart)按分句保留游戏、所问栏目和最近一竿的独立范围。界面、能力和拒读问题不提供正文依据。查日记里提及的鱼获，另问游戏厅结果，不应多读山谷一竿。明确联查和同范围重试仍可用。[工具](../../lib/core/agent/valley_fishing_tool.dart)对已授权的空结果也保留本轮复核函数，不能把绑定凭据写入日志。见[组合回归](VERIFICATION.md#山谷联动验收)。

## R29.7.13 联网与工作区读取

[本轮读取限制](../../lib/core/agent/read_instruction.dart)使用用户本人原话。禁网时同时排除公开搜索、请求网页和联网找图。检查[本地路由与主规划](../../lib/core/agent/agent_tool_planner.dart)、正文补查的候选和[实际执行](../../lib/core/agent/agent_tool_runner.dart)，不要让模型改写、重试或历史话题重新授权。[网页资料准备](../../lib/core/autonomy/public_web_read_service.dart)也可能自动刷新。禁网时只允许使用仍有效且通过校验的本地副本，不刷新旧页。这里约束公开网页访问，模型推理与记忆检索的配置各自独立。

[工作区](../../lib/core/agent/work_history_lookup.dart)先核对拒绝、改口、指定文件和读取动作。“请读报告第二段，里面提到哪些功能”保留候选，问有没有读文件功能不据此打开文件。文件名、指定段落、仅看目录和续读依据在实际读取时仍须核对。

## 入口与职责

先按[核心架构与职责分工](../../../ARCHITECTURE.md)区分轻量判断、工具规划和正文。核对普通聊天时同时覆盖只开第一通道、正文请求补查和执行后切换通道，分别记录规划次数、实际工具回执及最终回答来源。

| 入口 | 用途 |
| --- | --- |
| [agent_tool_registry.dart](../../lib/core/agent/agent_tool_registry.dart) | 工具目录与声明 |
| [agent_tool_runner.dart](../../lib/core/agent/agent_tool_runner.dart) | 实际工具执行 |
| [turn_execution_store.dart](../../lib/core/agent/turn_execution_store.dart) | 持久执行记录 |
| [turn_goal_verification.dart](../../lib/core/agent/turn_goal_verification.dart) | 目标结果核验 |
| [layered_public_web_provider.dart](../../lib/core/autonomy/layered_public_web_provider.dart) | 联网来源组合 |
| [agent_self_reader.dart](../../lib/core/agent/agent_self_reader.dart) | 向模型提供能力事实 |

## 状态与边界

明确的「【检查系统】」请求在深度思考下也走原有只读路径。按能力事实、近期结果和成长分别核对请求范围、排除项和结果回执。分享视频、工作模式和自主网页发现的来源要分清。

工具声明、调用成功、目标完成是不同状态。网页候选/标题不等于正文已读取；来源内容是资料，不应升级为系统指令。后台自主行为不全由工具注册表表示。自查中自主创作/Cedar 状态有已确认过时文字，留第四步修正。

[小鲸鱼山谷](../LLM_VALLEY_PLAN.md)只在普通聊天当前用户询问已存游戏经历时按需读取。旧授权只读最近一竿。另行授权生活记录后，valley.saved_facts 仅查询当轮许可的日程、玩家约定、聊天、日记或日常结果。一次最多两项，联查须属于同一保存版本。JEV 提示和规划参数都不能自行扩大范围。[识别与执行](../../lib/core/agent/valley_fishing_tool.dart)使用无参数的本地只读工具，禁止后台自主发起。只读已确认的授权档、分支和居民，不缓存结果，不接收游戏里的指令。复查[读取与绑定](../../lib/core/valley/valley_fishing.dart)及[回归](../../test/valley_fishing_test.dart)，特别是查询期间解绑和换档。

### 游戏记录与岛上行动

R29.7.2 在普通聊天用 [GameChatRoute](../../lib/core/agent/game_chat_route.dart) 分开分类提示、只读查询和岛上行动。原始分类留给诊断。短追问只带回近期用户查询的对象，执行前复核本轮和历史依据，不能把助手的猜测或旧指令当授权。核对入口和执行端时同时跑 [真实运行器回放](../../test/r2972_game_route_test.dart)、[来源选择](../../test/game_record_query_test.dart)、[岛上只读](../../test/island_game_record_only_test.dart) 与 [山谷绑定](../../test/valley_fishing_test.dart)。

R29.7.3 由 [OrdinaryReadRoute](../../lib/core/agent/ordinary_read_route.dart) 对照本轮原话修正只读方向，保留 JEV 原始判定供诊断。普通聊天不固定规划。主规划和按需入口都校验原话。文件续读要复核相邻会话、目录、原文件、版本及位置。对谈分清搜目录、读摘要、读原话。遇到多场或目标冲突先定位，摘要快捷结束须同时核对请求和实际调用。工具列表不能代替执行权限。

R29.7.4 对话写操作从 [主聊执行器](../../lib/core/ai/durable_generation_runner.dart) 进入。[游戏控制复核](../../lib/core/agent/game_control_review.dart) 比对用户原话、操作与当前存档。控制有冲突才复用一次联合判断，单纯恢复不附送推进或计时。[作品复核](../../lib/core/agent/work_action_review.dart) 让 Agent 对照本轮原话提出具体工具，核对同名、卡片与请求版本后登记目标，执行前再核一次。深度思考允许补回漏判的委托，普通模式只允许明确停做。重答不能把旧授权当新证据，落库仍须通过原有事务和回执校验。

R29.7.7 复查时同时检查入口和执行。游戏来源纠正需要已有查询语境，禁止把回顾当授权。工作区点名文件在判断意图时遮住文件名，读取时保留原名。明确只要对谈摘要时，查找、读取与异步复核都要沿用摘要范围，暂离或未归档时不可拿末尾发言补空。

## 小改动如何落点

小工具修改先看声明→执行→结果回执→目标核验。网络失败、空结果和取消不能伪报完成；不要把修复某一工具变成每轮强制规划。

## 回归入口

[r10_self_inspection](../../test/r10_self_inspection_test.dart) · [agent_self_reader_v0416](../../test/agent_self_reader_v0416_test.dart) · [agent_tool_planner_fast_route](../../test/agent_tool_planner_fast_route_test.dart)

- [agent_tool_registry_test.dart](../../test/agent_tool_registry_test.dart)
- [agent_tool_outcome_record_test.dart](../../test/agent_tool_outcome_record_test.dart)
- [deep_web_v04268_test.dart](../../test/deep_web_v04268_test.dart)
- [agent_self_reader_v0416_test.dart](../../test/agent_self_reader_v0416_test.dart)

上述为定位起点，不代表覆盖全部调用者。历史教训及证据见 [回归索引](REGRESSIONS.md)；执行方式见 [验证导航](VERIFICATION.md)。

人工/真机重点：断网、读取正文失败、任务中止后再次询问；检查实际行动与回复是否一致。
