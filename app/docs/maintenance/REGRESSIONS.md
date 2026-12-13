# 回归经验与证据入口

这是从现有记录和测试提炼的防回归索引，不是三个月全部历史问题的穷尽清单。原始过程、失败尝试和真实验证范围仍保留在唯一总账及历史专题。只有找到证据才登记为历史问题；设计提醒不冒充已复现漏洞。

| 领域 | 已有问题/容易回归的边界 | 修改时核对 | 证据 |
| --- | --- | --- | --- |
| 已有委托与自动答复 | 否定未撤旧单，私信写反，误称已约好 | 模拟次日、发送前改口、相反约见答复、带前后缀的两种鲸遇数据 | [撤回](../../test/fishbowl_dsh_scheduling_test.dart)、[社交](../../test/fishbowl_dsh_turns_a_test.dart)、[私聊](../../test/fishbowl_dsh_chat_test.dart) |
| 岛上时限与支付 | 轮询先于心跳结算，订单并行读旧账 | 到时再来回合、开关暂停、拒绝和未知结果分开验证 | [时钟](../../test/fishbowl_clock_v573_test.dart)、[支付](../../test/fishbowl_ledger_a_test.dart) |
| 岛上照片与记忆 | 分批缺图、锁定阻断写入、推断及 QQ 旧上下文 | 分批实图、关岛回档、跨鱼同图、三条记忆、私聊生成中关岛 | [照片](../../test/fishbowl_photo_recovery_v573_test.dart)、[记忆](../../test/fishbowl_event_memory_v570_test.dart) |
| 鱼缸岛私聊与订单 | 查询被当作购买，错人错歌，延期委托套到新信，回报与结果相反 | 对照模拟请求体、原信与实际附件，验证撤回及取消约见各自生效 | [私聊](../../test/fishbowl_dsh_chat_test.dart) · [媒体](../../test/fishbowl_media_v567_test.dart) · [委托](../../test/fishbowl_dsh_scheduling_test.dart) · [回报](../../test/fishbowl_reports_v568_test.dart) |
| 读档、关岛与切换鱼号 | 同单多图只修首张，旧鱼经历参与普通召回 | 首次回包丢失、原图乱序、手动删除、分鱼及显式问历史 | [照片](../../test/fishbowl_event_recovery_v571_test.dart) · [记忆](../../test/fishbowl_event_memory_v570_test.dart) |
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

### +574 回归入口

- 岛内操作只执行一次。前台正文重试、手动接管、订单核对、代发权限、旧回合重放、相册限定与后台回报分别看 fishbowl_*_v574_test.dart。对照 FISHBOWL_TOWN_PLAN.md 最后一节。
- 浏览器持续下载时，检查通知权限开关、同一下载的进度与结束状态、普通消息及时性和恢复存档的隔离。NotificationEventQueue 的后台串行处理及同键合并见 OverlayNotificationProgressTest。仍需真机对照悬浮窗和主界面的帧耗时。

### +575 岛内自由消费与头像边界

- app/test/fishbowl_*_v575_test.dart 覆盖金额、退款、变价、隔日、旧资料、付费行程、直接订单、私聊交接、服务端拒绝和窄屏。设备库 v12，主库 schema 67。旧版 v8 至 v12 恢复还需执行 fishbowl_snapshot_v570_test.dart。
- 无报价活动由岛服结算。遇到收费结果不明，先核对是否有对应回合或同鱼当日账单。赠币或换汇不能恢复日限，纯鲸币消费也不能按零元当作免费。换头像保持关闭，发动态的配图权限独立验证。

### +576 主动分享、鲸遇格式和钱包

- fishbowl_identity_v576_test 覆盖三人见面、本人简称、引语、换名与隔离，注意私聊和主动分享使用不同提示。主库不迁移历史正文。用管理员明确设为未开放的头像和一条可执行动态做混合对照。
- fishbowl_life_v575_test 新增明确拒单与含扣费证据的错误、混合动作、空操作和脱敏纠错。fishbowl_dsh_chat_test 核对即时请求以同一消息去重。注意回合 deadline 使用秒，本机数据库使用毫秒。
- fishbowl_ledger_v576_test、fishbowl_wallet_sync_v576_test 覆盖滚动明细、同秒同价、部分退款、补兑与跨日估算。fishbowl_snapshot_v570_test 从旧库升到 v13，恢复不重发。模拟服务和事务用例不能替代真机回执和实际账户上限。
- fishbowl_dsh_regressions_a_test、fishbowl_dsh_turns_a_test、fishbowl_media_v576_test 覆盖普通活动、可选项来源、私信、串门、约见、媒体名额和歌曲。岛上歌曲不得写入本地唱歌作品库，需真机检查中途切歌、音频焦点和退出。

### 鱼缸岛方案 A 的接口复查

- [回归入口](../FISHBOWL_TOWN_PLAN.md)列出原件调用、回执、聊天、分享、记忆和钱包的对应测试。每次替换官方版本后都要核对工具确实登记了任务，以及最终消息和附件确实提交。保留模拟收件箱、串门无好友、迟到及重复回执、重启和切换绑定场景。
- 避免三种会掩盖问题的测试做法。只验证 HTTP 成功会错过实际阶段。手工插入报告行会漏掉发起时没有登记。只检查“调用了一次”会漏掉收到旧进度或没有交付原图。
