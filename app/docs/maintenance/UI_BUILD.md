# 界面、帮助、诊断与构建

核对基线：2026-11-17 / +440。状态为源码入口核对，不等同真机通过。[目录](INDEX.md) · [更新规则](CHANGE_GUIDE.md)

## R29.9.16 授权确认与新旧端验证

[联动页](../../lib/features/valley/valley_link_page.dart)对自主许可采用与游戏决策相同的绑定代次检查。关闭不依赖重新连通。进度显示游戏侧预留次数。保存成功后允许立即绑定，游戏循环尚未退出时不得提前确认。旧包没有新版开关时仍按本机原配置核对。

山谷源码验证和 APK 中解出的引擎均须核对旧档。区分磁盘记录、当前运行设置和独立许可。旧包兼容分支只在明确检查旧包时使用。[主 App +640 与山谷 +9](../ledger/AI_Companion_总账_v4.md#r29916-双端测试包) 已验证各自的升级证书。山谷安装与覆盖检查使用 Android 15 模拟器临时证书。正式成品覆盖安装、系统通知、息屏和实际账单均待真机验证。[验收](VERIFICATION.md#山谷联动验收) · [本轮记录](../ledger/AI_Companion_总账_v4.md#r29916-双端综合复查)

## R29.9.15 镇民开关与旧端配对

主 App [小鲸鱼山谷页](../../lib/features/valley/valley_link_page.dart)在允许游戏决策后单独确认镇民用途、资料和费用。关闭可离线进行。仅打开页面、取消、换人、切到后台不能代为授权。山谷联动页只展示上次连接状态，旧端缺字段时使用本地台词。核对[窄屏与授权测试](../../test/r29915_valley_npc_page_test.dart)、[使用说明](../LLM_VALLEY_PLAN.md#r29915-镇民对话)及[配对验收](VERIFICATION.md#山谷联动验收)。+639 和 +8 均未包含开关。

## R29.9.14 山谷联动设置入口

山谷设置按「小鲸鱼联动、存档管理、游戏设置、控制台与费用」排列。用户点「去主 App 核对联动」才通过[受保护的入口](../../android/app/src/main/AndroidManifest.xml)打开[联动页](../../lib/features/valley/valley_link_page.dart)。[原生入口](../../android/app/src/main/kotlin/com/aicompanion/localfirst/MainActivity.kt)不接收授权参数，[Flutter 导航](../../lib/features/valley/valley_settings_launch.dart)消费一次且保留原页面。旧主 App 可手动打开。核对冷启动、热返回、任务历史、窄屏大字与解绑可达性。

[双端设置](../LLM_VALLEY_PLAN.md#r29914-创建与联动设置) · [验证入口](VERIFICATION.md#山谷联动验收)

「更多 → 能力 → [小鲸鱼山谷](../../lib/features/valley/valley_link_page.dart)」在同机确认绑定与核对最近一竿。测试时先在山谷端授权，再收竿并保存。鱼缸岛[活动窗](../../lib/features/fishbowl/fishbowl_page.dart)用相册旁的手机菜单访问小手机和串门记录。验证窄屏大字与返回路径，保留相册独立入口。见[手机菜单回归](../../test/fishbowl_ui_v567_test.dart)。

## 入口与职责

| 入口 | 用途 |
| --- | --- |
| [app.dart](../../lib/app.dart) | 应用根与导航 |
| [capability_help_page.dart](../../lib/features/settings/capability_help_page.dart) | 用户帮助 |
| [agent_self_reader.dart](../../lib/core/agent/agent_self_reader.dart) | 模型能力自查 |
| [model_usage_telemetry.dart](../../lib/core/diagnostics/model_usage_telemetry.dart) | 调用诊断 |
| [preflight_diagnostics_page.dart](../../lib/features/system/preflight_diagnostics_page.dart) | 预检界面 |
| [validation_suite.txt](../../tools/validation_suite.txt) | 活动源码门禁清单 |
| [workflows](../../../.github/workflows) | 实际 CI 工作流 |

## 状态与边界

通道提示展示实际接口与请求模型。手动同步天气以本次结果为准。诊断按物理请求合并累计回执，不将多次尝试当作一次请求。房间只记来源、耗时、计数和无内容的去重标识，不能含正文、原图或提示结构。

帮助 UI、Agent 自查、工具注册表与后台能力需分别核对，不能由其中一个自动代表全部能力。第四步已同步通道/图片/作品/QQ/记忆/房间/语音/备份说明，修正自主创作、Cedar和表情包状态。implemented只表示程序实现，不代表当前设备已启用或调用成功。诊断页面与帮助均说明完整预检中的JEV上下文例外。版本/源码/CI/APK/真机是不同证据层级；本轮纯文档不产生新 APK。

## 小改动如何落点

UI 小修覆盖窄屏、输入法、长文案及返回栈。新增能力在同一任务更新维护卡和帮助；若暂缓，写明缺口。构建按照活动清单运行，不扫描执行所有历史校验脚本。

## 回归入口

[r10_settings](../../test/r10_settings_test.dart) · [r10_usage](../../test/r10_usage_test.dart) · [r10_delivery](../../test/r10_delivery_test.dart)

- 分享视频涉及 B 站当前分 P 与相册单文件两个入口。检查标题小字、30 分钟临界值、长片拒绝后附言与面板、已读文字与原片保留提示，参见 [分享卡测试](../../test/shared_video_panel_commit_test.dart) 和 [阅读任务测试](../../test/shared_video_task_test.dart)。
- [capability_help_page_test.dart](../../test/capability_help_page_test.dart)
- [agent_self_reader_v0416_test.dart](../../test/agent_self_reader_v0416_test.dart)
- [unhandled_error_recorder_test.dart](../../test/unhandled_error_recorder_test.dart)

上述为定位起点，不代表覆盖全部调用者。历史教训及证据见 [回归索引](REGRESSIONS.md)；执行方式见 [验证导航](VERIFICATION.md)。

人工/真机重点：帮助文案与真实开关一致、诊断导出范围核对（包括经授权的 JEV 文本例外）、界面恢复及签名升级安装。

+472 能力设置反馈按卡片和操作分开计时，旧异步任务不能覆盖更新的操作。

## +572 装饰与岛上订单

星谷入口和相识天数的动态层共用 WhaleMotion，独立重绘，背景纹理、文字和触控区保持静止。辅助导航本身不关闭动效。系统减少动画、应用偏好、后台及不可见路由仍可停止动效。活动窗和设置只在有预留时提供按单只读核对。窄屏及关闭窗口后的异步更新见 [订单验证](../../test/fishbowl_review_v572_test.dart)。装饰帧、文本位置与停用状态见 [控件验证](../../test/whale_controls_v568_test.dart)。

## +573 左栏

天数卡的鲸尾、海面和星光共用原 36 秒循环，亮度和半径错峰变化。背景保留静态星尘。测试单独比较第一颗星周围的像素，再核对数字位置和关闭动画后的静止帧。快捷入口使用主题主色，工作模式鲸尾已使用同一色值。星谷入口本身不变。

### +574 天数卡、侧栏、唱歌与视频卡

- 普通侧栏图标恢复 +572 的 #D4BEEF。天数卡复用 +572 海天，原 36 秒周期内鲸尾后暖色光晕每 6 秒一次，预览默认 100%，沿用减少动画设置。见 relationship_horizon.dart 与 whale_controls_v568_test.dart。
- 唱歌时眼皮仅恢复 +560 的轻幅人声跟随。保留新版身体、嘴型、眉毛和自然闭眼，核对 DeepseekNewDance 与 DeepseekNewMotionTest。说话眼睛另属 DeepseekSpeechMotion。
- 以当前已载入消息的时间边界过滤旧视频卡，继续保留处理中的任务和可追溯的历史。核对 video_card_window_v574_test.dart。
