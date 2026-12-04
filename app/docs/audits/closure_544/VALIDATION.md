# +544 审查证据与复跑入口

本轮在 `abbb6e0f` 上运行选定的测试。生产代码与已安装的 `c277a3d7` 相同。下面统计的是去重用例，重试、同一观察探针复制后再运行均只登记一次。测试的“通过”仅表示其断言符合观察。特别是新探针，其中若干断言专门用来固定现有异常。

## Flutter 与 SQLite

Flutter 3.44.9，沿用仓库锁定的依赖，离线运行。四批原有测试共 75 个文件、706 项通过；另有 7 份观察夹具，11 项观察断言。[返回审查发现](REVIEW.md)

| 批次 | 文件 | 通过 | 实际覆盖 |
|---|---:|---:|---|
| 一 | 21 | 186 | 歌曲请求、音源、任务生命周期、记录播放、视频来源、分卡回执、续跑、笔记、镜头会话与愿望证据 |
| 二 | 19 | 208 | 正文通道/模型对谈、流式协议、来源与修订、世界书、夜间与主动历史、QQ 群身份和恢复 |
| 三 | 23 | 237 | 工作模式、多个委托、资料、文件/交付、MCP 游戏协议和求助、创作、相册/群聊媒体、播放与镜头控制 |
| 四 | 12 | 75 | 接管存档、备份兼容、目录交换、子进程退出后的恢复、缓存、分页、能力说明与 Android 生命周期状态 |

本轮范围内的观察夹具如下。使用测试 SQLite、临时目录与模拟平台/流式接口，测试结束自行清理数据。归档时使用 `.dart.fixture` 后缀，以免新版本默认去满足旧缺陷。后续修复时另写期望行为断言。

| 夹具 | 观察点 |
|---|---|
| [media_restore](probes/media_restore_test.dart.fixture) | 待机、交接冻结时各试一次唱歌重试；两个媒体任务共用一个数据库，回档后再放回延迟回调。前两条暴露写入边界，最后一条是正对照。 |
| [lease](probes/lease_test.dart.fixture) | 用 Completer 阻塞真实维护入口的第一项工作，在同一 SQLite 中试取同一租约。 |
| [qq_share](probes/qq_share_test.dart.fixture) | App 认领分享后运行同账号 QQ 启动恢复，再检查状态、归属与 11 分钟后的回收。 |
| [wish](probes/wish_test.dart.fixture) | 普通聊天与活动愿望提示对照；愿望首提消息与表达书签之间的中断；四种实际进度说法。 |
| [wish_queries](probes/wish_queries_test.dart.fixture) | 固定 64 条证据，记录连续调用中每一轮实际 SELECT 数和模型调用数。 |
| [qq_usage](probes/qq_usage_test.dart.fixture) | 同一条 SSE 流先送完成帧，再送 usage，对比 QQ 与读完整流的调用记录。 |
| [lens](probes/lens_test.dart.fixture) | 对真实镜头页面控制倍率完成的时机，检查选择继续后的操作状态和手动暂停后的恢复。 |

在已可运行 Flutter 测试的项目中，从仓库根目录可复跑上述 11 项：

```sh
cd app
audit_dir=$(mktemp -d test/closure544_observations_XXXXXX)
for fixture in docs/audits/closure_544/probes/*.dart.fixture
do
  cp "$fixture" "$audit_dir/$(basename "$fixture" .fixture)"
done
flutter test --no-pub --concurrency=2 "$audit_dir"
```

复跑完可删除刚才创建的临时测试目录。全程不需要用户的存档、模型包、密钥或 QQ 群。本地 Flutter 测试提示缺少 CI 注入的灵聊特效目录，相关逻辑测试仍可运行；本轮没有用它判断图像或渲染正确性。第四批首次执行时，12 个需要启动 Dart 子进程的断言因 PATH 缺 dart 失败。将同一 Flutter SDK 的 dart 加入 PATH 后，**重跑整批**为 75/75。编排新探针时修正了缺失的两个测试导入，再按归档内容重跑；这些编译问题只涉及临时夹具。

## JVM、真实输入与量化对照

- 7 组 Kotlin/JUnit 共 22 项，21 通过、1 失败。包括 VideoStoryboard、SingingPcm、SingingContentWindows、SingingMdxFft、OverlayDialogueFormatter、OverlayWindowSession 和 TtsDiagnosticEvidence。仓库版本 Kotlin 2.1.0，JUnit 4.13.2。最初尝试直接用 JVM 连带编译与 Android Service 相关的缓存/下载类，缺 Android 框架，改为跑独立运算和呈现逻辑。缓存/下载的 Android 原生用例是上次构建的 CI 证据，未计入本轮 JVM 结果。
- 另跑三组 Java 口型测试（菜菜、DeepSeek 音频与嘴型回落）14 项全通过，五组 Kotlin 悬浮/桌宠测试（位置、会话、权限、历史刷新、贴边）20 项全通过。与上段重合 OverlayWindowSession 的 2 项，合计 **54 项不同的既有 JVM 用例，53 通过、1 失败**。失败是 [TtsDiagnosticEvidenceTest 第 36 行](../../../android/app/src/test/kotlin/com/aicompanion/localfirst/TtsDiagnosticEvidenceTest.kt#L36)。另用生产 SingingPlayback 和可控平台回调比较两种顺序，明确后台开播竞态，不计入上述 54 项。
- 用真实歌曲和视频解析函数对照 16 条中文输入；用模拟 HTTP 响应的生产 SongSource 对照三组 B 站返回，媒体文件为当场合成的 AAC/MP4。关注下载成功才停止和合流音轨。[解析用例](REVIEW.md)中的语句可直接用于复核，不需要搜索真人音源。
- 用生产 SingingModelStore 读取六个小图文件，模拟其中一个已删除后重启，验证删除入口的可达性。此处估算的是残余文件数，未拿实际大模型推算空间或删除耗时。
- 采用当前 QQ 建表语句、索引和原版 pending SQL，SQLite 进度回调每 100 条虚拟机指令计一次，比较空历史查询。工作会话另用原读目录/解码逻辑和临时文件适配器对照，数字是本次读取的文件数与字节数。两者都没有换算为手机耗电或延迟。
- 复核外部工作的现场/重开文案时，提取当版持久化、即时赋值和渲染分支分别对 `delivery_incomplete`、`budget`、全部成功做三组对照。MCP 和 QQ 边界另沿生产调用链核对，没有以用户身份发送消息。
- 旧构建已有 [3972 项 Flutter、原生门禁、签名和版本核验](https://github.com/catkiss62/ai-companion-build/actions/runs/47263583834)。此次未发布新的应用包，也未重跑该次完整发布流水线。

## 原有 Flutter 用例文件

以下均在 `app/test/`。保留原名，方便按批重跑和检查真实断言。

### 第1批

```text
singing_chat_request_test.dart
singing_job_lifecycle_test.dart
singing_record_playback_test.dart
singing_song_source_test.dart
shared_video_followup_test.dart
shared_video_notes_test.dart
shared_video_panel_commit_test.dart
shared_video_source_test.dart
shared_video_task_test.dart
video_card_delivery_v042296_test.dart
video_review_v042295_test.dart
lens_memory_test.dart
lens_session_test.dart
companion_wish_lifecycle_test.dart
wish_agreement_test.dart
wish_exchange_evidence_test.dart
wish_mechanism_v042105_test.dart
wish_review_v042295_test.dart
wish_self_disposition_test.dart
wish_source_clock_v042104_test.dart
shared_wish_upgrade_test.dart
```

### 第2批

```text
final_reply_route_v04241_test.dart
third_channel_public_relay_test.dart
third_channel_network_v042152_test.dart
third_channel_chat_v042149_test.dart
model_dialogue_dynamic_channel_test.dart
model_dialogue_memory_v042114_test.dart
conversation_source_store_test.dart
memory_revision_continuity_test.dart
world_book_history_policy_test.dart
world_book_provenance_growth_test.dart
proactive_source_fence_g3_test.dart
proactive_night_v042142_test.dart
dream_source_continuity_test.dart
deepseek_prompt_cache_shape_v04189_test.dart
qq_speaker_identity_v042145_test.dart
qq_recovery_v042148_test.dart
qq_participation_v042149_test.dart
qq_reply_channel_v042136_test.dart
qq_presence_v042223_test.dart
```

### 第3批

```text
work_mode_v042244_test.dart
work_batch_v042252_test.dart
work_chat_v042233_test.dart
work_research_v042235_test.dart
work_interaction_test.dart
work_image_selection_v042245_test.dart
commission_workspace_v042231_test.dart
cedar_end_to_end_state_machine_v04182_test.dart
cedar_game_hall_protocol_v04174_test.dart
cedar_request_recovery_v042129_test.dart
cedar_task_commit_v042104_test.dart
cedar_puzzle_mode_test.dart
creative_workspace_test.dart
creative_delivery_test.dart
creative_integrity_test.dart
creative_visual_review_v042173_test.dart
qq_media_quality_v042173_test.dart
lens_controls_test.dart
speech_presentation_owner_v042121_test.dart
deepseek_presentation_owner_v042157_test.dart
tts_playback_queue_test.dart
playback_owner_v042104_test.dart
room_motion_frame_lifecycle_test.dart
```

### 第4批

```text
android_lifecycle_status_test.dart
snapshot_process_recovery_test.dart
snapshot_directory_swap_test.dart
snapshot_archive_contract_v0411_test.dart
snapshot_archive_limits_test.dart
snapshot_cache_janitor_test.dart
sqlite_settings_backup_v04255_test.dart
portable_snapshot_v04256_test.dart
creative_snapshot_retention_test.dart
memory_browse_pagination_test.dart
memory_page_pagination_test.dart
capability_help_page_test.dart
```
