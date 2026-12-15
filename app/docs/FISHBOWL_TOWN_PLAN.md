# 鱼缸岛维护指南 · 方案 A

> [!CAUTION]
> **除主人明确设定的底线外，不允许任何 App 内部拦截。** 这是反复发生的严重回归，审查时优先检查。
>
> 官方插件按原方案执行，岛服决定是否接受。新工具、新参数、新玩法默认沿官方路径传递。不得因为本机不认识、没查到记录、价格高、没拿到报价、余额待核实，或一句话里有局部否定，就藏工具、改参数、删步骤、扣住整轮或要求额外确认。提示词、缓存、记账、重试和测试同样受这条约束。
>
> **消费认知只提供信息。车辆只在购买主人指定的车时核对授权。** 上牌、购置税、驾驶、停车和日常使用交给官方。任何新增硬限制都要能指出主人明确要求的那条底线。

这是鱼缸岛唯一的现行维护入口。+587 处理[代发原文、订单去重和到达回报](#focused587)。+585 更新了[官方插件、即时出行、守则和排查方法](#trip585)。+584 合并了 +583 的上牌修正和[任务 6](#task6)的权限调整。下文分开列出原先的问题、当前做法与离线证据。已发布版本以[当前总账](ledger/AI_Companion_总账_v4.md)和仓库代码为准。早期自主实现的方案和旧限额只在[历史文档](https://github.com/catkiss62/ai-companion-build/blob/1a01d252ad33dbc8a23fbcaade61593a42c62633/app/docs/FISHBOWL_TOWN_PLAN.md)留档。

## 方案 A 怎样运行

在 Android 私有服务中运行 Node，加载锁定的 DSH 原插件，给它提供所需的宿主接口。保留官方的工具定义、执行函数、回合决策和协议。手机处理身份、模型调用、网络和持久化。不要在 Dart 重新实现一套岛内动作，也不要恢复旧版直连社交、旧回合筛选或第二套轮询。

- **主人聊天**由[私聊 Agent](../lib/core/agent/island_private_agent.dart)通过[动态工具](../lib/core/agent/fishbowl_tools.dart)取得本次注册的工具。第一通道规划、查询和执行。官方工具结果及后续回执交给正文，普通聊天按第三、第二、第一通道的原顺序表达。正文重试只重写文字，不能重发订单或私信。
- **后台活动**由官方 runner 取回合。手机提供模型和绑定信息。仅同步时接事件，不能顺便申请行动。关闭后台自主和主人当轮提出的请求要分开处理。
- **回执与记录**由手机保存原始结果、回合和请求的对应关系。插件本地完成、已发往岛服、岛服受理、待确认、最终完成、明确拒绝、暂时未知要分开。消息已交、对方已读、对方已回是三件事。任何状态都不能只凭正文或 HTTP 200 推定。

## 哪些直接用官方原件

上游为 [Ornn8/dsh-fishbowl-town](https://github.com/Ornn8/dsh-fishbowl-town/tree/06e03d293abc566f5d386c5fdcd938b5d0583440)。当前审查基线为 0.9.34，提交 `06e03d2`。实际版本、文件散列及依赖以[版本锁](../vendor/fishbowl-dsh.lock.json)为准。**整套原件只从同一提交导入，不在 vendor 内改一行。**

| 范围 | 直接复用的内容 |
| --- | --- |
| [原件目录](../vendor/fishbowl-dsh/) | 完整 `lib/`、`locale/`、`package.json`、`cordis.patch.yml`、`LICENSE`。本版共 45 个文件。桌面 Blender 辅助文件也随原件保存，Android 打包排除 lib 内的 Python 和 Markdown。 |
| [入口](../vendor/fishbowl-dsh/lib/index.js)、[回合](../vendor/fishbowl-dsh/lib/runner.js)、[提示](../vendor/fishbowl-dsh/lib/prompt.js) | 用原版 `apply` 注册，沿用官方回合、决策格式、纠错和响应处理。 |
| [聊天](../vendor/fishbowl-dsh/lib/chat-tools.js)、[社交](../vendor/fishbowl-dsh/lib/social-tools.js)、[岛内动作](../vendor/fishbowl-dsh/lib/isle-tools.js) | 工具名、参数、原始动作、查后再办、官方确认和冷却。保留嵌套、顺序、原文及值的类型。不能把所有 `build` 都当成经营。 |
| [客户端](../vendor/fishbowl-dsh/lib/town-client.js)、[日志](../vendor/fishbowl-dsh/lib/journal.js) | 请求协议、官方重试、意愿和行为守则。不要把它们翻译成一张需逐项批准的本机动作表。 |

## 哪些需要 App 适配

文件与上游完全相同，只能证明原件未变。宿主可以改变运行行为，所以升级时还要比较真正暴露的工具和实际发出的请求。

| 接口与代码 | 手机的职责和容易遗漏的差异 |
| --- | --- |
| [Android 运行时](../android/fishbowl-runtime/)、[Node 入口](../island_host/entry.mjs)、[Dart 通信](../lib/core/fishbowl/dsh/transport.dart) | 进程、原生库、脚本打包、双引擎共用、取消、恢复、换绑与回档隔离。桌面安装与启动进程的方式不能照搬。 |
| [加载器](../island_host/loader.mjs)、[宿主](../island_host/host.mjs)、[会话](../island_host/sessions.mjs) | 提供文件、网络、模型、日志、会话及工具注册接口。加载时接入 runner、extras、brain、cobuild、client、logger 和部分提示接口。App 接管绑定，当前只转文字给岛上模型，地图或页面看图能力与桌面不同。 |
| [回合适配](../island_host/runner.mjs)、[联系人](../island_host/contacts.mjs)、[约见](../island_host/meetings.mjs) | 手机作息、串门记录补查、缺失工具兼容。核查是否替换了官方成功路径、改了默认值，或把手机的资料不足变成拒绝。 |
| [聊天入口](../lib/core/agent/dsh_owner.dart)、[模型与工具调用](../lib/core/fishbowl/island_dsh.dart)、[网络](../lib/core/fishbowl/island_dsh_wire.dart) | 当前指令、隐私、正文回退、网络与回执归属。不能把“先别发消息”扩大到同轮其他事项。 |
| [请求账本](../lib/core/fishbowl/island_dsh_ledger.dart)、[事件](../lib/core/fishbowl/island_events.dart)、[分享](../lib/core/fishbowl/island_stories.dart)、[记忆](../lib/core/fishbowl/island_recall.dart) | 按回执对账、去重、补图、活动窗、记忆与主动分享。同步游标与事件一起保存。保留旧订单和旧凭据的读取兼容。分享频率只影响她主动讲给主人听的次数。 |

<a id="boundaries"></a>
## 底线写在哪里

**底线集中在 App 的 [policy 目录](../lib/core/fishbowl/policy/)。** [island_policy.dart](../lib/core/fishbowl/policy/island_policy.dart) 识别可执行动作及其位置，[boundaries.dart](../lib/core/fishbowl/policy/boundaries.dart) 定义底线，[limits.dart](../lib/core/fishbowl/policy/limits.dart) 记录金额依据和明确的制作次数。金额不参与准入。工具、回合和发包复用同一判定，账本不另立一套准入规则。

| 对象 | 维护目标 |
| --- | --- |
| 主人已明确的底线 | 保护主人私密资料和代发原文，拒绝未授权外发、现实充值支付、借贷、买地及经营，保持只交朋友、不换头像。只处理真正命中的动作。引用、昵称、回执和说明文字不能当指令。 |
| 购车 | [购车上下文](../lib/core/fishbowl/island_vehicle.dart)只提供主人明确授权购买的一辆指定车。能确认是同一款就交官方。讨论车型不等于下单，买错车和重复购买不在授权内。后续使用不要求旧购车记录、新授权或本机价格证明。 |
| 金额与次数 | 日常预算换成鲸币供参考，列实付、待核实和估值。资产独立列账。超参考、余额未知、报价变化、未结订单均不自动阻止新动作。主人单独指定的媒体次数仅作用于对应订单，不得扩大到别人请客、附带活动或分享。 |
| 技术状态 | 已取消、已换绑、读档后的旧任务、真实重复请求不能冒充新操作。网络错误按官方语义处理。不得把历史同名动作、相同金额、旧待核对记录当成同一请求。 |

### 对话、短期意愿与长期偏好

当前指令可以直接让 Agent 选择官方工具。需要交给后续回合时，`fishbowl_town_go` 可携带 `plan` 和 `wish`。原版只有一个当前意愿，新的可覆盖旧的，最多保留 6 小时，不能当长期记忆。

持续偏好优先复用官方 `fishbowl_town_rules`。空参读，`text` 最多 500 字且整份替换。仅在主人明确表达长期偏好时先读、合并、写入、再读回。可以写“平时参考今天的鲸币花费，遇到喜欢的活动可以多花些，怎么走自己选”。不把临时指令、私人聊天或一次购车授权写成长效规则。

**不要把偏好变成官方的硬暂停。** `hold` 中的 `spend` 和 `promise` 会暂停部分后台消费和承诺。只写偏好时不传 `hold`。清正文 `clear: true` 不会清暂停，清暂停需显式 `hold: []`。未读取前不能推定账号已开启，不能替主人自动开关。

<a id="trip585"></a>
<a id="focused587"></a>
## +587 精简修复的范围

- 代发时保留引号内原话，无引号正文遇到后续独立任务时结束。只将试画同意片段交给画廊。鲸遇明确引用的招呼按对象、评论按帖子核对原话，不能把这项授权复用到别的内容或动作。清空守则全文要求明确的整份清空指令。普通偏好与两类暂停仍各自处理。
- 同一次主聊天中，模型换调用编号时，对已提交或待核对的上牌、购入、兑换和画廊确认比较官方动作和参数。一次整套绘制同意只支持一次提交。不要按金额、车型或时间窗口去重，保留报价与确认、拒绝后再试、不同数量或新消息，以及重复游玩和多站行程。
- 十分钟以后和十分钟后用同一个计时入口。没有具体时刻的稍后出发要澄清。到达回执和聊天提交可能交错，核对同一地点的肯定陈述，再消费回报。回复中承诺抵达后再说时保留提醒。
- 复查用[精简用例](../test/fishbowl_focused_v587_test.dart)、[正式插件离线测试](../test/fishbowl_dsh_process_test.dart)和[行程提交](../test/fishbowl_trip_integration_a_test.dart)。购车授权判断、日报收件人、复杂暂停组合、夜间 15 分钟和远程回报策略沿用原版。不要因刻意构造的歧义句子新增全局拦截。

## +586 主聊天、守则和后台衔接

- [原话与暂停](../lib/core/agent/dsh_owner_consent.dart)分开校验试画、整套立绘和修改守则。试画只交与本次确认对应的原话。明确否定、引用或仅询价不当作付费同意。查询守则不给清空权限。消费与承诺两项暂停独立，普通偏好不能顺带更改。
- [代发范围](../lib/core/agent/dsh_owner_dispatch.dart)按收件人、动作及字段核对。尊重只拟稿和指定暂缓，批量社交操作保留无关的合法项。照片和附带动态分别判断，赠言、日报、拍摄描述的原文授权不能通用于其他对外发送。保留凭据、主人私聊和照片边界。额度仍只供参考。
- [出行时间](../lib/core/fishbowl/island_time_request.dart)与到达后回复、拍照等要求分开处理。按本次行动及目标去重，保留纠正重试和多站。官方已确认出发的异地办理只证明在途，办理结果仍看回执。维持原有夜间 15 分钟、自动回家和长途回报策略。
- 同一绑定、同一存档切换开关时，[本机记录](../lib/core/fishbowl/island_store.dart)只暂存待接续的目录代号。[宿主](../island_host/host.mjs)核对身份后在首次启动时只接续官方文字守则和两种暂停。旧任务、订单和临时意愿不搬运。换绑、换档不扫描旧目录。已进入活动模式且有用户出行意愿时，[上线唤醒](../island_host/runner.mjs)避免再申请一轮，保留正常重试与自主唤醒。
- 后台长文在去重时保留官方合法主题和筛选条件，避免旧的发包白名单丢弃已成功的响应。仅同步时先排除不可投递的非媒体回报，再按原顺序选取。图片评分保留上下文、归属和 30 分钟时效。
- 复查入口为 [出行语句](../test/fishbowl_trip_context_v586_test.dart)、[正式插件进程](../test/fishbowl_dsh_process_test.dart)、[开关与守则](../test/fishbowl_receiver_v568_test.dart)及[宿主慢响应](../tools/fishbowl/host.test.mjs)。官方 0.9.34 文件继续按原清单校验。

## +585 即时出行、守则与地区查询

### 先看她选了哪条路

- 伴侣要求现在去具体地方时，[第一通道](../lib/core/agent/island_private_agent.dart)结合连续岛上对话选择是否行动。愿意去时优先直接用 `fishbowl_isle_act`。常用参数为 `{"world":{"do":"walk","to":"港口","how":"开车"}}`。保留官方参数，未指定交通方式时由她选。直接出发无需等自主回合。
- 她选了 `fishbowl_town_go` 时，只有处于休息时段且确有即时邀请，才沿用原来的 15 分钟临时活动。原计划和愿望随预约保存，在线后交给插件一次。明确约时和限时仍走原计时逻辑。碰到已有活动，继续沿用原来的即时出行处理。没有增加睡前对话识别、定时返家或到达轮询。
- [邀请识别](../lib/core/fishbowl/island_time_request.dart)只看本轮本人未引用的指令。刚聊过鱼缸岛时，“我们去港口逛逛，那里怎么这么多鱼？”可以承接。单纯问去过没有、引述、延期、撤销都不能据此借用时间。旧话只帮助理解地点，不能单独发起行程。
- 同一轮直接出行和自主申请避免重复提交。明确被拒后允许纠正再试。申请受理、计时成功、上牌成功都不足以说已经开车。对白与动作在生成后一起核对出发和到达依据，必要时沿用一次重写。到达仍依赖原有匹配规则。

### 活动窗口

“岛上行程”里展开余额下面的“岛上守则”，可查看当前本机插件记录的文字和两类暂停项。每次展开按当前绑定读一次 `journal.rules()` 和 `journal.holds()`，不另存副本、不调用模型。关闭同步时不能读取。读失败可重试，文字空白时仍要显示暂停项。修改继续通过聊天。绑定、恢复世代变化可能切换到另一份插件状态，旧守则可能不可见。不要自动迁移旧委托或暂停项。

0.9.34 支持主聊天查“本区”“各区”。官方 `/town card` 和 `/town status` 可显示落户区和串门地点。手机卡片复用已有状态，依次看根、`isle` 和 `card` 的 `home_division`。串门地取 `visiting_div` 地名，标志为真时取 `division`。没有落户区就省略该行。旧岛服可在聊天主动查“本区”，手机卡片不为此追加请求。

### 精简检查包

在 `state.fishbowl` 里，`recent.stage` 区分待核对、待核实、中断、超时。`trips` 最多十条，只取当前绑定和世代。按时间看直接出行或自主申请、是否限时、是否关联回合和回执、跟踪阶段、到达结果与回报状态。回执关联只证明有记录。`report=sent` 包含已由当轮对话处理的情况，也可能是已结束跟进，不能据此断定另发了主动消息。检查包不含地点、守则、姓名、原文或标识符。遇到长期待核对，先保留现场并对比两次检查包，不自动重发。

回归见[夜间出行与地区](../test/fishbowl_outing_v585_test.dart)、[真实插件进程](../test/fishbowl_dsh_process_test.dart)、[守则显示](../test/fishbowl_ui_v567_test.dart)、[行程交接](../test/fishbowl_trip_integration_a_test.dart)与[脱敏检查](../test/island_check_summary_test.dart)。上游升级继续从[同步流程](#update)开始。

<a id="task6"></a>
## 任务 6 · +584 的实现与验收

| 反复出现的问题 | 当前处理与复查入口 |
| --- | --- |
| 局部否定使整轮只读 | [指令](../lib/core/agent/dsh_owner.dart)按分句判断全轮暂停，局部暂缓只影响对应操作。主人在当前有效聊天中提出的要求与后台自主分开，去掉首次规划的十五分钟门槛。已撤销、读档前、已换绑的行动和重生成正文不能重发。 |
| 金额在规划和提交时各被否决一次 | 取消 B01/B02 的金额拒绝及强制查价。[鲸币账本](../lib/core/fishbowl/island_coin_ledger.dart)负责关联回执、结算与退款。按汇价把设置的元折为鲸币，缺少实价标为估算。填零表示不提示金额参考。待核账不挤占新操作。更改参考值不重置会话。可查[钱包](../lib/core/fishbowl/island_wallet.dart)和[提示](../lib/core/fishbowl/island_spending.dart)。 |
| 购车和上牌混在一起 | 授权只属于指定的一辆车。明确未付款的报价不能抢占授权或对应的正式回执编号。按官方区分个人车务与经营。检查扁平参数、嵌套、JSON 字符串、同一请求重试及旧版在途订单。顶层 `owner_words` 只在官方确实会移除它的工具参数中视为本机资料，真正外发仍受隐私底线约束。 |
| 联系人与私信 | 先查官方对象，未命中再补串门等来源，保留官方解析的实际鱼号。真同名再澄清。明确失败后的新请求可再次执行，原调用、结果未知及已送达的请求不能重复提交。 |
| 计时与预约 | [本机工具](../lib/core/agent/dsh_app_tools.dart)的计时冲突不能吞掉即时出行。只说“明天”而没有具体钟点时按北京时间次日 08:00 处理。[预约私信](../lib/core/fishbowl/island_errands.dart)一时找不到对象先待核，依官方冷却时间再查。见面委托不再七天自动作废，需遇到目标或主人撤回。 |
| 媒体与立绘 | 只有本人独立发起、类型明确的制作订单按主人设置计次。别人请客、行程附拍、手作收成不整单拦截。立绘和试画沿用官方的主人原话与确认机制，撤掉本机固定句、价格一致和十分钟报价要求。 |
| 守则写了却记成无结果 | 通过官方 journal 回读核实，明确标记插件已保存。根据插件真实暂停事件及模型原始选择区分暂停和主动略过，不能只看最后的空动作。[精简检查包](../lib/core/sync/island_check_summary.dart)可附最近 30 条脱敏摘要，不能作为执行条件。 |

### 照片与备份

新岛照不自动加入本机相册，保留查询索引。她决定分享后按需取图，聊天中的原图可离线恢复。尚未取到的岛照依赖岛服。保留原来已保存的图、用户手动保存、委托画签收和普通用户附件。完整备份对共享原图去重，岛照缩略图可从原图派生。见[照片](../lib/core/fishbowl/island_photo_library.dart)和[备份恢复](../test/portable_snapshot_v04256_test.dart)。

### +584 对照结果

固定工具实测，直接要求上牌、局部暂缓发信、条件式上牌各送达模拟岛服一次，明确暂缓提交为零次。在 +582 测试库留有未决车务的条件下，新确认能送达，首次登记和购置税独立结算，随后驾驶到达。金额参考为 4 鲸币、报价 5 鲸币，以及零参考购买面包时均不因金额被拒。守则可读回并标记为本地完成。以上均为离线验证。

### +583 旧问题的离线复现证据

用独立测试绑定和模拟岛服，工具选择固定，运行实际 Dart、Node 与锁定插件。以下是 +583 本地观察，不推定真机旧记录的具体原因。

| 对照 | 观察 |
| --- | --- |
| 固定同一上牌工具和参数，只变主人说的话 | “去鱼缸岛给车上牌”发出 1 次。“先别发消息，去鱼缸岛给车上牌”和“如果能上牌，去车管所办牌照吧”均发出 0 次，返回本机无写入授权。明确“只是讨论，先别提交”同样发出 0 次，这个结果应保留。 |
| 剩 4 鲸币，行程里有一站报价 5 鲸币 | 规划结果被 B01 删去该站。另用已通过第一层的相同报价单独测账本，实际余量仍为 4，账本再次拒绝。日额度为零时购买面包，模拟岛服收到 0 次请求。 |
| 写守则后立即读回，再独立测试暂停与清除 | 内容确实留存，App 写入状态为 `no_result`。清除正文后 `spend` 仍生效，显式清掉 `hold` 才解除。没有读取或变更真实账号的守则。 |

此外要区分平台适配和权限。App 接管设置同步，岛上页面图像只传文字，长文分段续读，都会改变模型所见内容。桌面设置、看图与长文差异独立核对，不能据此断言某次发信、拍照或上牌被拒。

<a id="update"></a>
## 如何同步官方更新

1. 在 `app/` 下运行下列命令。准备同一上游的本地 Git 仓库，提交号用完整 40 位 SHA，输出目录必须在 `app/` 外且尚不存在。默认校验只证明本地文件与锁一致，不检查网上最新版。

   ```bash
   python3 tools/fishbowl/audit.py
   python3 tools/fishbowl/audit.py --candidate "$DSH_TOWN_ROOT" --commit "$DSH_COMMIT" --output ../fishbowl-candidate
   ```

2. 对比工具和参数、导入依赖、原生接口、提示、默认设置、状态格式和实际请求。整体替换候选原件和锁，只在宿主修适配。用隔离副本验证升级和回退，保留前一组可回退版本。新增普通动作不需本地登记。
3. 用支持 `registerHooks` 的 Node 24 跑离线检查。只在测试进程中用 `ISLAND_TEST_BASE` 和 `ISLAND_TEST_RESTART` 指定两版绝对路径。最后一项需要同版本的完整官方模拟镇仓库。

   ```bash
   node --test tools/fishbowl/*.test.mjs
   flutter test --no-pub --timeout 90s test/fishbowl_*_test.dart
   flutter analyze --no-fatal-infos --no-fatal-warnings
   DSH_TOWN_ROOT="$DSH_TOWN_ROOT" flutter test --no-pub tools/fishbowl_dsh_mock_test.dart
   ```

4. 有构建任务时另核 Android 原生依赖、签名包与[设备离线测试](../android/app/src/androidTest/kotlin/com/aicompanion/localfirst/FishbowlNodeDeviceTest.kt)。双引擎、锁屏、进程回收、真实回执和功耗按真机结果单列。

<a id="regression"></a>
## 回归入口

- **先改错误预期。** [车主指令测试](../test/fishbowl_vehicle_owner_v580_test.dart)曾把条件上牌判为整轮只读。[消费参考测试](../test/fishbowl_allowance_v583_test.dart)曾断言 B01 应挡下超额购买。+584 已纠正这些预期。升级时保留普通未知动作、混合指令、零参考、高价、未报价、旧在途及附带动作对照用例。
- **看真实请求。** 对同一官方输入，比较工具是否可见、执行函数是否进入、最终请求数量和完整内容、官方回执、App 记录与正文。允许时要发出，明确命中底线只影响对应动作。不要只验 HTTP 成功、手填数据库或数工具调用。见 [Node 宿主](../tools/fishbowl/host.test.mjs)、[进程联调](../test/fishbowl_dsh_process_test.dart)、[车辆](../test/fishbowl_vehicle_wire_test.dart)和[回合](../test/fishbowl_dsh_turns_a_test.dart)。
- **看后续交付。** 覆盖串门非好友、同名、引号、取消、过期、错站、迟到回执、跨日账单、相同金额不同订单、重启和回档。见[聊天](../test/fishbowl_chat_continuity_a_test.dart)、[行程](../test/fishbowl_trip_integration_a_test.dart)、[核账](../test/fishbowl_wallet_sync_v576_test.dart)、[同步](../test/fishbowl_result_sync_a_test.dart)、[分享与补图](../test/fishbowl_media_delivery_a_test.dart)、[事件记忆](../test/fishbowl_event_memory_v570_test.dart)和[正文重试](../test/fishbowl_routing_v574_test.dart)。
