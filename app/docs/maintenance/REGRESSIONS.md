# 回归经验与证据入口

这是从现有记录和测试提炼的防回归索引，不是三个月全部历史问题的穷尽清单。原始过程、失败尝试和真实验证范围仍保留在唯一总账及历史专题。只有找到证据才登记为历史问题；设计提醒不冒充已复现漏洞。

| 领域 | 已有问题/容易回归的边界 | 修改时核对 | 证据 |
| --- | --- | --- | --- |
| 山谷主聊与混合读取 | 问能不能看到可能丢掉真实委托，陈述或撤回后却取图。整句“原话”及“看看”还会扩大另一项的读取范围 | 分开测候选、跳过、用户改口、实际视角、按帧防重和撤权。对谈摘要与另一房间原话交换次序，查工作区文件是否存在时确认正文未进入请求 | [主聊测试](../../test/r301_mixed_read_test.dart) · [用例导航](VERIFICATION.md#r301-主聊山谷画面与独立读取) |
| 官方网页补查 | 旧设置可能导致新机意外获准付费或回档撤销本机选择 | 用开启、关闭和缺键存档交叉测试，验证本机状态和导出字段 | [本机授权](STORAGE.md#r299131-官方网页补查授权) · [复现](../ledger/AI_Companion_总账_v4.md#实施与验证记录-r299131) |
| 联网查证 | 已提取两页但整理失败会丢失原文，长页首批可能漏中段例外 | 分开查线索、正文、整理、判断与正文请求。补查只补缺项，主动拒绝不重判 | [验收](VERIFICATION.md#联网查证与原文交接) · [原始记录](../ledger/AI_Companion_总账_v4.md#r299131-联网可靠性与按需阅读) |
| 山谷授权与过期分享 | 弹窗期间重绑会沿用旧确认，授权写入中断后仍生效，最后核对时跨过 24 小时仍可分享 | 测同人重绑、换人、换分支、许可写入失效与新许可接替，分别在到期前 1 毫秒和到期时核对请求与落库 | [复现](../ledger/AI_Companion_总账_v4.md#r29916-双端综合复查) · [验收](VERIFICATION.md#山谷联动验收) |
| 山谷暂停与旧档 | 走动暂停漏存版本，后台保存过早确认，载入未开局时旧勾选会写回，APK 检查误把档内勾选当成运行许可 | 同分钟改档和已有队列分别试，保存后立即绑定，旧三模式停用后重启重导，旧模型地址要求零调用 | [复现](../ledger/AI_Companion_总账_v4.md#r29916-双端综合复查) · [双端矩阵](../LLM_VALLEY_PLAN.md#r29916-双端综合复查) |
| 山谷镇民对话 | 曾在发送前撤权时把两次实际投递计成三次，交谈刚结束就暂停也曾误判为换档 | 对照官方和订阅明细，断线和撤权分别测。恢复同分钟暂停的任务，检查次数累加、游戏日不重复和错档拦截 | [复现](../ledger/AI_Companion_总账_v4.md#r29915-镇民对话) · [验收](VERIFICATION.md#山谷联动验收) |
| 山谷创建与设置 | 旧密钥可能继续启用独立模型，收起读取设置后关闭识图可能留下旧摘要，原档长镇名可能无法导回 | 旧在线档接模拟服务，新镇改名换装后核对授权，折叠时撤画面与回放，超时后丢弃迟到标签，重导 33～40 字旧名 | [本轮记录](../ledger/AI_Companion_总账_v4.md#r29914-创建与联动设置) · [双端验收](VERIFICATION.md#山谷联动验收) |
| 山谷主控与分享 | 同档保存曾误停，重存会让旧日常重新参选，只看图时可能漏掉记忆来源。完整宿主能编译时，隔离探针仍可能少文件 | 快速保存、连续与单日晨停、真实断联、49 小时重存混合新事、纯回看和混合现实句。分别编译两份探针 | [双端修正记录](../ledger/AI_Companion_总账_v4.md#r29910-山谷双端修正) · [验证导航](VERIFICATION.md#山谷联动验收) |
| 山谷自主图文 | 新保存或重绘不能延长旧帧分享时限。相邻事件和同地旧图容易配错。通知失败也不意味着聊天未入库 | 分开测历史许可、选图、竞争、识图和送达。复查不发、文字、丢图、跨午夜、同档重绑及入库后重启 | [行为](../LLM_VALLEY_PLAN.md#r2998-山谷自主图文分享) · [复跑](VERIFICATION.md#山谷联动验收) |
| 山谷经历与回放 | 远观可能没有敌人，后一次战斗会覆盖最近报告。若捕获预测结算会提前泄露。升级农舍可能套用普通蓝图 | 在真实结算捕获，连续远观与交战后一次保存。核对五条经历、九帧、无图异常、缺图与过期。关回看再开不得复用原问答授权 | [本轮记录](../ledger/AI_Companion_总账_v4.md#r2997-山谷经历与回放) · [复跑](VERIFICATION.md#山谷联动验收) |
| 山谷保存点画面 | 旧照可能配上新穿搭，原图可能带出邻居姓名，重复工具编号可能多扣一次额度 | 换装未保存、连存、回溯、撤权重开、行走中、地块预留与结算、3D 缺图、重复回执和迟到识别分开测 | [验收入口](VERIFICATION.md#山谷联动验收) · [本轮行为](../LLM_VALLEY_PLAN.md#r2996-山谷按需视觉) |
| 山谷主聊笔记 | 延迟整理可能把旧建议写入新档，已删除的笔记可能被重试恢复。只认生成工单会让满 30 天的笔记消失 | 核对双向原始消息与校验值、绑定、整理许可、当轮索引和当前版本。跨天继续，换档停止。删除途中不交付旧决策 | [回归](VERIFICATION.md#山谷联动验收) · [处理记录](../ledger/AI_Companion_总账_v4.md#r2995-山谷记事本) |
| 山谷来源与身份 | 快速读档可能继承上局循环，同一游戏分钟可有不同推进者。未选性格的目录项也有描述 | 重开预检，调速不重开。核对结算序号、双时钟、暂停接管只反馈一次。性格按目录键判空，换绑保留原居民 | [R29.9.4](../ledger/AI_Companion_总账_v4.md#r2994-推进来源与身份) |
| 山谷主控与恢复 | 原引擎会在模型异常后安排下一次唤醒。另存、删除当前档或接管时容易丢失决策归属 | 模拟态、独立模型、混合模式都要测。先暂停再绑定，验证通知栏不绕过两端授权。断联先核对同一居民的队列和已确认结果 | [主控记录](../ledger/AI_Companion_总账_v4.md#r2993-第一通道主控) |
| 山谷预排与断联 | 工具回执和预期位置会早于实际到达。模型异常还可能保留已排动作并安排恢复唤醒 | 暂停后读档查队列、本人结算与用量，按原任务续玩。拒绝迟到和重发，勿重做整轮 | [模拟回合](../ledger/AI_Companion_总账_v4.md#r2992-双端决策验证) |
| 山谷授权和来源 | 询问界面或混问其他游戏可能多读正文和鱼获。模型内部重试与迟到回包也需验证 | 查实际读取栏目、发送次数和事务回滚。空记录、回溯和重绑都测。确认同句里的日常回忆仍在 | [R29.9.1 验收](VERIFICATION.md#山谷联动验收) |
| 游戏进展 | 旧行动可能挤掉新收成。旧单机或未发出的共玩消息可能挡住更新 | 保存后读回五项摘录。冷却开关、同局聚合、事件滚动和同名换局分别验 | [复查修正记录](../ledger/AI_Companion_总账_v4.md#r2991-综合复查修正) |
| 相册网格和详情 | 原图已恢复，低清小图仍能解码并被放大 | 小图升级、原图缺失或损坏、同路径补回、切档迟到、短边裁切、限尺寸、快速滑走 | [网格和详情预览](../../test/album_detail_preview_r2976_test.dart) |
| 游戏控制和作品 | 单次分类误停、恢复捎带推进、漏掉深度委托、重答沿用旧目标 | 同局与纯恢复、否定与评价、重名及换版本、混合任务，核对真实回执 | [游戏](../../test/r2974_control_runner_test.dart) · [作品](../../test/r2974_action_runner_test.dart) · [控制条件](../../test/r2974_game_control_review_test.dart) · [版本](../../test/r2974_work_action_review_test.dart) |
| 通用只读 | 空分类可能漏掉记忆，续读可能串文件，对谈只读摘要就结束 | 核对主规划和按需入口，拒绝、错源、改版、多场、原话与闲聊分别验证 | [运行器](../../test/r2973_read_runner_test.dart) · [读取边界](../../test/r2973_read_policy_test.dart) · [工作区](../../test/r2973_workspace_test.dart) · [对谈](../../test/r2973_room_policy_test.dart) |
| 游戏短追问 | 重查鱼获时 JEV 错指鱼缸岛，可能进入出行流程 | 固定错误或空分类，检查实际读取来源、绑定、纠错次数和零意外写入，另测明确出行 | [运行器](../../test/r2972_game_route_test.dart) · [岛上边界](../../test/island_game_record_only_test.dart) |
| 语义召回 | 千问连续超时可能重复编码同一批原文 | 同档连续降级后覆盖应增长，换档或重答后原文不能串用 | [原文检索](../../test/original_recall_test.dart) |
| 山谷联动 | 撤权、回溯或查询超时后仍答旧鱼，或把未记录当作空竿 | 对照首次保存时间和最新存档时间，核对绑定与迟到返回 | [只读联动](../../test/valley_fishing_test.dart) |
| 重答与恢复 | 先撤原答或提前唤醒其整理任务 | 停止、断流、回档、成功替换、旧窗口和重复提交 | [主聊](../../test/r09_completed_reply_test.dart) · [房间](../../test/immersive_stop_commit_v042104_test.dart) |
| 通道与诊断 | 流内错误被结束帧覆盖，认证拒绝反复重试，用量明细并发覆盖 | 已输出正文入草稿，显式拒绝暂停，临时故障可恢复，同次请求只留最终累计值 | [请求](../../test/first_channel_generation_v594_test.dart) · [认证](../../test/r10_access_test.dart) · [用量](../../test/r10_usage_test.dart) |
| 系统自查 | 选到排除的栏目或仅凭同名工具判成功 | 深度思考、混合栏目、排除和实际返回范围 | [自查](../../test/r10_self_inspection_test.dart) |
| 视频追问与连续观察 | 时码已解析却按采样数字找错段，镜头失败后可能重放旧图 | 双时点、回看意图、三段剧情、转写回退、静默观察和上一条互动的排除 | [定位](../../test/video_story_time_test.dart) · [剧情](../../test/video_story_test.dart) · [音轨](../../test/video_asr_test.dart) · [镜头](../../test/lens_freshness_test.dart) |
| 已有委托与自动答复 | 否定未撤旧单，私信写反，误称已约好 | 模拟次日、发送前改口、相反约见答复、带前后缀的两种鲸遇数据 | [撤回](../../test/fishbowl_dsh_scheduling_test.dart)、[社交](../../test/fishbowl_dsh_turns_a_test.dart)、[私聊](../../test/fishbowl_dsh_chat_test.dart) |
| 岛上时限与支付 | 轮询先于心跳结算，订单并行读旧账 | 到时再来回合、开关暂停、拒绝和未知结果分开验证 | [时钟](../../test/fishbowl_clock_v573_test.dart)、[支付](../../test/fishbowl_ledger_a_test.dart) |
| 岛上照片与记忆 | 分批缺图、锁定阻断写入、推断及 QQ 旧上下文 | 分批实图、关岛回档、跨鱼同图、三条记忆、私聊生成中关岛 | [照片](../../test/fishbowl_photo_recovery_v573_test.dart)、[记忆](../../test/fishbowl_event_memory_v570_test.dart) |
| 拍照周额度提示 | 离线进程曾每天都要求为之后几天留次数，导致北京时间周日误报 | 对照每条提示实际剩余天数，固定周日末秒与周一零点复验。没有日限额或花完任务 | [进程](../../test/fishbowl_dsh_process_test.dart) · [周界](../../test/fishbowl_spending_v597_test.dart) |
| 鱼缸岛私聊与订单 | 查询被当作购买，错人错歌，延期委托套到新信，回报与结果相反 | 对照模拟请求体、原信与实际附件，验证撤回及取消约见各自生效 | [私聊](../../test/fishbowl_dsh_chat_test.dart) · [媒体](../../test/fishbowl_media_v567_test.dart) · [委托](../../test/fishbowl_dsh_scheduling_test.dart) · [回报](../../test/fishbowl_reports_v568_test.dart) |
| 读档、关岛与切换鱼号 | 同单多图只修首张，旧鱼经历参与普通召回 | 首次回包丢失、原图乱序、手动删除、分鱼及显式问历史 | [照片](../../test/fishbowl_event_recovery_v571_test.dart) · [记忆](../../test/fishbowl_event_memory_v570_test.dart) |
| QQ 群选人 | 他人插话清旧任务，选人未决时误回末条，重试被历史 @ 抢走 | 甲失败乙换话题、引用冲突、多次继承、迟到 @ 或回执、混批未决和重试来源 | [群运行时](../../test/qq_group_runtime_v042137_test.dart) · [任务恢复](../../test/qq_recovery_v042148_test.dart) |
| QQ 群收藏 | 跨批次跟图，插图、关闭或失效后仍声称成功 | 同人和明确引用优先，实际检查写盘、关闭、拒绝与重复 | [群聊验证](../../test/qq_group_runtime_v042137_test.dart) |
| 装饰开启条件 | 辅助导航开启时星群与鲸尾意外静止 | 比对间隔帧与关闭后的帧，同时核文字位置 | [控件验证](../../test/whale_controls_v568_test.dart) |
| 鱼缸岛外发 | 问询、拟稿、代回、相近昵称与延迟约见可能被当成立即操作 | 相同意图同时测合法命令、询问和错误工具参数，按真实请求计数，完成后查对方及回报依据 | [聊天](../../test/fishbowl_dsh_chat_test.dart) · [直发](../../test/fishbowl_dsh_process_test.dart) · [延期](../../test/fishbowl_dsh_scheduling_test.dart) |
| 鱼缸岛重启与读档 | 首读即确认、旧回合重投、连续读档及费用迟到 | 暂停和重启后不交旧答案，分别测试长退避、已删原图、拒绝后重播、未知实价 | [事件](../../test/fishbowl_event_recovery_v571_test.dart) · [接收器](../../test/fishbowl_receiver_v568_test.dart) · [订单](../../test/fishbowl_media_v567_test.dart) |
| 鱼缸岛主动分享与用量 | 格式拒绝造成同一经历多次尝试，未计价记录不能当作免费 | 退避时其他事件可选，普通对话顺序不变，汇总只列固定类别 | [分享](../../test/fishbowl_autonomy_test.dart) · [用量](../../test/fishbowl_usage_v571_test.dart) |
| 鱼缸岛活动窗 | 资产卡首次展开时，正文将展开标记当成滚动偏移读取 | 为内层可滚动文本设置独立 PageStorageKey，短文和百行长文都应能反复展开和收起 | [资产卡组件测试](../../test/fishbowl_ui_v567_test.dart) · [复现与验证](../ledger/AI_Companion_总账_v4.md#570-活动窗资产卡) |
| 读档准备中断 | 写日志前关闭进程会遗留媒体暂存目录 | 无待恢复事务、持有媒体锁、名称及类型匹配，并保护已配对的 previous | [正式备份回归](../../test/portable_snapshot_v04256_test.dart) |
| 聊天与主动召回 | 多剧回顾曾覆盖完结，助手转题后用户简答曾归入旧剧；子集索引淘汰大集并与另一引擎争用临时文件 | 用原始说话人定话题边界，小集合不清大集，按文件哈希原子发布 | proactive_topic_evidence、local_semantic_index、turn_recall_trace 测试 |
| 普通聊天换档和重生成 | 同一消息 ID 可对应新正文；旧识图、配图或译文曾写入新数据 | 同 ID 迟到、同文换档、相册保留、旧草稿与正常回包 | [第一组修复记录](../ledger/AI_Companion_总账_v4.md)、[回归测试](../../test/reply_revision_ownership_test.dart) |
| 语义召回 | 共享缓存淘汰本轮仍要使用的向量，长查询失败并进入冷却 | 每轮持有自己的向量；缓存已满、混合命中、并发淘汰 | [v4：语义召回分段缓存修复](../ledger/AI_Companion_总账_v4.md)、[回归测试](../../test/local_semantic_index_test.dart) |
| 沉浸摘要 | 实际发送尾部消息，却按另一批消息推进摘要进度 | 最早未处理完整消息；游标只算实际覆盖；归档重新读原文 | [v4：上下文截取与 token 六项修复](../ledger/AI_Companion_总账_v4.md) |
| QQ 长材料 | 只保留开头导致尾事实丢失；图片追读和文字游标混用 | 首尾/相关片段、partial、Unicode、独立 image_cursor | [v4：+438 修复及真机待验](../ledger/AI_Companion_总账_v4.md) |
| 形态与记忆 | 取消/再生成和形式回落可能留下旧状态或错误归属 | 提交边界、形态快照、修订来源 | [记忆形态连续性](../MEMORY_FORM_CONTINUITY_2026-10-12.md)、[形态测试](../../test/playful_integrity_v04265_test.dart) |
| 游戏恢复 | 观察读取与有序写入混淆，执行状态不确定时重复操作 | 回执、幂等、停止与等待分开 | [恢复复查](../REVIEW_RECOVERY_v0.42.107.md)、[恢复测试](../../test/cedar_request_recovery_v042129_test.dart) |
| 游戏设计回退 | 曾讨论替换次数/时长方案，用户最终恢复原设计 | 先读最终决定，不按中间提议改 | [恢复原街机设计](../RESTORE_ARCADE_v0.42.106.md) |
| 作品 | 作品内互动需要详细上下文，普通聊天不宜注入全部文件；制作与交付不是同一步 | 工作区、事实依据、分享回执与独立状态 | [作品上下文](../CREATIVE_CONTEXT_UI_v0.42.98.md)、[作品事实](../CREATIVE_FACTS_v0.42.100.md)、[交付测试](../../test/creative_delivery_test.dart) |
| 长任务/token | 压缩中断未完成工具、输出被截断却当完整结果 | 完成边界、finish_reason、可重试状态 | [token/作品审查](../TOKEN_CREATIVE_AUDIT_2026-10-12.md)、[终止策略测试](../../test/final_reply_failure_policy_test.dart) |
| 文档版本 | 多入口仍标旧总账/旧“当前”；校验误匹配历史 schema 注释 | 当前入口唯一；历史标签；实际代码版本单独核对 | [整理前分析](../audits/maintenance_20261117/REPORT.md) |

储存锁、进程恢复、语音与 Live2D 的维护约束见各维护卡及测试；没有在此列出某个历史事件，不代表该领域已无风险。后续遇到新的真实问题，补充最小结论和证据链接，不复制整份总账。

- +449切字开场漏正文：SelectableText使用RenderEditable，不能只遍历RenderParagraph，否则只抓到时间/图标。+450用显式正文边界和字素级布局；回归见word_slice_bridge_test.dart。原型普通Text测试不能代替真实SelectableText.rich集成；真机反馈与结果见总账本批记录。

+456：第二组测试入口为 mcp_transport_boundary_test、qq_recovery_v042148_test、creative_delivery_test、calendar_reminder_delivery_test 和 reply_revision_ownership_test。

### +574 浏览器下载与悬浮窗

- 浏览器持续下载时，检查通知权限开关、同一下载的进度与结束状态、普通消息及时性和恢复存档的隔离。NotificationEventQueue 的后台串行处理及同键合并见 OverlayNotificationProgressTest。仍需真机对照悬浮窗和主界面的帧耗时。

### 鱼缸岛方案 A 的接口复查

**除主人明确设定的底线外，不允许任何 App 内部拦截。** 旧版金额和权限断言是历史行为。请先读[方案 A 维护指南](../FISHBOWL_TOWN_PLAN.md)与[已定位的拦截](../FISHBOWL_TOWN_PLAN.md#task6)，再按[回归入口](../FISHBOWL_TOWN_PLAN.md#regression)比较原件、发包、回执和最终交付。

- 历史订单与恢复测试见 `fishbowl_*_v574_test.dart`、`fishbowl_*_v575_test.dart`、`fishbowl_ledger_v576_test.dart` 和 `fishbowl_snapshot_v570_test.dart`。回合截止时间用秒，设备库用毫秒。
- 岛上歌曲和本机唱歌作品分开，另验切歌、音频焦点和退出。旧版试验过程保留在总账和 Git 历史。

- [记忆](MEMORY.md) 部分刷新的原话不能清空未变候选，失效来源不得继续投票。提交阶段核对真实送入项，未提交草稿不刷新召回计数。
- [房间插图](ROOMS.md) 重画失败保留原图，撤回正文或重进房不允许旧任务重发。默认两套衣服都命中露肩档，不由人设自动降档。
