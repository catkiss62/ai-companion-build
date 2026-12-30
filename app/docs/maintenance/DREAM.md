# 梦境、反思、愿望与关系

核对基线：2026-11-17 / +439。状态为源码入口核对，不等同真机通过。[目录](INDEX.md) · [更新规则](CHANGE_GUIDE.md)

## R29.7.15 反例与改期

[反思证据](../../lib/core/self/dream_contract.dart)允许同一理解在新反例下维持原看法或由已有把握降为暂定。检查来源、时序与重复，反例不算支持，不更新支持时间。验证旧来源失效与反复引用见 [连续性](../../test/dream_source_continuity_test.dart)。

[关系依据](../../lib/core/relationship/relationship_brain.dart)在同文合并前读取至多 32 条带有效用户来源的近期约定。原有整理请求最多补四条既有约定的标识、原话时间和摘要。正文只在同键、有更正依据且时间可比时收起旧安排。撤回后重新取有效依据，不删除原事件，不改变原有念头内化流程。旧记录缺少对应标识或可靠时间时不猜测替代。

## R29.7.14 理由来源与长补读

[梦境复核](../../lib/core/self/dream_engine.dart)分别核对原依据、修订依据和当前理解。失效的普通理解只保留可供补证的抽象字段。旧理由、引文、未核实的修订不进入请求。修订理由同时写入当前记录和历史时须查两处，找不到对应历史也不补发。保持来源隔离，保留有独立依据的理解。

[补读](../../lib/core/self/dream_catchup.dart)单独记录草稿中已撤回且仍缺席的项目，避免滚出 24 条历史后丢失。最终复核重新核验引文和原文，只把有效依据和撤回建议交给整理模型。正式记录可能已更新，模型可维持原判断。对照[原文与修订](../../test/dream_source_continuity_test.dart)和[96、97 条及长补读](../../test/dream_catchup_v042168_test.dart)。

## 入口与职责

| 入口 | 用途 |
| --- | --- |
| [dream_engine.dart](../../lib/core/self/dream_engine.dart) | 夜间整理 |
| [dream_contract.dart](../../lib/core/self/dream_contract.dart) | 材料与结果契约 |
| [dream_store.dart](../../lib/core/self/dream_store.dart) | 持久状态 |
| [deep_reflection_engine.dart](../../lib/core/reflection/deep_reflection_engine.dart) | 深度反思 |
| [wish_store.dart](../../lib/core/wishes/wish_store.dart) | 愿望记录 |
| [relationship_assimilator.dart](../../lib/core/relationship/relationship_assimilator.dart) | 关系资料吸收 |

## 状态与边界

这些机制依赖真实来源和可修订证据。梦境名称不授权凭空制造经历；学习偏置应有边界。后台恢复需区分已处理材料与未完成批次；愿望/反思提出意图不等于副作用已执行。

## 小改动如何落点

小改提示词需同时检查材料选择、用户与 AI 归属、反证、写回契约。不要以增加周期任务的方式强行提升产量。

## 回归入口

- [nightly_dream_test.dart](../../test/nightly_dream_test.dart)
- [nightly_dream_pipeline_test.dart](../../test/nightly_dream_pipeline_test.dart)
- [dream_source_continuity_test.dart](../../test/dream_source_continuity_test.dart)

上述为定位起点，不代表覆盖全部调用者。历史教训及证据见 [回归索引](REGRESSIONS.md)；执行方式见 [验证导航](VERIFICATION.md)。

人工/真机重点：跨夜未运行后补处理、退出恢复、事实被用户纠正后的更新。
