# 记忆、原文与语义召回

核对基线：2026-11-17 / +439。状态为源码入口核对，不等同真机通过。[目录](INDEX.md) · [更新规则](CHANGE_GUIDE.md)

## R30.2 区分长期检索与旧聊天

[本轮指令](../../lib/core/agent/read_instruction.dart)取自用户输入。拒绝长期检索后，[召回入口](../../lib/core/memory/memory_brain.dart)跳过长期候选、历史状态、推断、证据扩展和未完成线索，相关候选不会送去重排或刷新召回记录。保留当前近文、基础身份和独立获准的来源。不要把拒绝当成删除或遗忘。

只拒绝旧聊天时，[原文范围](../../lib/core/memory/spoken_scope.dart)排除旧原文、摘要和关联目录，已整理事实与偏好仍可正常参与自动召回。不能借另一工具替代被拒绝的查询。本人另行明确查资料时，单独开放该来源。允许旧聊天而拒绝长期检索时，目录不能按记忆 ID 取证。提问“为什么查”不会推翻前一分句的拒绝。

[正文组装](../../lib/core/ai/prompt_builder.dart)核对已取工具结果与念头来源，限制也传到[低频澄清](../../lib/core/memory/low_frequency_clarification.dart)和[反思](../../lib/core/reflection/deep_reflection_store.dart)。检查时用[主聊测试](../../test/r302_source_turn_test.dart)同时核对 SQL、模拟请求、统计与近文，单看输出文字不足以证明没有查询。

## R29.9.5 主聊约定

[整理器](../../lib/core/ai/memory_extractor.dart)复用自动记忆整理，按[采集约束](../../lib/core/valley/valley_note_capture.dart)处理建议、共同计划、约定、偏好、经验、印象。用户原话为必要依据，约定和共同计划还要核实助手引文。保留当轮可见索引，检查点只记引文位置、摘要与本机版本，不能从模型输出取得权限或自造目标编号。写入前再查自动记忆许可、工作状态、任务所有权和消息对。整理不回填旧聊，已删除或被撤回项目不能靠重跑恢复。

[记事本](../../lib/core/valley/valley_notebook.dart)独立于共同经历、梦境和愿望，原有山谷来源审查继续生效。模型决定是否提出新增、修改或撤回，程序只验证来源、范围和操作。核对时从[山谷联动验收](VERIFICATION.md#山谷联动验收)开始。

## R29.9.4 山谷发起方式

[游戏经历整理](../../lib/core/memory/valley_memory_origin.dart)区分推进者、角色行为、游戏时间、现实发生时间与手机保存时间。用户手动推进的角色收获可以是小鲸鱼的游戏经历，不因此推断她自己熬夜或决定开局。来源缺失时保留未知。分段不直接转成长记忆。

## R29.9.1 同句中的山谷与日常生活

[来源判断](../../lib/core/memory/valley_memory_origin.dart)在有核实摘录的回答中按分句匹配。只有“买了”等共用动作不足以证明同一件事，保留物品、短鱼名和完整带单位的数额等依据。回归需同时检查游戏买种子和现实买鸡蛋能否分开，覆盖正文出处、原话、记忆整理和梦境，见[混合回忆测试](../../test/r2991_valley_scope_test.dart)。

## R29.7.18 山谷短答与混合话题

[山谷来源](../../lib/core/memory/valley_memory_origin.dart)接收单次成功查询的来源及最终正文匹配子句的摘要值。整理共同经历、截取日常原话和梦境核对引用时，分别验证对应片段。查到鱼名不能证明钓获或已放进背包，同句晚饭不应被一起隔离。未标记原话和用户自己说的鱼名不继承工具来源。旧档只有查询标记时不猜裸鱼名。详见[山谷维护说明](../LLM_VALLEY_PLAN.md)和[验证导航](VERIFICATION.md)。

## R29.7.17 转述与本人原话

[来源核验](../../lib/core/database/qq_context_evidence.dart)保留原文，在有明确转述来源的引号闭合处恢复分句。未闭合引文、无引号的连续转述和归属不明的内容仍谨慎处理。[现有整理模型](../../lib/core/ai/memory_extractor.dart)结合整条发言判断，混合发言须从原文连续摘录可独立核实的本人分句，保留否定与限定。修订、旧提案回放和性格证据都要复核。测例见[归属](../../test/r11_attribution_test.dart)和[旧消息整理](../../test/memory_repair_v606_test.dart)。

## R29.7.16 追问的回应归属

[整理输入](../../lib/core/ai/memory_extractor.dart)从有效上下文近八条里取最近一段主动消息，最多四条。用户另起话题或只回应没有反馈编号的岛侧分享、礼物时，旧念头保留等待。跨消息归属需明确目标和本人原话。首次返回时延与后来确认的回复分别记录。同一回复只能认领一次，结算念头还要核对最近发出消息。见[追问测试](../../test/r14_feedback_test.dart)。

## R29.7.15 偏好、时间和原文来源

[整理入口](../../lib/core/ai/memory_extractor.dart)按本人原话区分内容喜好与互动反馈。新标签随来源保存，旧记录仍检查行为主题和表达对象。给正文的个人偏好保留原对象，推断在正文、念头和下轮整理都只给证据时间，已替换事实保留历史原因。自我表达观察仍只描述当时情境。

[原文裁剪](../../lib/core/memory/original_policy.dart)在同一预算内保留相关片段和更正附近的原话，多个编号仍要结合上下文核对。按日期补读时，[历史读取](../../lib/core/history/conversation_history_reader.dart)把山谷标记放在引文外，独立日常分句仍可返回，游戏原话只在相关场景读。原消息不改写。见 [验证导航](VERIFICATION.md)。

## R29.7.13 普通聊天记录的读取意愿

明确拒绝翻旧聊天时，[历史范围](../../lib/core/memory/spoken_scope.dart)将拒绝和无日期限制分开。[原文检索](../../lib/core/memory/original_recall.dart)在打开索引、连接检索服务前退出。[记忆上下文](../../lib/core/memory/memory_brain.dart)不补查原话和对话摘要，[正文组装](../../lib/core/ai/prompt_builder.dart)也跳过日期补取及额外背景召回。不要把“原文结果为空”当成可以换入口补读的许可。

R29.7.20 沿用[本轮读取边界](../../lib/core/agent/read_instruction.dart)及原文召回的日期识别。“别查昨天的聊天原话”和“别翻昨天的原话”也约束普通聊天补取。分句时保留明确改口，引用的指令不生效，查询另一份资料不重开普通聊天。测试同时核对日期摘录标题、旧消息编号、模拟检索连接和重排次数。

本轮不删除记忆，不清空近期对话、长期事实或偏好。“可以看但不要说”约束表达，“不用工具”只限制工具调用，两者不自动等同于拒绝读取聊天记录。用[原文与正文测试](../../test/original_recall_test.dart)核对最终请求和正例。

## 入口与职责

| 入口 | 用途 |
| --- | --- |
| [memory_brain.dart](../../lib/core/memory/memory_brain.dart) | 召回装配 |
| [conversation_history_reader.dart](../../lib/core/history/conversation_history_reader.dart) | 会话原文读取 |
| [memory_retrieval_policy.dart](../../lib/core/memory/memory_retrieval_policy.dart) | 召回选择策略 |
| [memory_revision.dart](../../lib/core/memory/memory_revision.dart) | 事实修订 |
| [memory_page.dart](../../lib/features/memory/memory_page.dart) | 记忆展示 |
| [local_semantic_index.dart](../../lib/core/memory/local_semantic_index.dart) | 本地语义分段、查询向量与缓存 |

## 状态与边界

摘要和原文不是同一证据。召回片段应保留来源、角色、日期和修订关系；未召回不能说不存在。+439 修复正在执行查询的向量被共享缓存淘汰；QQ 时间预算与 App 分段策略不同。中段未入库的旧材料不能靠新版本恢复。

[原文检索](../../lib/core/memory/original_recall.dart)按当前档与版本核对候选。按实际评分模型选择待编码原文，千问降级时复用 BGE。每轮新补本地至多 4 条、千问至多 20 条，有效旧向量仍参与评分。诊断用 semantic_reused、semantic_encoded 和 semantic_docs 交叉核对。查询文本本身不计入原文补算条数。回归见[原文检索测试](../../test/original_recall_test.dart)。

## 小改动如何落点

修改裁剪必须覆盖首尾、Unicode、零预算及长消息。语义缓存改动需测试命中/未命中混合与并发淘汰；不要删除原关键词/日期路径。记忆星谷展示类别与事实归属要一并核对。

## 回归入口

- [local_semantic_index_test.dart](../../test/local_semantic_index_test.dart)

- [memory_revision_continuity_test.dart](../../test/memory_revision_continuity_test.dart)
- [memory_browse_repository_v04257_test.dart](../../test/memory_browse_repository_v04257_test.dart)
- [conversation_history_v042126_test.dart](../../test/conversation_history_v042126_test.dart)

上述为定位起点，不代表覆盖全部调用者。历史教训及证据见 [回归索引](REGRESSIONS.md)；执行方式见 [验证导航](VERIFICATION.md)。

人工/真机重点：索引 ready 后连续长查询、事实纠正、按日期追读与 App/QQ 隔离。

普通聊天在正文提交事务内保存五轮实际请求取材，精简检查包提供含私人记忆的候选、提交片段和来源时间。重生成按用户轮替换，导出检查回复修订。主动话题用助手消息判断作品切换，仅用户原话可更新用户进度。悬浮、前台及 QQ 的可重建 BGE 索引按模型路径和文本哈希共享已完成的向量，只读取本次候选。测试入口为 turn_recall_trace_test.dart、proactive_topic_evidence_test.dart、local_semantic_index_test.dart。

### 原话与证据回归入口

- 来源撤出、部分仍有效、锁定与更正冲突见 `test/memory_withdrawal_v608_test.dart`。保留其他来源和已完成的外部行为，禁止以清空旧档修正。
- 原话范围、日期、索引更替、相邻订正与停止请求见 `test/memory_repair_v606_test.dart`。QQ、岛和游戏须同时守住入口与最终发送材料边界。
- 用户轮及主动消息的候选仍记检索审计。实际送入按成功回复对应的最终系统消息、记忆 ID 与版本确认，只有强文本重合才计表达，不能当成因果证明。见 `test/memory_continuity_v04266_test.dart`。
- 日记、牵挂、梦境材料超限与自主抽样见 `test/long_review_v608_test.dart`；深反思只用通过当前来源校验的正文。旧日记不批量补写。
- R26.6 普通聊天提取见 `lib/core/memory/island_memory_origin.dart`、`test/r266_island_*_test.dart`。本轮明确提及、直接承接的分享或相关有效记忆可提示模型保留岛友出处。同名不定身份。仅有既有记忆时不自动补标签。新共同经历仍归原聊天，独立标签「鱼缸岛」不能替代 `fishbowl:` 来源检查。梦境只读相关背景，保留撤销过滤。复查时同时跑 `test/memory_repair_v606_test.dart`。

### +609 的读取与撤回边界

- 只有实际独立的原话才重复增强同一事实。仅助手重写不能增加用户确认次数。旧证据按需投影，不在安装时改存档。新增证据撤回时，只有能核实的状态变化才回退。验证见 `test/memory_votes_v609_test.dart`。
- 后台写入继续走严格来源校验。历史工具通过 `SavedSummarySources` 核对原清单与现存原话。清理任务或入库序号变化时要检查双方对应关系，未列入清单的配对只能校验，不能补入正文。改写、删除、失效和跨日预览见 `test/saved_history_v609_test.dart`。
- `TurnContextSource` 绑定关系、念头和话题。跨日使用昨天的牵挂前复查当前依据，历史日记保留。见 `test/turn_context_v609_test.dart`。
- 本地语义索引在独立记忆写入提交后预热内容或标签有变化的条目。普通热查询缺一小批时最多等 320 毫秒，冷库、批量导入和指定时限的调用保留异步回退。禁止用局部向量排名。千问原话检索与此独立。
- 日期筛选须先于摘要排名。明确在普通聊天中谈起某活动，按普通历史读取。直接问活动仍查独立来源。口语日期、昵称和动作边界见 `test/original_recall_test.dart` 及 `test/island_share_quality_v595_test.dart`。

### +610 的事实变更与按日期查证

- 判断事项进展时，先看原话中的说话人、疑问、计划、条件和否定。提示词、主动追问及整理提案共用 `MemoryLifecyclePolicy`。测试见 `lifecycle_v610_test.dart`。
- `DerivedSourceStore` 只沿可核对的双向 change 关系恢复前一版。新版还有独立来源、人工改动、后续替换或锁定时保留当前结果。明确纠错撤回不恢复旧错误，推断确认撤回后按证据降级。见 `revision_undo_v610_test.dart`。
- `AgentToolRunner` 按发问时刻解析用户指定的日期。检索改写、来源目录、原话和摘要读取与翻页都须保留时间范围。长期资料仍可提供背景，不能证明指定日期的发言。见 `conversation_history_v042126_test.dart`。

### R29.7 拉拉米山谷的记忆范围

- R29.8 的生活记录只在本次回答中提供节选。单游戏核对成功且回答有匹配分句时，valley_facts_v1 留下分句摘要值。存档摘录、授权、身份和版本号不写入这个字段。聊天正文仍按既有规则保留，整理与梦境要区分游戏自述和独立日常事实。
- 最近一竿单游戏核对成功时，回复的 WorldBookTurnContext 保存 valley_cast_v1 布尔值，不存授权、居民或存档标识。多游戏比较不把整轮归给一款游戏。
- [ValleyMemoryOrigin](../../lib/core/memory/valley_memory_origin.dart) 按正文与当前证据判断。MemoryExtractor 先剔除模型返回的本地标记，再按提议位置核对。符合条件的共同经历保留对话与修订来源，并写入 valley_experience_v1 和两个标签。旧条目不只凭标签归类。
- 日常召回、主动回忆、原文候选与相邻片段分别核实。DreamContract 和 DreamStore 按证据指纹保留 game_source，梦境的背景材料不能单独作为新证据。普通山谷地名、用户介绍各游戏的用途和其他游戏的钓鱼记录都要分开。
- 回归入口为 r298_valley_facts_test.dart、valley_fishing_test.dart、r297_valley_memory_test.dart 和 r297_valley_dream_test.dart。验证项目分工仍能正常提取、未核实结果不产生本地来源、历史修订保留范围、撤回证据后旧理解失效。真机步骤见[山谷联动计划](../LLM_VALLEY_PLAN.md)。
