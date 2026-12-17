# 鱼缸岛插件升级操作指南

供维护 App 的人和 AI 使用。设计、用户授权和底线以[方案 A](FISHBOWL_TOWN_PLAN.md)为准。本文所有命令从项目的 `app/` 目录开始，使用 Bash。只在隔离环境做验证，不连接真实岛服，不拿用户存档或凭据做测试。

## 一分钟接班

1. 读[唯一总账](ledger/AI_Companion_总账_v4.md)的当前接班快照，核对用户要更新的分支、HEAD、最近五个提交、最近一次 CI、目标版本及是否要求构建。开工、结束都同步总账。旧问题按文件名或锚点查。
2. 以[插件锁](../vendor/fishbowl-dsh.lock.json)的 upstream、version 和 40 位 commit 为当前原件身份。官方仓库是 [Ornn8/dsh-fishbowl-town](https://github.com/Ornn8/dsh-fishbowl-town)。核对目标标签、package 版本、实际提交和公告，避免把尚未发布的主分支当正式版本。
3. 先审核差异，再换[官方原件](../vendor/fishbowl-dsh/)和锁。保留一份可回退副本。禁止在原件上手工打补丁或为通过校验而手改散列。

| 如果上游改了 | 先查这里 | 处理方式 |
|---|---|---|
| 文案、JS 逻辑、普通新动作 | 工具描述、参数、动作和回执 | 使用原件，验证实际透传。无需新建本机白名单 |
| 模块名、导出、DSH 接口 | [加载器](../island_host/loader.mjs)、[宿主](../island_host/host.mjs)、[会话](../island_host/sessions.mjs) | 核对入口、参数、生命周期和退化路径，只适配实际不兼容处 |
| 回合、叫醒、守则、回执 | [宿主回合](../island_host/runner.mjs)、[通信](../lib/core/fishbowl/island_dsh_wire.dart)、[行程](../lib/core/fishbowl/island_wish.dart) | 先复现错误，再区分插件行为和手机行为。核对主人、自动、赴约三种来源 |
| 网络、权限、文件、状态或原生依赖 | [传输](../island_host/transport.mjs)、[Android 打包](../android/fishbowl-runtime/build.gradle.kts)、[审计](../tools/fishbowl/audit.py) | 查实际调用、所需权限、数据格式和回退可行性。新依赖或不可逆迁移需先专项验证 |
| 记忆、生活线索、消费、识图 | [模型入口](../lib/core/fishbowl/island_dsh.dart)、[生活上下文](../lib/core/fishbowl/island_life_context.dart)、[费用](../lib/core/fishbowl/island_wallet.dart)、[成片](../lib/core/fishbowl/island_photo_review.dart) | 全部留在 App，保留本机隐私和现有授权。不得用改官方提示词的方式适配 |

## 1. 确定基线和候选

需要 Python 3、Git、支持 registerHooks 的 Node 24、与工作流一致的 Flutter。原件目录或锁已有未提交修改时，先隔离这些修改，保留用户的工作。下列命令不会更新工作树里的原件。

```bash
set -euo pipefail
git status --short --branch
git log -5 --oneline
node -e "require('node:assert/strict').equal(typeof require('node:module').registerHooks, 'function')"
python3 tools/fishbowl/audit.py
BASE=$(python3 -c "import json;print(json.load(open('vendor/fishbowl-dsh.lock.json'))['commit'])")
OLD_VERSION=$(python3 -c "import json;print(json.load(open('vendor/fishbowl-dsh.lock.json'))['version'])")
TARGET=0.9.35  # 示例，每次改成这次用户指定的版本
TMP=$(mktemp -d "$(cd .. && pwd)/.island-upgrade.XXXXXX")
export DSH_TOWN_ROOT="$TMP/official"
git clone --no-checkout https://github.com/Ornn8/dsh-fishbowl-town.git "$DSH_TOWN_ROOT"
git -C "$DSH_TOWN_ROOT" fetch --tags
DSH_COMMIT=$(git -C "$DSH_TOWN_ROOT" rev-parse --verify "refs/tags/v${TARGET}^{commit}")
git -C "$DSH_TOWN_ROOT" checkout --detach "$DSH_COMMIT"
test "$(node -p "require(process.env.DSH_TOWN_ROOT+'/package.json').version")" = "$TARGET"
test "$BASE" != "$DSH_COMMIT"
git -C "$DSH_TOWN_ROOT" diff --stat "$BASE" "$DSH_COMMIT"
python3 tools/fishbowl/audit.py --candidate "$DSH_TOWN_ROOT" \
  --commit "$DSH_COMMIT" --output "$TMP/candidate"
```

没有对应标签时，从官方发布记录核实完整提交，明确设置 `DSH_COMMIT` 后从 checkout 继续。已是同一提交时只做完整性复查。输出目录必须是 app 外尚不存在的新目录。保留同一终端或记下临时目录和四个变量。默认校验仅比对当前文件和锁，不能判断网上有没有新版本。

## 2. 审核和隔离测试

- 检查审计输出中的 imports、capabilities、endpoints、入口、许可证及 Node 校验值。按变更文件定点读代码和测试，特别查默认配置、私信格式、计时、文件位置、字段删改、重试和副作用。新增原生模块、远端执行能力或要求访问真实账号时先确认 Android 可用性和必要性，未明确前不在生产包启用。
- 比较官方 `lib/`、`locale/`、`LICENSE`、`package.json`、`cordis.patch.yml`。Android 排除桌面 Python 和说明文件，仓库仍保留。核对装载后的工具注册、请求体、真实调用次数和回执归属。工具名仍在不等于能正常执行。
- 先跑原宿主基线。再检查上游新增的相关离线用例及其依赖，按版本调整文件名。以下三组是 0.9.35 的例子。旧宿主若复现缺陷，先记下失败断言和最小输入，在宿主边界适配后重跑新旧两版。禁止用替代真实插件的假实现掩盖失败。

```bash
node --test tools/fishbowl/*.test.mjs
(cd "$DSH_TOWN_ROOT" && node --test test/continuity-0935.test.mjs \
  test/isle-continuity.test.mjs test/phone-time-1216.test.mjs)
OLD="$PWD/vendor/fishbowl-dsh"
NEW="$TMP/candidate/fishbowl-dsh"
ISLAND_TEST_BASE="$NEW" node --test tools/fishbowl/*.test.mjs
ISLAND_TEST_BASE="$OLD" ISLAND_TEST_RESTART="$NEW" node --test tools/fishbowl/*.test.mjs
ISLAND_TEST_BASE="$NEW" ISLAND_TEST_RESTART="$OLD" node --test tools/fishbowl/*.test.mjs
```

以上环境变量仅对测试进程生效。查看通过、失败和跳过数量。旧版缺少新能力时写明跳过了什么，不能声称新功能在旧版通过。

## 3. 替换与回退

确认候选身份和差异后成套替换，避免新旧文件混装。以下命令把旧目录和旧锁移动到临时目录，保留回退依据。若操作中断，先检查两处文件的实际位置。

```bash
mkdir "$TMP/previous"
mv vendor/fishbowl-dsh vendor/fishbowl-dsh.lock.json "$TMP/previous/"
cp -a "$NEW" vendor/fishbowl-dsh
cp "$TMP/candidate/fishbowl-dsh.lock.json" vendor/
python3 tools/fishbowl/audit.py
git diff --stat -- vendor
git status --short -- vendor
git grep -n -F -e "$OLD_VERSION" -e "${BASE:0:7}" -- assets/legal docs/FISHBOWL_TOWN_PLAN.md island_host tools/fishbowl test || test "$?" = 1
```

最后一条是查旧版本引用，零匹配时 Git 返回 1。只更新现行来源、版权指向和版本说明，保留历史验证记录。锁、原件、相关宿主、许可、测试和文档应一起交付。不发布临时副本、原始诊断、密钥或上游完整开发仓库。

回退时先保存失败候选和日志，恢复 previous 里的旧原件和锁、对应宿主与校验引用。仅在工作树中候选未被他人编辑且两份备份完整时执行下列移动。不得回滚用户的其他改动。重跑审计和旧版宿主测试。涉及不可向后读取的状态时，先验证升级前隔离副本，不能靠删除用户数据库恢复。

```bash
test -f "$TMP/previous/fishbowl-dsh/package.json"
test -f "$TMP/previous/fishbowl-dsh.lock.json"
mkdir "$TMP/rejected"
mv vendor/fishbowl-dsh vendor/fishbowl-dsh.lock.json "$TMP/rejected/"
mv "$TMP/previous/fishbowl-dsh" "$TMP/previous/fishbowl-dsh.lock.json" vendor/
```

## 4. 联调与发布

先按现有工作流恢复前端资源和依赖，测试从 app 目录执行。完整官方模拟镇需要相同提交的 `mock/mock_town.py`。若缺此文件或 SDK，写明未覆盖的项目，继续其他可用检查。

```bash
python3 tools/fishbowl/audit.py
node --test tools/fishbowl/*.test.mjs
flutter pub get
flutter analyze --no-fatal-infos --no-fatal-warnings
flutter test --no-pub --timeout 120s test/fishbowl_*_test.dart test/island_check_summary_test.dart
DSH_TOWN_ROOT="$DSH_TOWN_ROOT" flutter test --no-pub tools/fishbowl_dsh_mock_test.dart
```

重点复查下面这些容易回归的情况。

- 主人 `fishbowl_town_go` 发出 owner_go。首次连接、自动重试和赴约保持各自来源。来客、门后比赛不能认领原行程。请求受理、实际出发、实际到达分别核实，不凭相近时间、同名动作或相同价格认领回执。
- 鲸遇来信人根据真实身份确定，带时间的会话不会把引用者当发件人。暂停、关闭自主活动、手动查询、睡眠与短时外出各按原设置。
- 原件保持官方调度和回执逻辑。不得扩大[用户设定的底线](FISHBOWL_TOWN_PLAN.md)或对新增普通操作另设许可。生活线索可省略，禁止把个人聊天原文、临时委托、密钥发给其他鱼。守则和硬暂停沿用现有授权。
- 已下单、待核对、拒单、退款、赠送、附拍分别测。检查相册归属、成片防重、上牌和授权。换绑、读档、双引擎重启后不得重复执行已成功操作。
- 按用户要求区分验证与构建。当前开发分支中间提交带 `[verify only]` 不生成 APK。需要在 CI 联调模拟岛服时，提交消息同时带 `[island mock]`。系统验证按锁中的提交号获取官方模拟镇并使用本地回环地址。核对对应提交的 Actions 结果后再按授权构建。检查 arm64、版本号、签名指纹、包内 `assets/fishbowl/manifest.sha256`、插件 package 版本和各文件散列。真机另验锁屏、进程恢复、私信、出行及功耗。

## 可以直接交给下一位 AI 的任务

> 将鱼缸岛更新至指定的官方版本。先看唯一总账快照和本文，定位当前锁与目标提交，记录开工。按方案 A 保留官方原件，只在真实接口差异处改宿主。先列出文件差异和受影响能力，再生成隔离候选，验证新旧版本、重启、回退及底线边界，成套更新原件与锁。发现异常先复现并补回归。遵守本次用户对推送和构建的安排。总账和答复分开列出上游证据、实现、失败尝试、离线检查、CI、待设备验证及回退版本。
