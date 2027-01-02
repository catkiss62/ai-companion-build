# 数据库、备份与后台恢复

核对基线：2026-11-17 / +439。状态为源码入口核对，不等同真机通过。[目录](INDEX.md) · [更新规则](CHANGE_GUIDE.md)

## R30.2 本轮读取与提交校验

[数据库](../../lib/core/database/app_database.dart)沿用回复提交事务，原笔记本检查和模拟手机开关版本在同一连接复验。检查失败须回滚。拒绝检索时，查询活跃念头不解引用关联记忆。可替换的检索探针仅用于测试。沿用原有手机开关键与切换时间键，不写入新许可，不改 schema、迁移、导出或恢复流程。按基线 `9b4e9a9` 核对差异后更新[受保护文件校验](../../tools/validate_v04280_connection_retirement.py)中的数据库指纹。复跑[手机切换](../../test/r302_source_turn_test.dart)与[笔记本回滚](../../test/r2995_valley_notebook_test.dart)。

## R29.9.16 存档升级与授权失效

[读取绑定](../../lib/core/valley/valley_fishing.dart)、[分享许可](../../lib/core/valley/valley_sharing.dart)和[自主许可](../../lib/core/valley/valley_play.dart)沿用本机存储。确认期间换人、换分支或重新绑定同一人均使旧许可失效。中断回滚时核对本次写入的独立值。旧操作不能删新许可。[本机回归](../../test/r29916_valley_grants_test.dart) · [页面回归](../../test/r29916_valley_control_test.dart)

旧山谷档按同目录升级、保存退出、重启、停用、换槽重导和旧端读回核对。保留居民、关系、背包、日记与记忆。已载入但尚未开局的世界也要同步用户明确停用的设置。山谷暂停凭据只在本机任务记录中追加，不随游戏存档授权。主数据库 schema 不变。见[验证入口](VERIFICATION.md#山谷联动验收)。

## R29.9.15 镇民许可与游戏交谈记录

[游戏决策授权](../../lib/core/valley/valley_decision_grant.dart)在本机 `valley-decision-v1.db` 按需创建 `npc_consent`，不改主数据库 schema 67。独立许可绑定当前游戏决策授权，每次允许都换新凭据。关闭镇民许可仅撤该项，关闭或重新授权游戏决策会清除旧许可。换绑后旧凭据不能匹配。旧确认框的撤销不能清掉更新的许可。不要把凭据写入游戏档、备份、诊断或界面。

游戏侧沿用已有的成对交谈记录及摘要。未送出的旧记录不删除，整理失败不截断。旧档勾选不能当作同意，恢复后先核对本机绑定及真实许可。单项许可失效、已发未确认、正常结算须分开处理。[授权测试](../../test/r29915_valley_npc_test.dart) · [验收](VERIFICATION.md#山谷联动验收)

## R29.9.14 双端只读预览与旧档

[只读入口](../../android/app/src/main/kotlin/com/aicompanion/localfirst/ValleyProfileProvider.kt)检查调用方、固定请求和已采用的设置，以同一次只读查询投影两项枚举文案。转移、待恢复、非活动状态或设置缺项时不给旧值。对齐 [30 组性格组合及导航回归](../../test/r29914_valley_profile_test.dart)。不新建库，不改 schema、备份或主 App 的本机授权。山谷原档长镇名仅原样兼容到 40 字，新建与改名限 32 字。旧在线配置保留，停用须明确确认。

[双端设置](../LLM_VALLEY_PLAN.md#r29914-创建与联动设置) · [验证入口](VERIFICATION.md#山谷联动验收)

## R29.9.13.1 官方网页补查授权

[联网设置](AGENT.md#r299131-联网查证与按需阅读)可单独允许官方搜索和抓取。授权按设备保存，切换官方密钥后仍沿用本机选择。新设备缺少授权时默认关闭。普通存档、转移和模型配置都不能替用户开启或撤销。

[数据库](../../lib/core/database/app_database.dart)以 `webRecoveryConsentKey` 为准。可携带导出排除该键，导入事务保留本机值并跳过外来值。显式查询写入浏览表时只保存来源、时间与未整理状态等元数据，不把网页正文写入该表。主库 schema 67，无须转换旧档。[回归入口](VERIFICATION.md#联网查证与原文交接)

## R29.9.10 结算时间与诊断

山谷在已授权的本机投影保存每类最新结算的游戏分钟和现实时间。事件时间可信时优先使用，否则沿用首次记录时间。设置保存、同档重存和条目暂时挤出五行均不能刷新时间。旧记录无法证明时填 0。只在 v2 results 的同一游标 extras 附加 `resultTimes`。Android 校验类型与上下界，Dart 再核对行数与版本，其他主题与未授权结果不带时间。

主库 schema 仍为 67。识图匹配只保留回答分句哈希。费用仅在本机已有统计中增加固定用途标签。历史无细分时不猜测。原图附件、绑定、权限和导入规则不变。

## 入口与职责

| 入口 | 用途 |
| --- | --- |
| [app_database.dart](../../lib/core/database/app_database.dart) | schema/事务与共享状态 |
| [brain_work_fence.dart](../../lib/core/database/brain_work_fence.dart) | 事务内身份和租约检查 |
| [shared_media_lock.dart](../../lib/core/storage/shared_media_lock.dart) | 跨进程媒体互斥 |
| [snapshot_restore_coordinator.dart](../../lib/core/sync/snapshot_restore_coordinator.dart) | 日志/提交标记/目录交换恢复 |
| [recovery_orchestrator.dart](../../lib/core/maintenance/recovery_orchestrator.dart) | 恢复调度 |
| [background_main.dart](../../lib/background_main.dart) | 后台 worker 与命令服务 |

## R29.9.8 配图许可与已发图片

[配图授权](../../lib/core/valley/valley_share_pictures.dart)保存在主 App 本机，绑定日常结果分享、双端画面及回看授权。保存许可生效时的基准，避免开启后推送存量历史。缓存只保留摘要校验值、选择编号或失败后的重试时间。授权及缓存不随主档恢复。主库仍为 schema 67。

[聊天附件](../../lib/core/valley/valley_share_media.dart)先按消息编号预留资源，在聊天写入事务内验证原图摘要与来源。事务内不重新打开主库。恢复时仅把已落库的主动消息当作送达凭证。原有临时帧过期或关闭配图不会删除已发附件。验证[重启与旧档](VERIFICATION.md#山谷联动验收)。

## R29.9.7 历史帧

[回看清单与授权](../../lib/core/valley/valley_replay.dart)沿用本机识图库，另存回看许可校验值与代次，无主档 schema 变动。只读进程 v5/list 给出未过期经历，stamp 和 view 使用事件编号与从 0 开始的帧下标。当前分支和保存版本须匹配清单，历史图另有实际来源版本。只有同一次农田变化的前帧可来自更早保存点。按实际帧的长度、摘要、尺寸与解码结果验图。撤权、换档、回溯、替换和超时均不能使用迟到结果。

游戏端临时缓存最多 12 条，最长 72 小时。已关闭进程不做后台清理，过期先拒读，后续保存或撤权清除。撤销主 App 端许可不删除游戏存档。详见[清理与验收](../LLM_VALLEY_PLAN.md#r2997-山谷经历与回放)。

## R29.9.6 保存点画面

[山谷识图](../../lib/core/valley/valley_vision.dart)使用应用私有的 `valley-sight-v1.db` 保存本机授权校验值和近期请求阶段，不写入主存档。无须升级 schema。授权与绑定令牌、游戏端许可代次相关。撤权清除本机对应记录，恢复、重绑或换档须验证新旧身份。

固定 v4 接口只读 access、stamp 和 view。两包核对对方身份及签名。画面独立于游戏存档，保留当前许可下的有效投影，按存档、分支、居民、版本及图片摘要校验。单图上限 700 KiB。主 App 只在内存解码，限制分辨率。旧缓存、损坏图片、旧外观回传不能拼入新版本。诊断和总账不留图片、识图正文、凭据与私有路径。

## R29.9.5 山谷记事本

[存储](../../lib/core/valley/valley_notebook.dart)使用主 App 的 `settings.valley_notebook_v1`，schema 67 不变。单本最多 36 条，按设备绑定摘要隔离，换绑后的首次写入覆盖旧本。笔记保存短摘要，并用双向来源引用和指纹核对原聊天。正常保存不换本。恢复出的旧设置缺少本机原绑定，不能重新挂回。读时批量核验双方消息。生成任务 30 天清理后，允许仍互相匹配且未修改的原消息对继续证明既有笔记，新增仍须已完成的正式任务。

[查看删除](../../lib/features/valley/valley_notebook_page.dart)按页面快照确认，退后台收起，删除不触及原档和原聊天。事务内用当前数据库连接重验来源，只从外部读取授权与绑定，避免嵌套开启数据库事务。撤回、替换、删除和容量淘汰均更新失效标记，防止旧提案重放。

## R29.9.4 推进记录与旧包

山谷在当前绑定摘要内保存最近 24 段的起止信息。任务号、分支和权限不进入可导出的游戏档。换绑、回溯和旧档不能凭姓名或保存时间补写身份。只读接口 `v3/latest` 增加这次收竿的来源和发生时间。仅旧提供端明确不支持该路径才回到 `v1/latest`，拒绝、损坏、取消均不降级。生活记录继续单独授权。主 App [查询](../../lib/core/valley/valley_fishing.dart)复核两字段是否同时有效且发生不晚于首次保存。schema 67 不变。

## R29.9.3 居民决策

主 App 的[授权与去重](../../lib/core/valley/valley_decision_grant.dart)使用应用支持目录的 `valley-decision-v1.db`，与主库 schema 67 分开。授权关联本机绑定随机值和当前恢复范围。会话与请求只保留摘要、序号和阶段，不留游戏提示和回复内容，不随伴侣存档迁移。复验绑定、恢复代次、停用、旧会话、重复请求和换机，不能仅凭旧确认继续发包。

山谷端授权、待决标记和存档分开。保存时间更新不能清掉未决请求。另存、改名和回溯不能复制权限或让受保护居民退回原模型。中断只在当前步骤完成后保存，续玩区分已排动作与新模型请求。见[恢复步骤](../LLM_VALLEY_PLAN.md#r2993-第一通道主控)。

## 状态与边界

替换回复期间，原回合的记忆任务暂停唤醒、调度和领取。取消替换后可继续原任务。认证拒绝保留失败任务，普通网络唤醒不重放。模型与联网配置 v3 在专用导出中纳入百度搜索密钥，旧版导入保留本机值。

当前 schema67；当前身份校验已改为读取真实声明，历史 schema62 注释不再参与该项判断。写入必须在实际事务内检查主脑身份/冻结与租约。媒体长复制不能只因 TTL 过期就抢锁。恢复采用日志及数据库标记，不能任意删中间目录。

## 小改动如何落点

这类改动不是安全的纯文案小修。先画出提交前/后与进程退出点，验证幂等、锁等待、存档引用与空间限制。恢复轮询和心跳各自时钟不能随意合并。

## 回归入口

[r09_completed_reply](../../test/r09_completed_reply_test.dart) · [post_turn_suspension_v610](../../test/post_turn_suspension_v610_test.dart) · [r10_access](../../test/r10_access_test.dart) · [r10_settings](../../test/r10_settings_test.dart)

- [brain_work_fence_test.dart](../../test/brain_work_fence_test.dart)
- [snapshot_process_recovery_test.dart](../../test/snapshot_process_recovery_test.dart)
- [snapshot_directory_swap_test.dart](../../test/snapshot_directory_swap_test.dart)
- [snapshot_archive_limits_test.dart](../../test/snapshot_archive_limits_test.dart)
- [portable_snapshot_v04256_test.dart](../../test/portable_snapshot_v04256_test.dart)

上述为定位起点，不代表覆盖全部调用者。历史教训及证据见 [回归索引](REGRESSIONS.md)；执行方式见 [验证导航](VERIFICATION.md)。

人工/真机重点：导入中断/重启、磁盘不足、大媒体复制、前后台并行与主设备迁移。

+529 普通备份及旧分卷恢复的阶段记录由 Android BackupRestoreTrace 保留在应用本机，最近三次见脱敏诊断 backupRestoreAttempts。picker、confirm 含用户操作时间；中断时 atLeastMs 表示已经观测到的耗时下限。writer 是正在等待的后台租约名。

最近三次恢复的阶段计时随完整脱敏诊断导出。+531 移除备份与真机自检页面的单独导出按钮。媒体恢复锁内仅清理由恢复程序生成的、无对应恢复日志及 previous 副本的遗留附件、相册、共享媒体 staged 目录。保留活跃事务、未知路径和回滚副本。

### +610 的中断和撤回

- 正常回复后的整理遇到运行环境临时暂停时，有效持有者保留进度并退还本次尝试，退出本批。30 秒后有资格重新领取，仍须核对两条消息及原有检查点。既有失败记录不补跑。见 `post_turn_suspension_v610_test.dart`。
- `ThreadUndo` 在事项更新事务内为可重答的末轮记录至多 16 处差异及来源。撤回按逆序校验当前状态和旧来源。保留后续修改，不重放已消费或过期的提醒。未新增启动扫描或变更库结构。见 `thread_undo_v610_test.dart`。
