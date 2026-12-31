# 作品集与自主创作

核对基线：2026-11-17 / +439。状态为源码入口核对，不等同真机通过。[目录](INDEX.md) · [更新规则](CHANGE_GUIDE.md)

## R29.7.19 自动构思与首次制作

[灵感评审](../../lib/core/creative/creative_inspiration_engine.dart)可能在扫描一整批不合格对话后补回旧的梦境依据。回填内容与上次相同时，核对消息快照、来源与设置后保存扫描位置。没有新评审就不重复请求模型，也不刷新冷却。验收使用自动路径，不能只跑手动触发。对照 240 条扮演材料和其后第 241 条真实原话。

[制作工作区](../../lib/core/creative/creative_workspace.dart)向自主作品提供原构思的 intended_experience，制作模型可改进设计。核对首个实际请求里的动机、简述和体验，后续只能依据独立试玩记录说明已实现的效果。用户委托、普通作品入集及指定日礼物投递机制未改。

## R29.7.12 修改控件与停止制作

[作品操作复核](../../lib/core/agent/work_action_review.dart)同时用于候选、提案和执行。区分“给作品加暂停键”和“暂停对作品的修改”，核对本轮完整原话、作品及当前请求。原话要求修改控件时，即使初判或规划器选了停工，也不能写入停工状态。深度思考下可复核同一目标的修改，允许只讨论或不执行。在制作品仍由原有忙碌检查保护，不自动停掉旧任务来腾位置。

用[提案测试](../../test/r2974_work_action_review_test.dart)复核截短引用、错误版本与深度开关，用[执行测试](../../test/r2974_action_runner_test.dart)检查真实存储里的排队状态和成功回执。明确要求停止时不依赖深度开关。

## 入口与职责

| 入口 | 用途 |
| --- | --- |
| [creative_inspiration_engine.dart](../../lib/core/creative/creative_inspiration_engine.dart) | 后台创作想法入口 |
| [creative_worker.dart](../../lib/core/creative/creative_worker.dart) | 持久任务执行 |
| [creative_workspace.dart](../../lib/core/creative/creative_workspace.dart) | 文件修改与历史 |
| [creative_play.dart](../../lib/core/creative/creative_play.dart) | 作品内互动 |
| [creative_delivery.dart](../../lib/core/creative/creative_delivery.dart) | 交付与分享 |
| [creative_pages.dart](../../lib/features/creative/creative_pages.dart) | 作品 UI |

## 状态与边界

+551 的普通聊天从 [CreativeStore](../../lib/core/creative/creative_store.dart) 的交付回执关联近期助手消息与当前公开作品。口语委托和目标在现有 JEV 批次分别判断。目标冲突或分散时问清作品，确认仍需本轮意图、引文与深度思考。制作工具保留作品 ID、请求身份及重复提交校验。定位拦截先看诊断中的错误码，再核对真实登记回执。

自主创作已有实现；想法→制作→预览→交付→分享各有状态。工作区文件改动需匹配内容哈希，控制目标带作品/请求身份；作品内详细上下文和普通聊天摘要用途不同。重复卡片不能仅靠展示层去重掩盖生成原因。

## 小改动如何落点

改多样性提示先看 recent_works 与想法分类；不要把用户请求伪装成自主来源。对话压缩只在已完成工具边界；存档须保留可恢复的作品文件与待办。

## 回归入口

- [creative_autonomy_test.dart](../../test/creative_autonomy_test.dart)
- [creative_workspace_test.dart](../../test/creative_workspace_test.dart)
- [creative_context_test.dart](../../test/creative_context_test.dart)
- [creative_snapshot_retention_test.dart](../../test/creative_snapshot_retention_test.dart)
- [creative_delivery_test.dart](../../test/creative_delivery_test.dart)

上述为定位起点，不代表覆盖全部调用者。历史教训及证据见 [回归索引](REGRESSIONS.md)；执行方式见 [验证导航](VERIFICATION.md)。

人工/真机重点：连续自然产出、作品内重开一局、编辑失败恢复、分享一次及导入后继续。

+456：作品完成正文使用同轮第三通道优先路由；已提交正文与通知仍独立结算。

+560 手机预览超出视觉复核大小预算时缩放截图。近期作品材料优先引用同版本已通过的试玩检查和截图意见。静态作品检查画面关键物件，时间演出检查前后分镜。
