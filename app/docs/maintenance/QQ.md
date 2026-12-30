# QQ 接入、身份、群聊与档案

核对基线：2026-11-17 / +444。状态为源码入口核对，不等同真机通过。[目录](INDEX.md) · [更新规则](CHANGE_GUIDE.md)

## R29.7.17 群聊中的资料与回复对象

- [档案读取](../../lib/integrations/qq_private/qq_archive_reader.dart)按发言人和连续 12 秒分组，在原有窗口内优先提供最多四条已有观察，保留消息序号、图序和缺省标记。参与判断、兜底与对象复核共用的候选在 3000 字符内先保留序号与发言人键，可信提及优先。未读、识图失败与已识别分开，不追加识图。
- [名片](../../lib/integrations/qq_private/qq_display_names.dart)按账号范围、群及成员 ID 分开维护昵称与名片的事件时间。缺项不动，显式空名片清除并留时间。旧档只有共用时间时两个字段先沿用它。同毫秒仍按接收顺序。名片和昵称只供展示，不能确认本人。
- [运行时](../../lib/integrations/qq_private/qq_runtime.dart)给真实提及判断机会，单独的 WAIT 可以旁听。空文、媒体清洗后的残字和须交付结果的任务另验。多人混批确认发出后，[任务记录](../../lib/integrations/qq_private/qq_reply_tasks.dart)仅保留本次触发行和实际目标序号。迟到提及须能证明同群、同批、已回的是另一人，才恢复该行判断。旧回执、发送不明、已发一部分或仍在归档均防重。未决时已消费的提及不会事后自动补发。
- 分享给本人见[主动消息](AUTONOMY.md)，群聊转述见[记忆](MEMORY.md)。回放入口见[验证导航](VERIFICATION.md)。

## R29.7.16 将群内见闻分享至 App

[主动消息](AUTONOMY.md)初稿和事实纠偏稿明确选择 WAIT 时，都只跳过当前有效领取的这一条。空标签和断流按既有技术恢复流程处理，不强制补写。旧领取不得改写新领取。群内见闻与作品分开统计来源，共用的一般频率控制仍有效。回归见[主动分享测试](../../test/proactive_source_fence_g3_test.dart)。

## R29.7.12 群聊当轮生图撤回

[群聊运行时](../../lib/integrations/qq_private/qq_runtime.dart)按实际回复对象核对同批改口，包括夜间被叫醒的场景。[生图服务](../../lib/integrations/qq_private/qq_illustration.dart)在提示整理完、请求发出前，按原消息定位发言人。[撤回核对](../../lib/integrations/qq_private/qq_drawing_policy.dart)只查同群、同身份与策略下该发言人之后的外层消息，沿用已有的停止生图判断。已检查游标可能前移，不能只查待处理消息。引用、旁人和明确发给其他人的话不代撤。

已收到撤回时结束旧草稿并释放绘图占用，保留新消息的处理机会。明确的新委托可重新开始。最后读库与外部提交之间仍有时序窗口，已提交后不能承诺撤单或免单，回执不明不盲目补发。独立定时发布和私聊不使用这个跨批检查。用[群聊测试](../../test/qq_group_runtime_v042137_test.dart)分别统计生成、上传及发送次数。

## R29.7.13 App 主聊读取 QQ 档案

[档案目录](../../lib/integrations/qq_private/qq_history_catalog.dart)统一从当前用户原话识别读取范围。全局拒查时跳过群档目录与内容，包含 JEV 预选、[自动召回](../../lib/core/database/qq_context_evidence.dart)和[显式查询](../../lib/core/agent/agent_tool_runner.dart)。排除甲群、明确查乙群时可用目录元数据核对真实身份，只有被允许的目标能进入候选与回执。目标不明时不退回其他群。拒读后的单纯提及、别人的引用和工具改写都不能授权读取。原有群内参与策略不变。

## 入口与职责

| 入口 | 用途 |
| --- | --- |
| [qq_private_bridge](../../packages/qq_private_bridge) | 独立桥接子项目 |
| [qq_store.dart](../../lib/integrations/qq_private/qq_store.dart) | 宿主持久状态 |
| [qq_archive_reader.dart](../../lib/integrations/qq_private/qq_archive_reader.dart) | 档案读取 |
| [qq_message_material.dart](../../lib/core/qq/qq_message_material.dart) | 引用/转发等消息材料 |
| [qq_private_main.dart](../../lib/qq_private_main.dart) | 后台入口 |
| [QqPrivateService.kt](../../android/app/src/main/kotlin/com/aicompanion/localfirst/qq/QqPrivateService.kt) | Android 服务 |

## 状态与边界

本人绑定、群友身份、引用内层说话者和本群记录不可混用。长引用 partial 标记必须如实；图片描述追读游标与正文游标独立。主动生图、语音、工具权限与 App 开关并不必然相同。

## 小改动如何落点

改群聊表达从 QQ 提示与上下文入手，不默认改 App 人设。调整材料上限需同时查入库、展示、追读和预算；重复媒体需核对消息/附件回执。

## R29.7.5 群回复对象

- 白天多人连续发言时，先读本群可信 @、可核对的本人回复回执，再看本批外层候选。JEV 已选出有效对象、旁听、低精力放弃普通插话或第一通道已判断时不补问。JEV 准备参与且对象未决时最多补选一次。无有效对象不生成正文。异步判断后核对迟到的 @ 和引用。
- 旧任务只向同群同发送者开放。引用还要能对上原发言或该任务的确认回执。混批没有预先确定的对象时不带旧稿。旧版无明确对象的混批不从游标猜人。取消和接续前再核对触发序号、任务状态及迟到的 @。重试只用当批触发行选人，继承行仍参与失效检查。
- R29.7.8 同一发送者多次接续后，引用可以匹配已继承的确认回执，仍要排除 ID 和索引矛盾。白天混批生成后、收藏及发送前重新核对，直接 @ 优先。若迟到的引用换了对象，不能改投原稿。只有尚未投递、未开始计费生图且来源有效的原批才有一次重新判断机会，保留原期限。
- 回放见 [群运行时](../../test/qq_group_runtime_v042137_test.dart) 和 [任务恢复](../../test/qq_recovery_v042148_test.dart)，重点覆盖未决、混批 @、回执晚到、跨人改口和重试。
- R29.7.9 只读可信普通群消息和群 @ 事件外层的 `author` 与 `mentions`。在 [名称缓存](../../lib/integrations/qq_private/qq_display_names.dart) 分开更新 QQ 昵称与群名片，按绑定、群和成员隔离。优先当前名片，异名另附昵称，同名不合并身份。缺字段保留，显式空字符串清卡，过期事件不回写。历史展示沿用当前缓存，不还原当时叫法。被提及者只作参考，不能凭文字匹配、名字或内层转发认主。近期提及索引最多 64 条，单条最多 8 人，预算不足先省略这份名单。诊断 `qqOperations.recentGroupNames` 仅保留最近 32 条字段状态、来源和采用结果。
- R29.7.10 [参与判断](../../lib/integrations/qq_private/qq_group_judge.dart) 快判与兜底共用图片接话提示。先判断对象与承接，孤立情绪图可旁听，梗图、本人图与具体接话按上下文判断。区分识图、参与、正文 WAIT 和发送回执。回归见[图片参与测试](../../test/qq_group_single_image_r29710_test.dart)。

## 回归入口

- [qq_archive_agent_v042139_test.dart](../../test/qq_archive_agent_v042139_test.dart)
- [qq_context_repair_v042144_test.dart](../../test/qq_context_repair_v042144_test.dart)
- [qq_media_quality_v042173_test.dart](../../test/qq_media_quality_v042173_test.dart)

上述为定位起点，不代表覆盖全部调用者。历史教训及证据见 [回归索引](REGRESSIONS.md)；执行方式见 [验证导航](VERIFICATION.md)。

人工/真机重点：本群与跨群、@与非@接话、引用长消息/多图、重连及主人绑定。

## +444 保持偏好与图片观察

保存并启动不重写自动保持偏好；UI查询以请求序号拒绝旧快照，空返回不能解释成false。显式关闭、解绑、恢复存档仍取消勾选。原生保留20次变更（时间/前后值/固定原因码），诊断导出qqConnectionPreference；普通故障不改用户偏好。不要用运行状态替代勾选状态。

QQ专用结构化观察入口：[qq_vision_observation.dart](../../lib/core/ai/qq_vision_observation.dart)。同次识图返回画面、类型、关键文字、OCR和完整性，QQ输出token上限8192以容纳多字段，App仍4096；画面约100字是软目标，单字段/总6000字符是明确标记的存储保护，QQ接话材料提取画面和关键文字。旧结果仍可读，新缓存版本独立；较长观察沿现有图片游标追读。App默认解析/1800字符上限不变。

[qq_illustration_audit.dart](../../lib/integrations/qq_private/qq_illustration_audit.dart)保留20次资格/选择/生成/图片实际回执阶段，诊断导出不含正文、凭据或群号；与既有错误记录结合，判断未选择或被语音/复读/SVG优先替代。未修改生图概率/冷却/媒体优先级，未新增模型请求。

回归：[qq_observation_v2_test.dart](../../test/qq_observation_v2_test.dart)、[qq_connection_preference_test.dart](../../test/qq_connection_preference_test.dart)、[QqPrivateServiceTest.kt](../../android/app/src/test/kotlin/com/aicompanion/localfirst/qq/QqPrivateServiceTest.kt)。真实偶发取消根因仍需新诊断，不将薄弱处修补写成现场根因确认。

+456：同操作确定未发送并且来源、群与原图仍有效时，恢复后直接使用已保存的原图；部分投递及未知送达均不整批重发。

休息时仅按可信 @ 选定回话序号，正文使用该条发言的绑定身份。未 @、唤醒冷却、语音及生图权限继续按休息分支判定。回归见 qq_group_runtime_v042137_test.dart。

群冒泡按群授权，清醒时按设备作用域和日期抽一次，每日 35%，单日全局最多一次。

+472 群插画和涂鸦先确认带图消息再发余下配文。群冒泡仅参考手动重置后的本群最近四条，静默和生成期间插话仍看实际收取记录。回归见 qq_group_runtime_v042137_test.dart。

群点歌解析无法识别输入时交回正常群消息处理。链接申请显示对应来源，保留副歌、音高、清唱等选项。申请是否获批与歌曲是否制作成功分别判断；恢复制作后仍须有实际成品和原群有效回执。相关回归见 qq_singing_requests_test。

+560 泛点歌列出有效成品。同群同人的临时歌单可接短歌名。按歌名点播沿用版本判定，原调已删时可命中保留的移调版。

+561 群友申请默认只写点歌卡，App 不再自动提醒或写代发的同意对白。本人选曲或换链接并确认后入队。原请求签名用于群内追问，确认音源签名用于合并同版本，原群、点歌者、回复时限与送达回执仍独立。回归见 qq_singing_requests_test。

## +572 群聊收藏

群友明确说存图时仍受自动收集开关、可收藏内容和原图核实约束。qq_vision_review.dart 负责同群近期图片、引用及发送者定位。qq_sticker_collection.dart 核原图摘要、识图结果和授权，qq_runtime.dart 核实收藏结果后检查待发文案。未获得原图、明确拒绝、重复或关开关的状态不能当作本次新增成功。草稿与事实冲突时限定一次自然改写。普通备份不会覆盖本机独立收藏包，升级不改开关。

回归见 [群聊执行](../../test/qq_group_runtime_v042137_test.dart)、[上下文追问](../../test/qq_context_repair_v042144_test.dart) 与 [收藏存储](../../test/collected_stickers_v042203_test.dart)。

### +609 说话人与查群

- 持续转述中的「我」沿用当前发言人，直到明确转回用户。主动话题进度和普通提炼均须遵守。具名群未找到或重名时先返回目录，不能自行换成其他群。测试见 `test/qq_archive_agent_v042139_test.dart` 和 `test/proactive_topic_evidence_test.dart`。
- 普通历史核对旧助手回复时展示其 QQ 参考出处，不能将转述作为用户事实写回。

### +610 的群名和时间范围

- “昨天蓝鲸群里说了什么”先按完整群名判断，再考虑口语后缀“群”。找不到目标或存在歧义不能随意选另一个群。换群与继续翻页分别处理。
- `QqHistoryCatalog`、`QqArchiveReader`、`QqHistoryReader` 与 `QqContextEvidence` 以用户问题约束档案的群和观测时间。关键词、引用、续读与明确工具调用同样遵守范围。回归见 `qq_scope_v610_test.dart`。
