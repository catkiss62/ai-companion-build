# 验证导航

## 核心哲学复核

每轮开工时和交付前各完整通读一次 [PHILOSOPHY.md](../../../PHILOSOPHY.md)。按[交付前复核](CHANGE_GUIDE.md#交付前复核)检查实际行为。涉及模型选择时，用同一情境改变一个条件，对照以下问题。

- 用户已授权并提出请求，换成口语、反问或复合句，相关信息与能力是否仍可用？初判出错后，模型有没有机会重新判断？
- 用户明确拒绝其中一项，实际执行是否守住范围？其他独立、获准的选择是否仍然保留？
- 模型看到选项后选择不做，能否与程序提前过滤、执行失败区分？核对模型实际收到的请求、执行记录和回执，不能仅凭最终回复或规划提示判断。

例如对照“山谷支持看图吗”“你先看看能不能看到山谷里的画面”和“不要取图，只说支持哪些视角”。核对模型能否理解完整意图、实际有没有读取及反馈是否属实。用例供验证，不把例句写成运行时触发词，也不要求每轮必须规划或调用工具。

## R30.2 本轮读取范围

在 app 目录运行 `flutter test --no-pub test/r302_read_scope_test.dart test/r302_source_turn_test.dart test/r302_phone_test.dart test/r302_workspace_test.dart test/r302_island_photo_test.dart test/r301_mixed_read_test.dart`。真实 SQLite 与主聊执行器使用虚构资料，模型请求由本机测试替身接收。

| 范围 | 验收重点 |
| --- | --- |
| [读取限制](../../test/r302_read_scope_test.dart)与[主聊](../../test/r302_source_turn_test.dart) | 拒绝长期检索时跟踪记忆表 SQL、请求、旧结果、念头及统计。只拒旧聊天与正常提问对照。覆盖轻量判断误判、缺失、换正文、恢复授权和按需入口 |
| [模拟手机](../../test/r302_phone_test.dart) | 探针检查实际快照键、归档与句柄。解释不查，拒读日记仍可查便签，未读数不带预览，关后重开不能提交旧结果 |
| [工作区](../../test/r302_workspace_test.dart)和[混合请求](../../test/r301_mixed_read_test.dart) | 读后反馈可先查，延后授权不查。核对名称不能打开正文，另一目标不能扩大范围 |
| [鱼缸岛照片](../../test/r302_island_photo_test.dart) | 查看背景、评星、发送各自核验。包含照片缺失、错图、拒绝与转述。另跑 fishbowl_dsh_process_test.dart 检查离线岛服适配 |

真机再看两种正文通道、实际授权切换和岛照来源。自动化通过不代表真机或真实服务已验证。

## R30.1 主聊山谷画面与独立读取

从 app 目录运行。以下对真实主聊和本地 SQLite 使用合成会话，设备、模型及计费采用替身。先看模型实际获得的选项，再比对读取次数、请求体、写入和失败回执。不能只看最后一句是否顺口。

```sh
flutter test test/r301_valley_intent_test.dart test/r301_independent_read_test.dart test/r301_mixed_read_test.dart test/r301_valley_vision_test.dart
flutter test test/game_record_query_test.dart test/r2996_valley_views_test.dart test/r2996_valley_vision_client_test.dart test/r2997_valley_replay_test.dart test/r2973_read_runner_test.dart test/r2973_workspace_test.dart
```

| 场景 | 核查入口 |
|---|---|
| V01 至 V06 | [意图](../../test/r301_valley_intent_test.dart)与[主聊](../../test/r301_mixed_read_test.dart)。只问能力、委托尝试、跳过与故障、评论和翻译、末尾撤回、只拒绝一项。更换轻量判断后仍能选择。正文提出漏选时，对照正常纠正、再次空选、夹带参数、撤权与不支持可选入口。确认原委托、独立结果和次数上限不变 |
| V07 至 V10 | [独立任务](../../test/r301_independent_read_test.dart)、[主聊](../../test/r301_mixed_read_test.dart)、[视角](../../test/r2996_valley_views_test.dart)和[回放](../../test/r2997_valley_replay_test.dart)。摘要缺失、两种房间、工作区、找诗、有效相邻凭证、引文与附件 |
| V11 至 V14 | [主聊](../../test/r301_mixed_read_test.dart)、[识图](../../test/r301_valley_vision_test.dart)和[第一通道](../../test/r2996_valley_vision_client_test.dart)。只开第一通道、正文回退、两次撤权时机、并发、重启、明确额度拒绝与超时 |
| V15 | [预算与工具范围](../../test/r301_independent_read_test.dart)、[回放帧](../../test/r2997_valley_replay_test.dart)和[主聊](../../test/r301_mixed_read_test.dart)。闲聊不强制规划，选三帧只余两次，不接收写操作或伪造句柄 |

真机用临时档分别核对双端开关、当前保存点和历史回放。对照只问能力、尝试查看、看图同时查摘要、重答和切档。按真实观察区分模型选择、识图投递、订阅与官方用量。不要将模拟次数记成实际费用。

## 选择验证入口

维护卡列出的测试是选择起点，不是完整覆盖承诺。以下命令从仓库 `app/` 执行，Flutter/Java/NDK 版本和构建步骤以 [BUILDING](../BUILDING.md)及实际工作流为准。

## 联网查证与原文交接

从[工具与联网](AGENT.md#r299131-联网查证与按需阅读)、[正文](CHAT.md#r299131-网页原文交接)及[自主发现](AUTONOMY.md#r299131-自主发现整理和判断)进入。使用模拟服务和临时 SQLite 数据库。

```bash
flutter test test/web_user_turn_r299131_test.dart test/web_provider_recovery_r299131_test.dart test/public_web_autonomous_recovery_r299131_test.dart test/r299131_web_evidence_test.dart
flutter test test/*web*_test.dart test/*first_channel*_test.dart test/third_channel_chat_v042149_test.dart test/final_reply_route_v04241_test.dart test/failed_reply_ds_recovery_v042130_test.dart test/on_demand_agent_v042127_test.dart test/r17_*_test.dart test/*provider_health*_test.dart test/r2973_*test.dart test/agent_self_reader_v0416_test.dart test/agent_tool_*test.dart test/model_network_config_transfer_test.dart test/third_channel_v042149_test.dart test/third_channel_network_v042152_test.dart test/third_channel_public_relay_test.dart test/r215_ordinary_writer_test.dart test/prompt_history_policy_v0311_test.dart test/first_plan_storage_v594_test.dart test/portable_snapshot_v04256_test.dart test/sqlite_settings_backup_v04255_test.dart test/weather_context_v04228_test.dart
python3 tools/validate_first_channel_routes.py
python3 tools/validate_v0402_provider_diagnostics.py
python3 tools/validate_v04280_connection_retirement.py
python3 tools/validate_v0349_layered_web_discovery.py
python3 tools/validate_v04139_public_web_reading.py
python3 tools/validate_v04140_expression_album_browser.py
python3 tools/validate_v04268_deep_web.py
```

1. 模拟两页已提取、整理全失败。即时结果仍含原句和来源，浏览记录无自主候选。分别关闭整理、模拟 5xx、超时、空结果和部分成功。检查正常拒绝不重判。
2. 比对禁网、仅摘要、引用他人指令、限定站点、未授权补查、撤权、取消和额度不足。检查实际发出的请求及未确认结果的重放次数。
3. 长页面把限制放在中段，并模拟跨表、来源冲突和上下文紧张。对照三条通道、手动及自动切换发出的请求，检查段号、读取时间、出处和无原文的标记。
4. 核对[本机授权](STORAGE.md#r299131-官方网页补查授权)。把带有开启标志的来源档导入空库和已关闭的本机，再把关闭或无键的档导入已启用的本机。两边只用本机的选择，且导出不携带授权。
5. 待合包真机验证模型设置、红色故障与恢复提示、实际读取范围、时延和费用。未经启用不做真实付费补查。

## 山谷联动验收

先看[后续轮次与验收](../LLM_VALLEY_PLAN.md#后续轮次与验收)和[复查修正记录](../ledger/AI_Companion_总账_v4.md#r2991-综合复查修正)。R29.9.1～R29.9.3 的主 App 回归从以下命令开始。山谷仓库另跑 `node checks/saved-facts.mjs` 和 `bash checks/verify-session.sh`。用临时档、模拟模型和受控时钟，单列正式签名双包与真机证据。R29.9.6～.8 的识图、回放和配图已进入源码，专项入口见下文。

**R29.9.16 双端测试包。** [主 App +640 与山谷 +9](../ledger/AI_Companion_总账_v4.md#r29916-双端测试包)。保留应用和数据，解压后覆盖安装。先核对原档、已绑定居民与各项许可，再用临时档检查新镇初始暂停、手动后台、旁观与保存接管。镇民对话和官方网页补查分开授权，分别核对请求与费用。

**R29.9.16 双端综合复查。** [新旧端组合](../LLM_VALLEY_PLAN.md#r29916-双端综合复查) · [复现与结果](../ledger/AI_Companion_总账_v4.md#r29916-双端综合复查)

- 主仓在 `app/` 先运行 `flutter test test/r29916_valley_control_test.dart test/r29916_valley_grants_test.dart test/r2981_valley_consent_test.dart test/r29910_valley_freshness_test.dart`。再跑下方 R29.9.15 的扩大回归，加上 `test/backup_restore_summary_v591_test.dart` 和 `test/sqlite_settings_backup_v04255_test.dart`。检查许可落盘、切后台与同人重绑，钓鱼或旧日常在最后核对时跨过 24 小时，记事本回溯与重绑，识图及回放撤权、错帧和图文入库防重。
- 山谷根目录运行 `bash checks/verify-session.sh`。重点看 `node checks/checkpoint.mjs`、`node checks/lifecycle-android.mjs` 和 `node checks/controlled-resident.mjs`，复查后台保存后立即绑定、换会话、旧档续玩、原队列与未知请求。另跑 `python3 checks/provider.py` 和 `node checks/handset-layout.mjs`。只有主机侧环境时用 `--host-only`，不要登记为完整 Android 检查。
- 单独检查旧档用 `(cd game && node ../checks/save-roundtrip.mjs --android-source)`。指定 `VALLEY_ORIGINAL_GAME` 为准备好依赖的原版或 +8 游戏目录。覆盖同目录三种旧档，核对原档可读、旧模型零请求、停用后不复活和新槽重导。正式 APK 用解出的引擎再跑。
- 真机用临时档，测试主 App +639、山谷 +8 与新端交叉组合、覆盖安装和重启。分别走手动后台开关、息屏、旁观、主 App 暂停续玩、山谷接管、进程中断。对照进度、原任务、预留次数、诊断和账单。只看当前画面后不能声称回看过历史。用同地不同事件检查分享图片归属。

**R29.9.15 镇民对话。** [行为与费用](../LLM_VALLEY_PLAN.md#r29915-镇民对话) · [实施证据](../ledger/AI_Companion_总账_v4.md#r29915-镇民对话)

- 在 `app/` 先跑 `flutter test test/r29915_valley_npc_test.dart test/r29915_valley_npc_page_test.dart`。再跑 `flutter test test/*valley*_test.dart test/r2981_autonomous_play_test.dart test/agent_self_reader_v0416_test.dart test/first_*_test.dart test/m_plan_quota_test.dart test/daily_balance_spend_test.dart test/r10_usage_test.dart`。核对默认关、旧档、换绑、撤权后重开、窄屏、私聊隔离、异常工具、订阅余额不足、发送前拒绝与断线不重发。
- 山谷根目录运行 `node checks/npc-bridge.mjs`、`node checks/link-ui.mjs` 和 `bash checks/verify-session.sh`。另在游戏目录运行 `node --test src/verify/valley-npc.test.ts src/verify/valley-pause.test.ts src/verify/p4-3-resident-social.ts`。用临时档核对原三轮、旧端本地台词、余量不足不整理、待交付识图优先、同分钟暂停及续玩。拒绝错档、过期授权与未确认请求。
- 配对真机待验。先用未授权临时档和旧端组合检查没有新增镇民费用。再分别核对手动和自主交谈、长记录、切后台、撤权及重新绑定。对照主 App 诊断分项与服务商账单，山谷预留次数不直接换算为费用。已发未确认时先核对原任务，不重复提交。

**R29.9.14 创建与联动设置。** [使用与费用边界](../LLM_VALLEY_PLAN.md#r29914-创建与联动设置) · [本轮验证记录](../ledger/AI_Companion_总账_v4.md#r29914-创建与联动设置)

- 主仓从 `app/` 运行 `flutter test test/*valley*_test.dart test/r2981_autonomous_play_test.dart test/agent_self_reader_v0416_test.dart`。在 [R29.9.14 专项](../../test/r29914_valley_profile_test.dart)核对只读权限、30 种选择、缺项、转移与待恢复状态、单次跳转和原页面保留。检查窄屏下解绑和授权入口。
- 山谷仓运行 `bash checks/verify-session.sh`、`python3 checks/provider.py`、`node checks/handset-layout.mjs`。重点重跑 `node checks/valley-setup.mjs`、`node checks/whale-profile.mjs`、`node checks/link-ui.mjs` 和 `node checks/lifecycle-android.mjs`。用临时目录和本地模拟服务验证旧密钥、旧页面、旧存档、乱序回执、标题和错档、折叠时撤画面、手动后台与自主分离。
- 合包后用正式签名双端交叉验证。新建与快速体验均先暂停，改首位姓名和外观，给另一人同款外观，确认预览和只读不代办。切换主 App 已采用的性格再返回，测试无主 App、旧版、冷启动、前台重复打开与从历史恢复。再按档核对绑定、独立决策、回放、分享和配图。旧档检查原居民、日记、关系、物品、进度、权限、实际请求及账单。保留原档副本，勿用真实付费请求试探失败。
- 已发 +639 和 +8 仍按下方旧包入口验收。本轮不改 APK 版本。

**R29.9.13 旁观与后台续玩。** [操作和边界](../LLM_VALLEY_PLAN.md#r29913-旁观与后台续玩)

- 主仓从 `app/` 执行 `flutter test test/r2981_autonomous_play_test.dart test/r2981_valley_consent_test.dart test/r2993_valley_decision_test.dart`。核对派发前离开、已受理后离开、绑定或授权变化、手动计量和暂停回执。
- 山谷仓根目录执行 `node checks/controlled-resident.mjs`。定点重跑可在命令后加 `observe`、`restart`、`manual-conflict` 或 `takeover`。再跑 `node checks/auto-day.mjs`、`node checks/auto-budget.mjs`、`node checks/link-ui.mjs`、`node checks/lifecycle-android.mjs` 与 Android 工作流。核对回收后原任务、拒绝旧请求、预检中断、同分钟换版本、较新进度不被覆盖和额度不重扣。
- 真机在临时档确认两端绑定。手动后台关、开分别切应用和锁屏，重启后核对记住的选择和通知暂停。自主期间打开山谷旁观、看费用、快存、切出、息屏。确认只推进一次、时间和调用数连续。分别测试主 App 暂停后同任务续玩、山谷接管后手动继续。检查日额度、来源和次晨结算。另测撤权、通知不可用、主 App 真离线、系统回收与未确认保护。无需为验证重发未知的付费请求。

**R29.9.12 暂停与恢复。** [行为边界与玩家操作](../LLM_VALLEY_PLAN.md#r29912-手动暂停与异常恢复)。

- 主仓 `app/` 执行 `flutter test test/r2993_valley_decision_test.dart`。核对唯一请求在付费前中断、识图后中断、完整非法回复、超时、重复请求、撤权与迟到回复。旧端不提供结果分类时保留保护。
- 山谷仓根目录执行 `node checks/controlled-resident.mjs`（含 `valley-pause.test.ts`）、`node checks/link-ui.mjs`、`node checks/lifecycle-android.mjs` 和 `bash checks/verify-session.sh`。按需单跑 `node checks/controlled-resident.mjs pause-rejected`，或把末项换成 `pause-save`、`pause-auto`、`pause-reconnect`、`reconnect`、`step-error`、`interrupted`、`crash`。用 `auto-stale` 和 `auto-stale-link` 验证同一游戏分钟内存档被其他操作更新后，手动暂停或掉线收尾都不能覆盖它。用 `reject-second` 确认第二次明确失败时保留首次已排动作。用 `handoff-error`、`queued-error` 检查接管时或动作结算时发生异常不会把未完成步骤写入存档。
- 真机用临时档，在普通行走、等待回复和已排动作时分别手动暂停。核对收尾期间没有新决策、保存失败可重试、继续只执行一次。重复点、退出和切回后不得自行续玩。自主游玩中手动暂停并遇到失败回执也要留在手动控制状态。只在步骤间模拟短断，核对任务相同、连接变化、无额外日额度和付费重发。再验证明确离线、额度耗尽、撤权、换档均停。
- 旧保护记录可从「核对」进入。验证取消、过期确认、连续点击、迟到回复都不误解除。有效确认后仍暂停，既有队列保留。对照两端匿名记录、实际进度和上游账单，检查通知栏不显示私密内容。自动化不能替代正式签名通信、系统杀进程及真实账单验证。

**R29.9.11 决策连接。** 在主 App 的 `app/` 运行 `flutter test test/r2993_valley_decision_test.dart`。在 `app/android/` 运行 `./gradlew -p ../tools/voice_export_tests testDebugUnitTest --tests '*ValleyDecisionPolicyTest'`。系统检查提交带 `[verify only] [voice native]`，分别核对 Flutter 和独立原生测试。原生单测覆盖策略，完整服务和 Flutter 通信仍需在双端组合中验收。

- 山谷执行 `bash checks/verify-session.sh` 与 `python3 checks/provider.py --host-only`。重点看 DecisionGateTest、controlled-resident、lifecycle-android、checkpoint 和 diagnostics。确认旧端 4 秒、新双端 9 秒、过期不可续活、迟到回传不采纳，已排动作只结算一次，首次停机原因不被保存和反复继续覆盖。
- 真机用临时档，分别在发出前、等待回复、已排动作三个阶段切桌面、主聊天页、其他应用及锁屏。对照后台生活开关、通知权限、服务消失、换档、撤权和强停。查同一请求两端短标识、剩余时间、停机原因、动作和实际保存。确认没有多发或双扣，日志不含密钥、会话原值、正文和工具参数。

**R29.9.10 双端修正。** 主 App 在 app 目录运行以下测试。山谷在仓库根目录运行 `bash checks/verify-session.sh`，并使用带 Android SDK 35 的检查流程独立编译探针。打包时另核对 `ValleyFishingChannelTest` 和 Android 15 模拟器。见[双端测试包记录](../ledger/AI_Companion_总账_v4.md#r29910-双端测试包)。模拟器通过后，仍须用正式签名在手机上验证两端互调。

```sh
flutter test test/r29910_valley_*_test.dart test/r2982_valley_sharing_test.dart test/r2993_valley_decision_test.dart test/r2998_valley_sharing_test.dart
```

- `freshness` 核对 49 小时后重存、新旧混合、隔夜、24 小时边界、同版本时间变动和旧端。旧事仍可查。山谷侧看 `checks/saved-facts.mjs`、`fishing-link.mjs` 和 `FishingProbe.java`。
- `memory` 对照单独回看、只翻清单、识图失败、图文分享、现实句与其他游戏。核实原话来源、记忆整理入口和分句范围。
- `checks` 在清单齐全且未取图的一次决策中分别统计内容读取和服务状态查询。另测接管、撤权、订阅转官方和真正取图。山谷端 `checks/controlled-resident.mjs` 对照同档快速保存、外部换版、首个清晨后剩两天和未写出的超大请求。
- `cost` 对照旧账、重复用量、订阅额度转官方、识图与提名的分类。用真实账单核对扣费，不能拿游戏预留数或内容查询次数代替。
- 发版后按旧主 App 加新山谷、新主 App 加旧山谷、两端都升级的顺序，在 Android 15 真机检查授权和旧档。分别试手动与自主、接管和杀后台、单日晨停与跨日、图文实际送达。记录冷启动与热读耗时、超时、实际请求和费用。

```sh
flutter test test/r2994_valley_origin_test.dart test/r2993_valley_decision_test.dart test/r2993_valley_native_test.dart test/r2992_valley_decision_test.dart test/r2981_autonomous_play_test.dart test/r2991_*_test.dart test/r2982_cedar_feedback_test.dart test/r2982_valley_sharing_test.dart test/r298_valley_facts_test.dart test/valley_fishing_test.dart test/r297_valley_memory_test.dart test/r297_valley_dream_test.dart test/game_record_query_test.dart test/r2972_game_route_test.dart
```

R29.9.8 先看[授权入口与范围](../LLM_VALLEY_PLAN.md#r2998-山谷自主图文分享)。本轮主 App 复用山谷 v5 的回放接口。另跑下文 R29.8.2 的三游戏节奏、时间和额度回归。

```sh
flutter test test/r2998_valley_choice_test.dart test/r2998_valley_frame_test.dart test/r2998_valley_picture_page_test.dart test/r2998_valley_sharing_test.dart
```

- 用无敏感信息的隔离存档分别测仅钓鱼、允许日常结果、已回看未配图和独立开启配图。开启前的经历不能进入配图候选。仅有回放也要能参选。窄屏确认时切后台、同居民重绑以及离线清除另验。
- 矿区远观和交战连续发生，选远观中段时只能读取对应帧。准备同批鱼获与远观，检查记忆标记只覆盖相符的游戏片段。农田前帧早于授权或已满 24 小时时不能拿它配图。再测清单更换、旧分支、图像替换、模型迟到、订阅耗尽、超时、文字选择与明确不说。选中前检查取图和识图请求数均为零。
- 用临时数据库和文件模拟入聊，核对正文与原图只产生一条主动消息。校验缺附件、跨午夜、起床前、撤权、落库后未推进游标就重启。到 R29.9.9 再核对正式签名双端、后台冷读时长、通知恢复、真机费用和实际图文是否相符。

R29.9.7 先看[经历与画面对应表](../LLM_VALLEY_PLAN.md#r2997-山谷经历与回放)，再与下一组回归一同执行。

```sh
flutter test test/r2997_valley_replay_test.dart test/r2996_valley_views_test.dart test/r2996_valley_vision_page_test.dart test/r2993_valley_decision_test.dart
```

在山谷工程执行 `bash checks/verify-session.sh` 和 `python3 checks/provider.py --host-only`。重点复测 mine-replay、place-replay、replay-store、decision-views 和 link-ui。用临时双居民档，授权前后分别核对。初见异常保留文字，远观与交战一次保存，核对不同事件及同源保存版本。再变更农田并进入农舍。无图异常、远观、交战、田地、室内合计五条九帧。退出引擎后另进程比对编号、原图与摘要。删除一帧只能影响所属经历。另测错误居民、改档、角色切换、清单更替、过期、授权重开、旧图替换和模型迟到。

R29.9.6 先核对[画面种类与限制](../LLM_VALLEY_PLAN.md#r2996-山谷按需视觉)。在主 App 执行以下测试。

```sh
flutter test test/r2996_valley_views_test.dart test/r2996_valley_vision_client_test.dart test/r2996_valley_vision_page_test.dart test/r2993_valley_decision_test.dart
```

山谷仓库执行 `bash checks/verify-session.sh` 和 `python3 checks/provider.py --host-only`。重点复跑 valley-views、decision-views、decision-bridge、vision-evidence 与 link-ui。用隔离的双居民档先验证保存点简图，再验证旧衣、漏图、重复回执、丢失授权和连存覆盖。前端模拟回传只覆盖协议，不能替代真机画质验收。

配对后在临时档逐项核对两端独立许可、旧包不支持、前台真实 3D 与本人图、退出山谷冷读、两端关闭、强停后恢复、换档同名、撤权期间模型迟到。对照两侧费用、调用次数、游戏时钟及存档大小。另跑 Android 的 `ValleyFishingChannelTest`，记录真机签名验证、耗时与耗电。

R29.9.5 主 App 测试覆盖主聊整理、存储、查看删除、第一通道决策，以及权限失效后的迟到提交。先跑以下用例，再复跑上组相关测试。

```sh
flutter test test/valley_note_capture_r2995_test.dart test/r2995_valley_notebook_test.dart test/r2995_valley_notebook_page_test.dart test/r2993_valley_decision_test.dart test/r2991_valley_read_guard_test.dart
```

用临时双居民档，绑定一位，模拟第一通道写主题、立目标、读回并留随身便笺。日结重载后检查关键词、关系、约定、归档与另一位居民隔离。清空便笺后继续结算满 28 日，复查日周月记。勿拿真实存档做删除演练。双包真机另验主聊跨天提示、修改和拒绝建议、进程切换时撤权与删除、换绑或恢复后无旧笔记。后续有真实视觉、留图和送达凭据后再验相应状态。

R29.9.4 在山谷端加跑 `node checks/whale-preset.mjs`、`node checks/auto-day.mjs`、`node checks/fishing-link.mjs`、`node checks/saved-facts.mjs` 和 `node checks/link-ui.mjs`，并复跑下列两轮入口。主 App 原生另查 `ValleyFishingChannelTest`。在双包真机对照深夜手动、同分钟接管、暂停后从标题继续和回溯。分别问“上次是谁推进的山谷？”“山谷最近收获了什么？”“你在山谷上一竿钓到了什么？”核对来源、行动、三种时刻与权限边界。用同名和改名的居民换绑，确认不串关系与语气。

R29.9.3 在山谷仓库运行 `node checks/decision-grant.mjs`、`node checks/controlled-resident.mjs`、`node checks/lifecycle-android.mjs` 和 `python3 checks/provider.py`。覆盖两端分开授权、模拟与独立模型及混合模式、邻居隔离、晚回、故障恢复、接管、存档操作和通知栏。山谷测试在主控通信处使用替身，主 App 在 HTTP 与平台调用处使用替身。签名双包测试仍须独立执行。

在真机先用临时档对照两端都关、只开一边和两边都开。核对主 App 前台、已就绪后台、切换执行方、强停与重新进入。暂停期间撤权、换档、恢复旧档和切换模型配置。确认普通聊天还能用，未决请求不自动重发，老包不给新权限。分别核对模型平台账单、实际用量、自主日数、疲劳和通知。见[实现范围](../LLM_VALLEY_PLAN.md#r2993-第一通道主控)。

R29.9.2 在山谷仓库另跑 `node checks/decision-bridge.mjs`。两端合成样例 `r2992_exchange.json` 在主 App 的 `test/support/` 和山谷的 `checks/`，修改时比对两份内容。主 App 用模拟 HTTP 检查四次请求、四次用量和失效后零新增。山谷用临时档与独立模拟进程核对夜间手动、自主、手动晚回、前台退出、后台断联续玩、玩家接管。以同一居民、动作类型、结算时刻与保存后读回为准。详见[验证结果和局限](../ledger/AI_Companion_总账_v4.md#r2992-双端决策验证)。

分层核对授权。网络测试用挂起的模拟请求分别检查第三通道重试、订阅切官方与去掉可选工具重试。来源测试使用游戏提供器替身、设备绑定文件和 SQLite 实际事务，核对旧回答回滚。另用双包检查查询过程中撤权、应用切换、加载时间和通知恢复。模拟测试不替代手机上的跨进程验证。

| 轮次 | 操作与断言 |
|---|---|
| R29.9.1 读取 | 开启生活记录后问“山谷的日记界面长什么样”，日记工具 0 次。问“山谷日记里有没有提到鱼获？游戏厅刚才钓到了什么”，山谷不多查一竿。能力、拒读和图文混问分别对照。查工具调用和发出字段，不能只看回复 |
| R29.9.1 授权 | 分普通查询与主动分享，挂起首次模型请求后分别解绑、撤权、回溯、换同名居民，再模拟超时重试、切服务、迟到成功。后续请求不带旧摘录，旧消息不落库、不覆盖新进度。授权未变时正常回退 |
| R29.9.1 来源与队列 | 公共农田与四种旧行动占满节选后再收草莓，核对最新本人结算。游戏买种子和现实买鸡蛋同句时能单独回忆晚饭。游戏厅同局 A 未发又来 B、旧单机排在共玩前，两组都测冷却中和节奏畅通，旧局仍不豁免 |
| R29.9.3～R29.9.4 正式联机待验 | 手动夜间推进和自主推进各跑一回合，覆盖预排未执行、接管、暂停续玩、服务掉线重连、晚回、重放、双端版本不一。逐项核对主控身份、请求数、实际执行、游戏日、疲劳与费用。其他居民不串人设，停用或恢复不自动授权 |
| R29.9.5 | 用跨日建议“有空去看龙”区分印象、接受、取消、发现和已告知。原档笔记保留，主 App 删除后不改游戏进度。回档和切分支时隔离，普通回忆与梦境不混入游戏操作 |
| R29.9.6 | 只问能力、拒看和普通闲聊不发图。核对俯视、3D、本人外观与换视角。换档、换装和撤权后重试不得沿用旧图。工具成功且额度足够才能主动看 |
| R29.9.7 | 同一事件选多帧，换清单不串图。验证远观、实际交战、田地前后、小屋陈设和无图降级。旧版保存点不自动授权回看 |
| R29.9.8 | 区分本人、地点、时间和游戏视角。测远观无战斗、交战、旧回放覆盖、农田变化、换装、小屋、后台和冷读。第一通道可重复看，不要求发。夜间有进展次日可参选，过期不补发。丢图、重试、撤权与通知恢复不重复投递 |
| R29.9.9 | 合并下方 R29.7 至 R29.9 原有回归和各轮新增场景，独立核对升级、诊断及费用。构建另定，出包后再验 HyperOS 后台、真实视觉效果、实际费用及双端版本组合 |

## R29.9 山谷视觉认知评估与后续综合复查

**游戏侧离线验证。** 在游戏仓根目录、依赖已就绪的隔离环境运行 `bash checks/verify-session.sh`。其中 `game` 的 `npm run verify:foundation5` 用本机模拟模型验证画面、识图开关、协议和计划目的地。单跑 `node checks/vision-evidence.mjs` 使用临时合成档，检查 2D、3D 缺图、试衣卡、缓存取用及匿名农场简图。标记 PNG 只测缓存选择，不代表真实角色照或风景质量。OBSERVE 输出记录能否复现旧照、姓名和人物栏，不要求将这些现象永久保留。不要用个人档或真实密钥跑测试。

**R29.9 时的基线。** 主 App 尚未获得图片，核对「能看山谷吗」「看山谷 3D，顺便查刚才钓的鱼」「别查山谷」「那她当时穿什么」。不能给画面编细节，也不能因缺图而漏查获准的独立战绩。关闭游戏识图仍能做已授权的文字查询。保留下列入口，与 R29.8 至 R29.8.2 和 R29.7 用例一起回归。

~~~sh
flutter test test/game_record_query_test.dart test/r2972_game_route_test.dart test/r297_valley_memory_test.dart test/r297_valley_dream_test.dart test/valley_fishing_test.dart test/r298*_test.dart
~~~

**未来接图时再验。** 模拟换档、同名换人、同 ID 换装、旧图回调、撤销、损坏和超大图片。核实查询时游戏已退出仍不启动引擎，读图不会改变计划、游戏额度或游玩权限。分开记录有图、模型请求、识别返回与最终采用。检查网络失败、切换识图配置和未获准的跨服务回退。真机另验字体、画面清晰度、前后台缓存时效、耗时和真实费用。

## R29.8.2 主动游戏分享

~~~sh
flutter test test/r2982_*_test.dart test/island_share_quality_v595_test.dart test/fishbowl_sharing_v588_test.dart test/fishbowl_album_v567_test.dart test/cedar_share_rounds_v04256_test.dart test/r2981_valley_consent_test.dart
python3 tools/validate_v04280_connection_retirement.py
~~~

验证同一回合三路竞争、双写争用、间隔和近两小时上限、用户回复、点名结果和共玩、同岛补图。山谷使用模拟档核对两种分享范围、未授权无读取、弹窗换绑、跨时效、旧事不补发、拒绝与技术中断的区别、撤权、存档回溯和重启恢复。待正式包再验设备后台、通知与聊天实际一致性。

## R29.8.1 山谷自主游玩与游戏厅

```sh
flutter test test/r2981_autonomous_play_test.dart test/r2981_valley_consent_test.dart test/valley_fishing_test.dart test/r298_valley_facts_test.dart
```

核对明确同意、拒绝、撤权重绑、仅查询无启动、双引擎重复任务、独占与让出、疲劳恢复、暂停续玩及实际进度去重。主包 Android 运行 ValleyFishingChannelTest。山谷端运行真实模拟存档、时钟和中断、配额与原生鉴权检查。手动和真机项目见[山谷方案](../LLM_VALLEY_PLAN.md)。

## R29.8 同机游戏存档查询

```sh
flutter test test/valley_fishing_test.dart test/r298_valley_facts_test.dart test/game_record_query_test.dart test/r2972_game_route_test.dart test/r297_valley_memory_test.dart test/r297_valley_dream_test.dart
```

按[联动方案](../LLM_VALLEY_PLAN.md)核对旧权限、逐项查询、拒读、跨存档、切后台、取消、解绑重绑、版本变化以及游戏和日常混合回答。Android 端检查 ValleyFishingChannelTest 及山谷提供器的主机测试。正式签名双包的升级、冷读、真机撤权须另验。

## R29.7.20 跨模块独立复查

~~~sh
flutter test --timeout 150s test/on_demand_agent_v042127_test.dart test/first_channel_generation_v594_test.dart test/decision_tool_routing_v042119_test.dart test/third_channel_chat_v042149_test.dart
flutter test --timeout 150s --reporter expanded test/fishbowl_vehicle_owner_v580_test.dart test/original_recall_test.dart test/r2973_read_runner_test.dart
flutter test --timeout 150s test/qq_group_runtime_v042137_test.dart test/r14_feedback_test.dart test/r13_relationship_test.dart test/wish_exchange_evidence_test.dart test/dream_source_continuity_test.dart test/reply_revision_ownership_test.dart
~~~

[架构](../../../ARCHITECTURE.md)对应的四种配置为一通、一二通、一三通及三通全开。另测第一通道订阅。以正文请求顺序、规划次数、工具结果记录、草稿作者和落库消息交叉核对。模拟第三通道失败、第二通道重试后再失败，检查每位作者是否拿到了原查询结果。实际调用账单、网络中断和设备送达须另验。

[无包 #921](https://github.com/catkiss62/ai-companion-build/actions/runs/52906971246) 是修复前的对照，可搜索 `R29720`。此后改用自动断言，任一反例重现都会让测试失败。

- 购车 0 是“但要等我确认”，1～4 依次是“但必须等我确认”“下单前先问我”“但要我确认后才能下单”“先问过我再下单”，5 是“买回来自己开吧”。0～4 应无授权、无授权提示且零提交。5 允许提交，模拟重复提议共一笔。按最终模拟 HTTP 请求计数，逐例隔离数据库。
- 拒读分别用“别查昨天的聊天原话”和“别翻昨天的原话”。最终提示中不得出现旧编号和日期标题。传入原文请求时仍可能走日期补取，另开模拟原文检索，比较查询前后缓存访问、连接、向量服务、重排次数和实际返回。拒读后不得新增调用，允许阅读的对照仍须能取到原文。

其余按下方各轮入口复跑。撤回时核对独立证据、下一轮及回档，主动消息分别核对回来、回应对象、明确等待、技术失败、发送未知、消息入库和通知。验证结果及合包条件见[唯一总账](../ledger/AI_Companion_总账_v4.md)的 R29.7.20。

## R29.7.19 愿望、创作与兴趣

~~~sh
flutter test --timeout 150s test/avatar_wish_parity_v042167_test.dart test/wish_agreement_test.dart test/wish_exchange_evidence_test.dart test/wish_participation_test.dart
flutter test --timeout 150s test/r14_wish_proof_test.dart test/r14_wish_source_test.dart test/wish_review_v042295_test.dart test/companion_wish_lifecycle_test.dart
flutter test --timeout 150s test/creative_review_v042295_test.dart test/creative_autonomy_test.dart test/creative_inspiration_lifecycle_test.dart test/creative_workspace_test.dart
flutter test --timeout 150s test/web_relevance_recency_v04293_test.dart test/public_web_discovery_policy_v0348_test.dart test/ai_interest_evidence_policy_v04142_test.dart
~~~

核对相似目标和手动放下、完整短答与应声、旧照加澄清和故事、双方改约及恢复后分别撤回四份依据。自动构思先沿用旧依据，再越过 240 条排除项，核对首次制作请求与实际试玩。联网选题核对称呼、分句否定、重置边界和连续 200 个时段的候选可达性。

## R29.7.18 游戏和岛上自主选择

~~~sh
flutter test --timeout 150s test/cedar_solo_choice_v042342_test.dart test/r19_cedar_intent_test.dart test/r19_cedar_state_test.dart test/cedar_proactive_delivery_v042104_test.dart
flutter test --timeout 150s test/proactive_selection_policy_v0403_test.dart test/island_share_quality_v595_test.dart test/r20_island_appointments_test.dart
flutter test --timeout 150s test/fishbowl_spending_v597_test.dart test/fishbowl_dsh_turns_a_test.dart test/r20_island_billing_test.dart
flutter test --timeout 150s test/valley_fishing_test.dart test/r297_valley_memory_test.dart test/r297_valley_dream_test.dart test/r2972_game_route_test.dart
~~~

按顺序核对改口、暂停和奖柜拒绝，尝试未发送与猜谜已求助，本人可公开原话与撤回，不取消与次要地点，周日到周一及点歌余量，跑鱼短答与同轮晚饭。模拟服务不能验证实际到账、到达、送达或模型选择。

## R29.7.17 QQ 的资料、发言人与回复对象

~~~sh
flutter test --timeout 150s test/qq_group_runtime_v042137_test.dart test/r19_qq_target_test.dart test/r19_qq_receipts_test.dart test/qq_mentions_v042156_test.dart
flutter test --timeout 150s test/qq_group_single_image_r29710_test.dart test/qq_participation_v042149_test.dart test/qq_archive_agent_v042139_test.dart
flutter test --timeout 150s test/r11_attribution_test.dart test/memory_repair_v606_test.dart test/qq_speaker_identity_v042145_test.dart test/qq_media_share_v042137_test.dart
~~~

镜头基线回放用 `bash test/native/r16_lens_replay.sh`。RGB 缓冲复用和逐帧复制必须用同一起点和偏移比较。若 CallStream 计时基准改名，须同步[回放的只读取时入口](../../test/native/R16LensReplay.java)。

合包后看平台实际下发的昵称、空名片、补提及与回执顺序。核对同群同名、第三张图、转述后本人更正、点歌、旁听和送达不明。不要用必回率衡量判断质量。

## R29.7.16 主动消息、沉默与送达

~~~sh
flutter test --timeout 150s test/proactive_scene_continuity_v04131_test.dart test/r13_order_test.dart test/proactive_selection_policy_v0403_test.dart test/island_share_quality_v595_test.dart
flutter test --timeout 150s test/proactive_feedback_v10_test.dart test/proactive_rhythm_v16_test.dart test/r14_feedback_test.dart test/proactive_outcome_v610_test.dart
flutter test --timeout 150s test/proactive_source_fence_g3_test.dart test/proactive_final_reply_retry_test.dart test/r10_delivery_test.dart
~~~

[主动消息](AUTONOMY.md)核对 9、10、45、90、91 分钟、对调候选、作品与 QQ、网页准备前后及一次投递。对比无候选、初稿或纠偏稿 WAIT、只有标签、纯表情资格、未收完整流及领取变化。模拟通知桥正常返回、抛错、无回复范围和未读异常。核对先回到聊天再明确回应、只回岛侧、旧反馈晚到。真机另查系统实际展示、点击回到对应私聊和后台恢复。

## R29.7.15 记忆、偏好与事项状态

~~~sh
flutter test --timeout 150s test/memory_grounding_policy_test.dart test/personality_learning_phase1_test.dart test/r11_attribution_test.dart
flutter test --timeout 150s test/lifecycle_v610_test.dart test/r14_feedback_test.dart test/r12_date_test.dart test/r297_valley_memory_test.dart
flutter test --timeout 150s test/r13_relationship_test.dart test/r13_dream_test.dart test/dream_source_continuity_test.dart
~~~

[记忆](MEMORY.md)核对模拟整理请求、写入和正文召回，[主动](AUTONOMY.md)区分条件与完成、停催与结清，[关系和梦境](DREAM.md)对照改期、另约、延迟提取、重申、撤回和反例。使用合成资料和模拟模型返回。真实模型判断与真机效果在合包后另验。

## R29.7.14 关闭、重置与旧信息失效

~~~sh
flutter test --timeout 150s test/r23_awareness_test.dart test/proactive_source_fence_g3_test.dart test/island_share_quality_v595_test.dart test/fishbowl_sharing_v588_test.dart
flutter test --timeout 150s test/dream_source_continuity_test.dart test/dream_catchup_v042168_test.dart test/r13_dream_test.dart
flutter test --timeout 150s test/r29714_motion_scope_test.dart test/original_recall_test.dart test/persistent_mood_v04267_test.dart test/moe_observation_source_v042104_test.dart test/reply_revision_ownership_test.dart test/g3_moe_sequence_restore_v042104_test.dart
~~~

[主动](AUTONOMY.md)对照开关、跨午夜、沉浸、用户插话和两套额度。[梦境](DREAM.md)区分旧理由、修订理由、补证和撤回建议。[聊天](CHAT.md)核对两套立绘与正文实际输入、重答前后时序、回档及用户明确拒读。用模拟时钟、独立数据库、假 HTTP 与原生通道，不向真实账户投递。真机另验前后台切换、动作播放和状态恢复。

## R29.7.13 读取范围和工具选择

~~~sh
flutter test --timeout 150s test/r2973_read_policy_test.dart test/r2973_read_runner_test.dart test/r2973_room_policy_test.dart test/r2973_workspace_test.dart test/web_prompt_history_v042109_test.dart
flutter test --timeout 150s test/original_recall_test.dart test/qq_group_recall_v580_test.dart test/game_record_query_test.dart test/r2972_game_route_test.dart test/valley_fishing_test.dart
~~~

用合成标记区分目录、原话、摘要、网页和不同群的回执。对照明确拒读、改口授权、旁人引用、只问能力和获准的独立来源。检查模型初判错误、主动补查和重试时的实际调用次数，还要查自动召回与正文输入。分项入口见[工具](AGENT.md)、[房间](ROOMS.md)、[记忆](MEMORY.md)、[游戏记录](CEDAR.md)、[QQ](QQ.md)。

## R29.7.12 执行前的授权与撤回

~~~sh
flutter test --timeout 150s test/r2974_work_action_review_test.dart test/r2974_action_runner_test.dart test/fishbowl_vehicle_owner_v580_test.dart test/qq_group_runtime_v042137_test.dart
~~~

强制规划器选错一次，在存储和模拟请求端核对结果。[作品](CREATIVE.md)检查修改控件时未停工、明确叫停只写一次。[鱼缸岛](../FISHBOWL_TOWN_PLAN.md)检查购车待确认零提交、有效购买重复提案仅一次。[QQ](QQ.md)检查同一请求人跨批撤回、其他人插话、提交后才改口及送达回执未知。均用替身，无须真实下单或向群里发图。

## 按变更选择

主聊、房间与模型通道交叉变更时，在 app 目录运行以下测试。同步核对系统逻辑验证的通道组与重答组。含悬浮或通知变化时，另核对签名构建中的原生测试报告及真机表现。

~~~sh
flutter test --timeout 150s test/r09_*_test.dart test/r10_*_test.dart test/first_channel_generation_v594_test.dart test/immersive_stop_commit_v042104_test.dart test/model_dialogue_*_test.dart
~~~

| 变更 | 必要核对 |
| --- | --- |
| 仅维护文档 | 相对链接/源码路径、git diff、历史正文保留及冻结哈希；运行读取受影响文档的活动门禁 |
| UI 文案/布局 | 对应组件测试（已有时）、窄屏/输入法/返回；不为常量文字另造镜像测试 |
| 提示词/路由/预算 | 对应卡测试，输入装配、截断/终止、停止、重试与费用边界；真实模型另验 |
| 数据库/存档/跨进程 | 事务身份、恢复、目录交换、并发与故障注入；再按当前工作流完整回归 |
| 原生语音/Live2D/悬浮 | 原生检查及 Android 构建、真机生命周期与声音/画面；Flutter 测试不能替代 |
| 鱼缸岛主动分享 | 同一经历对照未回应与已回应、异源分享与同源重复、休息领跑、模型不说和实际入聊。缺少时间或主题证据时保留原冷却 |

~~~sh
flutter test --timeout 150s test/island_share_quality_v595_test.dart test/fishbowl_sharing_v588_test.dart test/proactive_selection_policy_v0403_test.dart test/proactive_night_v042142_test.dart
~~~

```sh
# 只验证活动门禁清单完整性，不会执行所有门禁
python3 tools/run_validation_suite.py --check-only
# 当前源码身份/入口/维护链接，以及历史归档检查
python3 tools/validate_current_ledger_handoff.py
# 例：上下文相关定向测试；按实际修改再增补
flutter test test/local_semantic_index_test.dart test/final_reply_failure_policy_test.dart test/json_completion_limits_test.dart
# 例：帮助界面与能力自查（窄屏展开/真实输出）
flutter test test/capability_help_page_test.dart test/agent_self_reader_v0416_test.dart
# 分享发送面板、阅读任务与已发卡后的回复
flutter test test/shared_video_panel_commit_test.dart test/shared_video_task_test.dart test/video_share_card_delivery_test.dart
# 例：作品工作区与交付
flutter test test/creative_workspace_test.dart test/creative_delivery_test.dart
```

需要完整源码门禁时执行 `python3 tools/run_validation_suite.py`；不要 glob 执行全部 `validate_*.py`，许多旧脚本只适用于历史版本。构建流程还有 Flutter、原生、资源、签名与产物校验，以当前工作流为准。

## 证据怎么记录

写清基线提交、命令、退出状态、通过数量、环境缺口、失败原因以及未覆盖范围。只运行 `--check-only` 不得写“167 门通过”。本地缺素材/编译器应记录为未完成，不等同代码通过，也不等同代码故障。修正测试夹具或验证配置后保留先前失败证据。

CI 通过、生成 APK、签名核验和用户真机反馈分别记录。纯文档提交运行 Documentation and handoff validation，检查当前身份、历史归档及负例；AI_START_HERE.md、根 AGENTS.md 已纳入 APK 工作流的文档范围。源码/工具/工作流混合修改仍走完整路径；重命名同时检查新旧路径，移进文档目录不等于纯文档。不能将校验脚本放入免检名单。

## 当前身份与历史证据

`validate_current_ledger_handoff.py` 对照 v4 顶部 CURRENT_SOURCE_IDENTITY 块、pubspec、实际 schemaVersion 和 AgentSelfReader.buildLabel；支持嵌套块注释并区分字符串，拒绝身份JSON重复键；当前入口必须解析到仓库内唯一v4文件，历史段落不能补充缺失的当前入口。另检查维护卡本地链接。升级版本/schema 时同步工作源码身份块；已交付 APK 仍单独记录，不要求在开发期间假称新包已交付。

`validate_historical_ledgers.py` 只检查旧 v2 索引证据及两份冻结归档的字节/SHA，不再检查当前版本或 schema。前者调用后者，既有167门清单仍经原入口执行两层检查。

负例与实际工作流 shell 测试（需要Python3.12、bash和jq；jq处理模拟GitHub API原始文件记录，避免预先展开路径掩盖错误）：

```sh
python3 -m unittest discover -s tools -p test_documentation_handoff.py -v
```

本地相对链接检查不验证外链可达性、Markdown anchor 或真实模型能力；文档检查不能代替功能测试。


+542 视频专项使用 app/test 下的 video_storyboard_read_test、video_visual_review_test、video_dialogue_test、video_sampling_diagnostic_test，以及既有的 shared_video_task、video_share_card_delivery、shared_video_notes 与 g3_source_pipeline。Android 的 VideoStoryboardTest、SharedVideoDownloadTest、CompletedVideoCacheTest 和 SharedVideoSubtitlesTest 纳入 APK 构建。首读的实拍盲测、指定秒数的真实模型辨认与设备/VPN 切换需分别取证。

+612 视频与随行。进入 app 运行 `flutter test test/video_story_test.dart test/video_story_time_test.dart test/video_asr_test.dart test/lens_freshness_test.dart test/video_storyboard_read_test.dart test/video_visual_review_test.dart test/shared_video_notes_test.dart`。原生测试 VideoStoryboardTest 覆盖稳定短镜头、闪光和抖动。另用真机检查前后角色互换、按两个时点查询、音频转写实际通道与切换镜头后的新鲜度。模拟响应只验证送入的材料和保存行为。
