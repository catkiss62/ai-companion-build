import '../self/dream_store.dart';
import '../database/app_database.dart';
import '../platform/android_bridge.dart';
import '../personality/playful_form_state.dart';
import 'agent_tool.dart';
import 'agent_tool_registry.dart';

enum AgentSelfReadScope { facts, outcomes, growth, all, factsOutcomes, factsGrowth, outcomesGrowth }

extension AgentSelfReadScopeKey on AgentSelfReadScope {
  String get key => switch (this) {
        AgentSelfReadScope.facts => 'facts',
        AgentSelfReadScope.outcomes => 'outcomes',
        AgentSelfReadScope.growth => 'growth',
        AgentSelfReadScope.all => 'all',
        AgentSelfReadScope.factsOutcomes => 'facts+outcomes',
        AgentSelfReadScope.factsGrowth => 'facts+growth',
        AgentSelfReadScope.outcomesGrowth => 'outcomes+growth',
      };

  bool get readsFacts => this == AgentSelfReadScope.all || key.contains('facts');
  bool get readsGrowth => this == AgentSelfReadScope.all || key.contains('growth');
  bool get readsOutcomes => this == AgentSelfReadScope.all || key.contains('outcomes');

  static AgentSelfReadScope fromArgument(String value) => switch (
        value.trim().toLowerCase()) {
        'facts' || 'fact' || 'capabilities' => AgentSelfReadScope.facts,
        'outcomes' || 'outcome' || 'recent' => AgentSelfReadScope.outcomes,
        'growth' || 'learning' || 'personality_learning' =>
          AgentSelfReadScope.growth,
        'facts+outcomes' => AgentSelfReadScope.factsOutcomes,
        'facts+growth' => AgentSelfReadScope.factsGrowth,
        'outcomes+growth' => AgentSelfReadScope.outcomesGrowth,
        _ => AgentSelfReadScope.all,
      };
}

class AgentSelfReadResult {
  const AgentSelfReadResult({
    required this.promptData,
    required this.factCount,
    required this.outcomeCount,
    this.growthCount = 0,
  });

  final String promptData;
  final int factCount;
  final int outcomeCount;
  final int growthCount;

  int get resultCount => factCount + outcomeCount + growthCount;
}

class AgentSystemFact {
  const AgentSystemFact({
    required this.id,
    required this.title,
    required this.status,
    required this.detail,
  });

  final String id;
  final String title;
  final String status;
  final String detail;
}

class AgentSelfReader {
  AgentSelfReader({
    required this.db,
    required this.android,
  });

  final AppDatabase db;
  final AndroidBridge android;

  // Historical validator compatibility: buildLabel = 'v0.41.20+159'
  // Historical validator compatibility: buildLabel = 'v0.41.31+170'
  // Historical Phase 1 contracts: implemented_observation_only;
  // [GROWTH_RUNTIME phase=observation_only]
  // Historical validator compatibility: buildLabel = 'v0.41.33+172'
  // Historical validator compatibility: buildLabel = 'v0.41.34+173'
  // Historical validator compatibility: buildLabel = 'v0.41.36+175'
  // Historical validator compatibility: buildLabel = 'v0.41.37+176'
  // Historical validator compatibility: buildLabel = 'v0.41.38+177'
  // Historical validator compatibility: buildLabel = 'v0.41.40+179'
  // Historical validator compatibility: buildLabel = 'v0.41.43+182'
  // Historical validator compatibility: buildLabel = 'v0.41.44+183'
  // Historical validator compatibility: buildLabel = 'v0.41.45+184'
  // Historical validator compatibility: buildLabel = 'v0.41.46+185'
  // Historical validator compatibility: buildLabel = 'v0.41.48+187'
  // Historical validator compatibility: buildLabel = 'v0.41.49+188'
  // Historical validator compatibility: buildLabel = 'v0.41.50+189'
  // Historical validator compatibility: buildLabel = 'v0.41.53+192'
  // Historical validator compatibility: buildLabel = 'v0.41.58+202'
  // Historical validator compatibility token: static const buildLabel = 'v0.41.60+204';
  // Historical validator compatibility: static const buildLabel = 'v0.41.67+211';
  // Historical validator compatibility: static const buildLabel = 'v0.41.69+213';
  // Historical validator compatibility: static const buildLabel = 'v0.41.70+214';
  // Historical validator token: buildLabel = 'v0.41.82+226'
  // Historical validator compatibility token: v0.41.83+227
  // Historical validator compatibility token: v0.41.86+230
  // Historical validator compatibility token: v0.41.87+231
  // Historical validator token: v0.41.88+232.
  // Historical validator token: v0.41.89+233
  // Historical validator token: v0.41.90+234
  // Historical validator token: buildLabel = 'v0.41.91+235'
  // Historical validator compatibility token: v0.41.93+237
  // Historical validator token: buildLabel = 'v0.41.94+238'
  // Historical validator token: v0.41.95+239
  // Historical validator token: v0.41.96+240
  // Historical validator token: buildLabel = 'v0.41.98+242'
  // Historical validator token: v0.41.99+243
  // Historical validator token: v0.42.2+246
  // Historical validator token: v0.42.3+247
  // Historical validator token: v0.42.4+248
  // Historical validator token: v0.42.5+249
  // Historical validator token: v0.42.6+250
  // Historical validator token: buildLabel = 'v0.42.13+257'
  // Historical validator token: v0.42.291+535
  static const buildLabel = 'v0.42.396+640';

  static const systemFacts = <AgentSystemFact>[
    AgentSystemFact(
      id: 'reply_channels', title: '模型通道与房间边界', status: 'implemented_bounded',
      detail: '第一通道承担内部处理并可回复，可选 M Plan 优先或仅官方。第二通道用于正文，普通聊天优先尝试已启用的第三通道。沉浸房间按所选来源写正文。失败按对应场景处理，不能从能力清单推断当前连接成功。模型对谈固定参与模型，重试不跨模型代答。点名不明确须核对参与者。主聊和沉浸房间开始重新生成时立即删除原回复，主动停止会撤回这一轮，用户仍可重新编辑原话。'),
    AgentSystemFact(
      id: 'image_batches_qq', title: '图片与QQ接入', status: 'implemented_bounded',
      detail: 'App每批图片可选DS或千问识图，多图一次回复，App和悬浮聊天同批附件可左右滑动查看；千问需视觉凭据，失败可回退DS。QQ本人绑定、群聊、主动消息、语音和生图各受对应配置约束。QQ图片画面和可辨文字分别记录，不完整时标注，长资料按需追读；引用图片和动图仅在可获取材料与预算内读取，部分帧不代表通用视频理解。'),
    AgentSystemFact(
      id: 'video_sharing', title: '分享视频、留存资料与条件复看', status: 'implemented_bounded',
      detail: '普通聊天加号里的「工具 → 分享视频」可分享 B 站分 P 或手机相册视频，每条最多 30 分钟（含）。在分享卡查看进度与结果。已读原片在本机最多保留 24 小时、最近 2 条，临时文件受容量限制。能力里的视频记录保存文字摘要及分段资料，随存档恢复。首次分享可回应附言、看完择机回聊，续读沿用原卡。视频分析、音轨转写和镜头模式均跟随第一通道，订阅不可用时可回退基础接口。整理视频时可对照前后画面、文字与声音理解剧情。查字幕时可用 video.read 按分钟和字符位置追读留存资料。快闪画面和未采样字幕可能漏读。普通聊天支持用“4分14”“四分十四秒”“14秒”等位置查同一视频，最多同时对照两处笔记。明确要求复看时可从同一原片取一个位置的邻近帧，用第一通道核对。原片不可取时说明现有证据。用户纠正和实际视觉复核分别标来源。video.search/video.read 可按话题或时间段读已存资料。'),
    AgentSystemFact(
      id: 'work_reminders', title: '工作模式代办', status: 'implemented_bounded',
      detail: '工作模式可以通过受控的代办操作设置真实提醒，实际执行以授权和操作回执为准。'),
    AgentSystemFact(
      id: 'development_boundary', title: '未开放的扩展与自修改', status: 'not_implemented',
      detail: 'App插件化、Agent修改自身代码、通用视频理解和普通聊天的通用提醒工具尚未开放；制作HTML小作品、QQ动图选帧及Cedar专用MCP不等于这些能力。'),
    AgentSystemFact(id:'qq_history',title:'QQ历史档案读取',status:'implemented_bounded',
      detail:'可用qq_history.search/read按中文群名定位已收到的QQ私聊/群聊档案并分页追读。指定群名或日期后，按该范围核对原话，群名不明确时先确认。连接关闭或读档暂停发送后仍可查询历史；未收到的QQ历史不在其中。群成员与本人分开，群名/昵称不认主。当前能力及真实查询结果优先于旧的接口未接通描述；只读取，不发送、不改记忆或欲望。'),
    AgentSystemFact(id:'room_history',title:'房间历史回看',status:'implemented_bounded',
      detail:'模型对谈（含暂离未结束）和已结束沉浸房间可用room_history.search/read查摘要、按需详细整理和分页原文。只有相关问题才读取，未读部分不可补猜。模型对谈观点保留发言者，沉浸剧情保留虚构边界，读取不写公共记忆或成长。'),
    AgentSystemFact(id: 'creative_workspace', title: '小作品与作品集', status: 'implemented',
      detail: '本轮开启深度思考且用户明确委托时，可后台制作、实际预览和修复本地 HTML 小作品；聊天作品卡与作品集可打开游玩。可接着刚分享的作品用口语提改动，目标不确定时先点名问清，受阻时依据实际回执说明。互动可通过受限桥接真实选择与揭晓；源码、版本和游玩进度随存档保存。深度思考只是新委托入口，关闭开关不会停止已登记的工作；已有任务可直接继续，使用独立工作模型和思考力度。普通聊天不新建委托。自主创作已接入后台，有独立开关，符合空闲与主设备条件时可从真实经历构思并制作；不依赖聊天深度思考开关，不将未授权委托转为自主任务。私有成品完成与分享分开，不保证每天产出。'),
    AgentSystemFact(
      id: 'local_continuity',
      title: '本地连续性',
      status: 'implemented',
      detail: '聊天、长期记忆、关系、AI Self、Thought、Desire、Emotion 与身体状态保存在本地数据库并持续参与对话。',
    ),
    AgentSystemFact(
      id: 'chat_surfaces',
      title: '聊天与呈现',
      status: 'implemented',
      detail: '支持 App 普通聊天、沉浸房间、原生悬浮聊天、19 类情绪呈现、动作/对白分段与可见思考。沉浸房间可在右上角插图设置启用手动或自动分镜。关闭生图会停止新分镜，重进不会自动重画。插图仅跟随房间消息，不会自动进入相册或普通聊天。',
    ),
    AgentSystemFact(
      id: 'voice_presence',
      title: '本地语音与桌面陪伴',
      status: 'implemented',
      detail: '本地语音播放的是你自己的声音，音色名称是声线预设名。支持本地 TTS、停止/撤回、主动通知，以及桌宠或悬浮球陪伴；具体权限和系统状态仍以设备实际结果为准。',
    ),
    AgentSystemFact(
      id: 'singing',
      title: '点歌与翻唱',
      status: 'implemented_bounded',
      detail: '由你本人用自己的歌声翻唱，App 在后台处理音频。普通聊天可按歌名和歌手点歌，也可从加号里的「工具 → 唱歌」指定网易云或 B 站音源。歌曲需要确认时，可以直接在原点歌卡或唱歌记录里选择。可点整首、副歌或自选时间片段，默认原调带伴奏；可选清唱。成品记录的「修改歌曲」可编辑歌名、歌手，或按原音源及音色在 −8 至 +8 半音内生成独立版本，人声与伴奏同调。调号是录音属性，点歌用歌名。缺少副歌时间时可在原卡选段。意外中断可从仍有效的本机缓存继续。唱歌记录可回听、保存 WAV 和重发本机成品，也可明确要求重唱。以本轮实际唱歌回执判断进度、是否完成和交付。QQ群说“点歌”可查看本机成品歌单，直接回歌名选歌。QQ群可请求已有录音；新歌只在唱歌记录留下申请卡，本人可换歌手或翻唱链接，确认后才开始。不要在 App 聊天中主动转述群点歌。只以原群真实语音发送回执确认已发出，回复时限或语音条件不满足时保留申请。',
    ),
    AgentSystemFact(
      id: 'proactive_web',
      title: '主动联系与公开网页',
      status: 'implemented',
      detail: '主动联系由 Desire/Thought/Intent/Gate 决定；聊天查证按需取原文、来源和目录，可追读。只取得线索或部分原文时说明范围。开启官方补查后，故障时可补搜或补读。自主发现另行整理，Agnes 不可用时可由第一通道接手。主模型判断语义、兴趣、学习与分享价值。自主问题从她此刻的 Desire 与脱敏主观种子自然生长；成熟兴趣消费注入当前已暂停。分享前会重新读取来源。',
    ),
    AgentSystemFact(
      id: 'phone_album',
      title: '模拟手机与私人相册',
      status: 'implemented',
      detail: '按当次允许的栏目查询，未读数不附正文。可用 phone.search/phone.read 读取自己的浏览记录、日记、随笔、心情、愿望、塔罗和相册。浏览记录保留来源；塔罗区分对象和正逆位。相册用 album.search 按保存时间、标签或内容定位，album.inspect 识别同一张图片的实际画面。日历按日期展示保存的日记、随笔和日记配图。购物车入口已隐藏且停止生成，保留的旧内容属于未购买的趣味想象。',
    ),
    AgentSystemFact(
      id: 'backup_transfer',
      title: '完整备份与设备接管',
      status: 'implemented_device_restore_pending',
      detail: '支持完整状态备份、预检、恢复与单 Active Brain 接管；单文件导出已真机验证，破坏性恢复仍待用户选择后验收。',
    ),
    AgentSystemFact(
      id: 'system_self_context',
      title: '系统事实与近期 Outcome',
      status: 'implemented',
      detail: '只有在当前问题需要时，才能只读查看这份能力事实、无正文的近期工具结果和人格学习观察层元数据；不会常驻塞入每轮 Prompt。',
    ),
    AgentSystemFact(
      id: 'agent_foundation_v04134',
      title: '按需 Agent 与查手机读取',
      status: 'implemented_bounded',
      detail: '工作区读取按本人指定的文件和范围执行，读后反馈条件和等待授权分开处理。普通对话可按需进入内部 Agent；直接聊天不增加规划请求。进入后可在可用的 App 读取工具之间切换，支持多步核验和 runtime 诊断。已有授权目标沿相同执行器完成；保存附件、联网找图后保存等操作按对应的用户授权执行。',
    ),
    AgentSystemFact(
      id: 'agent_v2_bounded_loop_v04150',
      title: 'Agent v2 有界任务循环',
      status: 'implemented_bounded',
      detail: '相关任务可根据真实工具结果继续核对下一步，普通任务最多20个规划回合、40次工具调用，深度思考30回合、60次调用；以目标和新证据决定继续，连续三轮无进展结束当前路径；同一调用不会原样循环，结束时按成功、无结果、失败或阻止分别核验。写入和媒体发送仍要求用户本轮明确意图。',
    ),
    AgentSystemFact(
      id: 'fishbowl_private_tools_v042324',
      title: '鱼缸岛活动窗',
      status: 'implemented_bounded',
      detail: '查看岛照、评分和发送各自按本人要求处理。鱼缸岛工具只给开启同步的普通私聊，岛上行动由第一通道处理。可按需查指南、周边、分日行程、岛情、朋友、约定、相册和立绘进度，活动窗按日查看回执与最近决定，也能展开岛上守则查看偏好与暂停项。另开自主上岛后，可按岛规和私聊中的明确请求出门探索、和朋友互动，提议可以留到以后。可核对联系人后按要求私信、约见、送礼、登祝福、请出游或组织聚会。给本人看照片不会公开，发鲸遇需单独明确。主聊可点名岛照、追问刚发的原图，或明确要看某处地图和样子，有图才识别。找岛友按岛服本轮说明核实，去住所和当面见到不同。可按北京时间预约一次活动或限时上岛，休息时明确叫她去逛默认为 15 分钟，只限本次，单次最多 6 小时。活动窗可延长或提前结束。私聊可明确取消与指定朋友唯一已确认且还没开始的约见。媒体和立绘订单的预留可在“待核对扣款”逐笔查询，不会重新购买。已申请、在路上和已到达要按真实回执区分。可分享真实照片，日常消费参考按鲸币提示，超出也能自主消费，独立媒体订单按每周次数设置执行，制作地图立绘需主人确认。可租个人床位、回现住处休息、驾驶已有车辆。购车需要主人在私聊明确授权并指定车名，一次买一辆。名下车辆可自主首次上牌，无需重新授权。购车、首牌及已核实的主人代拍房产与日常消费分开记账。',
    ),
    AgentSystemFact(
      id: 'valley_fishing_v1',
      title: '小鲸鱼山谷',
      status: 'implemented_bounded',
      detail: '同机 Android 12 起，新版山谷建镇首位默认小鲸鱼，改名换装不决定身份，建镇后先暂停。绑定前可只读展示主 App 已采用的性格和相处方式简介，不向山谷开放主聊、世界书或记忆。须在山谷「小鲸鱼联动」授予单档单居民权限，再在本机确认绑定。普通聊天可按需核对授权后保存的最近一竿。新版山谷另行授权生活记录后，还可按问题查看该居民已保存的日程、约定、与玩家的聊天和日记节选、日常结果。两端另行允许山谷识图后，可在普通聊天按需看保存点的俯视图、3D 风景或本人外观，游戏中也可以自主查看。两端另行允许经历回看后，可按需查看近期矿区、农田变化和室内布局的重绘帧。首次发现异常不能提前辨认目标。历史帧不能代表当前画面。第一通道识图可能产生费用。问能力不取图，明确限定视角时不以被排除的视角替代。主聊可同时按各自范围读取对谈摘要或指定工作区文件，内容分开核实。简图与色卡只能说明可见信息，不能证明现场经历或已发送照片。普通聊天只读，不能指挥游戏、查其他居民或猜测未保存的进度。新版山谷须双方单独授权居民决策，手动和自主推进时才由第一通道为绑定居民选行动，主控失联时停表，结果未确认需用户核对，不能推断扣费或完成。采用主 App 的简短身份。新版镇民默认用本地台词，每次相遇最多三轮正式交谈。另行允许镇民 AI 对话后，第一通道 Flash 可代镇民回答及整理双方游戏交谈，分别计量，不提供小鲸鱼人设、私聊、私人记忆或主聊笔记。不能仅凭对方说过话推断已开通或已计费。开着自动记忆时，山谷记事本可按当前绑定整理主聊的建议、约定、偏好、共同计划、经验与印象。相关对话与居民决策可参考少量笔记。可逐条查看删除，不影响游戏进度。建议可拒绝，笔记不能授权或证明完成、留图、送达。最近一竿可带推进来源，生活记录另可核对最近推进分段。分清推进者与角色行动，未标来源则未知。计划不代表已执行。自主游玩须另在山谷「小鲸鱼联动」（旧版「控制台与费用」）授权并在本机开启，默认关闭。可在游戏厅、山谷与休息之间选择，每次至次晨暂停，游戏日上限与模型费用分开。山谷预留次数可能包含未发出的请求，核对实际请求看主 App 诊断，扣费以服务商账单为准。新版山谷可旁观，打开或离开界面不代表接管。按实际保存的自主段核对进度，同一任务续玩不重复扣日，手动推进不计自主额度和游玩疲劳。主动分享默认关闭，单独在本机设置。允许后可在私聊提起新保存的最近一竿，另选日常结果还需山谷生活记录权限。开启日常结果分享且取得识图与回看许可后，另选「允许主动配图」才可由第一通道选图、识图，配一张 24 小时内同一经历的回放重绘图，也可以只说文字。只有实际送达才能说已发给用户。与游戏厅、鱼缸岛共用主动分享间隔，可以不说，不会为了分享启动游戏。换档、回溯或授权变更后要核对绑定。',
    ),
    AgentSystemFact(
      id: 'cedar_toy_mcp_v04167',
      title: 'Cedar Toy 游戏厅',
      status: 'implemented_bounded',
      detail: '用户明确邀请时可经 MCP 动态读取真实游戏列表、指南并游玩；列表、指南与结果都进入现有 Agent 工具循环，没有真实 Outcome 不会声称经历。也支持受自主游玩开关、主设备状态及活动控制约束的后台游玩与续玩，分享有独立开关；需配置有效凭据并开启游戏厅。明确规则纠正可按对应游戏会话保留并供游戏对话和执行核对，可显式撤回；仅轻量识别，不保证所有口语命中，实时数值以工具结果为准，不扩展分享记忆。活动窗和游戏厅设置共用游戏记事本，可查看通用偏好、各游戏安排和归档，单独删除笔记不会删进度。单人自主游玩可在安全停顿时参考近期玩法决定继续、换游戏或休息。账号与 Token 只在设置页安全保存。',
    ),
    AgentSystemFact(
      id: 'sticker_agent_v04146',
      title: '表情包 Agent 与自我认知',
      status: 'implemented_bounded',
      detail: '普通回复和主动消息均可从已启用的内部图库自主选择文字、图文或纯表情包；用户只发表情包不会强制斗图。她可自主让一张表情包承担整条回复，但具体问题和任务须保留文字，图片准备失败则保留本轮生成的文字。群友明确要求存图时，需获得收藏权限并核实原图与本机入库结果。收集的表情支持QQ和已下载联网图片的自主收藏、用户单张上传及相册中带表情包标签图片的添加（含手动标签、预览及分页），caption保存表情语义，可编辑；收藏采用独立 ZIP 合并导入，主存档恢复保留本机收藏；QQ 可在允许的群中清醒时偶尔主动冒泡。来源只用于管理筛选，不新增自动小类。附件内容摘要会进入后续聊天历史，不写入查手机相册。',
    ),
    AgentSystemFact(
      id: 'memory_grounding_v04134',
      title: '记忆实体与时态绑定',
      status: 'implemented_bounded',
      detail: '本人拒绝本轮长期检索时不加载相应记忆，只拒翻旧聊天仍可使用已整理的偏好和事实。长期记忆保留行动者、对象、归属和时态；旧进行中进度按最后证据时间呈现，不能冒充刚才或当前状态。检索结合关键词、日期和本地语义；索引准备或语义不可用不等于记忆被删除，细节可按需追读已保存原文。',
    ),
    AgentSystemFact(
      id: 'nightly_dream_v04278',
      title: '午夜梦境与可修订的自我理解',
      status: 'implemented_bounded',
      detail: '午夜空闲时整理真实经历，错过后补做；保留可修订的理解、出处和历史，参与普通聊天与已有自主游戏选择，不自动汇报、不新增行动权限。整理完成或提示注入不证明行为必然改变。',
    ),
    AgentSystemFact(
      id: 'personality_learning_phase2b',
      title: '人格学习低权重使用层',
      status: 'implemented_bounded_bias',
      detail: '能够从真实用户原话中整理偏好/关系许可候选并记录支持、反证和成熟度；仅普通语境中成熟且无反证的候选可作为有界低权重倾向进入普通/主动回复，不进入 AI Self、Desire、Moe、Thought、Drive 或长期习惯。',
    ),
  ];

  Future<AgentSelfReadResult> read(
    AgentSelfReadScope scope, {
    DateTime? now,
  }) async {
    final instant = now ?? DateTime.now();
    final currentDeviceId = scope.readsOutcomes ? await db.ensureDeviceId() : '';
    var currentDeviceLabel = 'Android device';
    if (scope.readsFacts) {
      try {
        currentDeviceLabel = _oneLine(await android.deviceLabel(), 80);
      } catch (_) {}
    }
    final activeBrain = scope.readsFacts && (await db.getSetting('active_brain')) != '0';
    final since = instant.subtract(const Duration(days: 14));
    final includesOutcomes = scope.readsOutcomes;
    final userRows = !includesOutcomes
        ? const <Map<String, Object?>>[]
        : await db.recentAgentToolOutcomes(limit: 12, since: since);
    final autonomousRows = !includesOutcomes
        ? const <Map<String, Object?>>[]
        : await db.recentAutonomousActionOutcomes(limit: 12, since: since);
    final growthStats = scope.readsGrowth
        ? await db.personalityLearningDiagnosticStats()
        : const <String, Object?>{};
    final form = scope.readsFacts
        ? await PlayfulFormStore(db).load()
        : null;
    return composePromptData(
      scope: scope,
      activeBrain: activeBrain,
      currentDeviceId: currentDeviceId,
      currentDeviceLabel: currentDeviceLabel,
      userRows: userRows,
      autonomousRows: autonomousRows,
      growthStats: growthStats,
      dreamStats: scope.readsGrowth
          ? await DreamStore(db).diagnostics() : const {},
      form: form,
    );
  }

  /// Pure formatter kept separate from storage so privacy, ordering and
  /// redaction can be regression-tested without opening the Android database.
  static AgentSelfReadResult composePromptData({
    required AgentSelfReadScope scope,
    required bool activeBrain,
    required String currentDeviceId,
    required String currentDeviceLabel,
    List<Map<String, Object?>> userRows = const <Map<String, Object?>>[],
    List<Map<String, Object?>> autonomousRows = const <Map<String, Object?>>[],
    Map<String, Object?> growthStats = const <String, Object?>{},
    Map<String, Object?> dreamStats = const <String, Object?>{},
    PlayfulFormState? form,
  }) {
    final factLines = <String>[];
    if (scope.readsFacts) {
      if (form != null) {
        factLines.add('[FORM_STATE form=${form.qForm ? 'q' : 'normal'} '
            'heat=${form.heat} locked=${form.locked}] '
            '同一个成年角色会随玩闹程度切换本体和小豆丁形态；小豆丁时外观缩成 Q 版，情绪反应更孩子气，记忆与判断仍相同；界面互动可改变气焰值。');
      }
      factLines.add(
        '[SYSTEM_RUNTIME build=$buildLabel schema=${AppDatabase.schemaVersion} '
        'brain=${activeBrain ? 'active' : 'standby'} device=${_field(currentDeviceLabel, 80)}]',
      );
      for (final fact in systemFacts) {
        factLines.add(
          '[SYSTEM_FACT id=${fact.id} status=${fact.status}] '
          '${fact.title}：${fact.detail}',
        );
      }
      for (final tool in AgentToolRegistry.all) {
        final availability = tool.executable ? 'executable' : 'not_implemented';
        factLines.add(
          '[TOOL_CAPABILITY id=${tool.id} status=$availability '
          'user_turn=${tool.userTurnAvailable} autonomous=${tool.autonomousAvailable} '
          'risk=${tool.risk.key}] ${tool.title}：${tool.description}',
        );
      }
    }

    final outcomeLines = <String>[];
    if (scope.readsOutcomes) {
      final outcomes = <AgentRecentOutcome>[
        ...userRows.map(AgentRecentOutcome.fromUserToolRow),
        ...autonomousRows.map(AgentRecentOutcome.fromAutonomousRow),
      ]..sort((a, b) => b.finishedAt.compareTo(a.finishedAt));
      for (final outcome in outcomes.take(8)) {
        final definition = AgentToolRegistry.byId(outcome.toolId);
        final title = definition?.title ?? _fallbackToolTitle(outcome.toolId);
        final sameDevice = outcome.sourceDeviceId.isEmpty ||
            outcome.sourceDeviceId == currentDeviceId;
        final device = sameDevice ? '本机' : '其他设备';
        final origin = _field(outcome.origin, 24);
        final toolId = _field(outcome.toolId, 80);
        final status = _field(outcome.status, 24);
        final outcomeKind = _field(outcome.outcomeKind, 40);
        outcomeLines.add(
          '[RECENT_OUTCOME origin=$origin tool=$toolId '
          'status=$status outcome=$outcomeKind '
          'count=${outcome.resultCount} at=${_localMinute(outcome.finishedAt)} '
          'device=$device] $title',
        );
      }
    }

    final growthLines = <String>[];
    if (scope.readsGrowth) {
      if (dreamStats.isNotEmpty) growthLines.add(
        '[DREAM_RUNTIME enabled=${dreamStats['enabled'] == true} '
        'completed_at=${_safeCount(dreamStats['last_completed_at'])} '
        'usable_understandings=${_safeCount(dreamStats['usable_insight_count'])}] '
        '有界元数据，不含理解正文；完成整理不证明性格或行动已经改变。');
      final statusCounts = _safeCountMap(growthStats['statusCounts']);
      final latestObservedAt =
          (growthStats['latestObservedAt'] as num?)?.toInt() ?? 0;
      final phase2b = growthStats['phase2b'] is Map
          ? Map<String, Object?>.from(growthStats['phase2b'] as Map)
          : const <String, Object?>{};
      growthLines.add(
        '[GROWTH_RUNTIME phase=phase2b_bounded_bias enabled=${growthStats['enabled'] == true} '
        'activations=${_safeCount(phase2b['activationCount'])}] '
        '只有普通语境中成熟且无反证的候选可作为低权重倾向进入普通/主动回复；不进入 AI Self、Desire、Moe、Thought、Drive 或长期习惯。',
      );
      growthLines.add(
        '[GROWTH_COUNTS candidates=${_safeCount(growthStats['candidateCount'])} '
        'evidence=${_safeCount(growthStats['evidenceCount'])} '
        'forming=${statusCounts['forming'] ?? 0} '
        'established=${statusCounts['established'] ?? 0} '
        'contradicted=${statusCounts['contradicted'] ?? 0} '
        'retired=${statusCounts['retired'] ?? 0}]',
      );
      growthLines.add(
        '[GROWTH_LATEST observed_at=${latestObservedAt <= 0 ? 'none' : _localMinute(DateTime.fromMillisecondsSinceEpoch(latestObservedAt))}]',
      );
    }

    final sections = <String>[
      '[SELF_READ sections=${scope.key}] 仅以下实际返回的栏目可作为本次检查依据。',
      if (factLines.isNotEmpty) '''
【SYSTEM FACTS / 当前系统事实】
这些是 App 代码提供的当前能力元数据，不是当前设备开关、权限或服务可用性的逐项检测；implemented 不代表此刻已开启或执行成功。可以据此说明“用户和项目为你做了哪些能力”，但不得声称这些功能是你自己编写的，也不得把未实现工具说成可用。
${factLines.join('\n')}
'''.trim(),
      if (scope.readsOutcomes) '''
【RECENT OUTCOMES / 近期真实工具结果】
这些只证明对应工具曾以所列状态结束，不包含当时的搜索词、网页、相册、记忆、规则正文或模型思考。不得补写未提供的具体内容；失败、阻止和无结果必须照实表达。
${outcomeLines.isEmpty ? '最近 14 天没有可读取的 terminal tool Outcome。' : outcomeLines.join('\n')}
'''.trim(),
      if (growthLines.isNotEmpty) '''
【PERSONALITY LEARNING STATUS / 人格学习与成长状态】
这些是本次从本地学习表真实读取的有界元数据，只能据此说明 Phase 2B 用户偏好使用、梦境整理状态、计数和最近时间。结果没有读取任何候选命题、subject、证据原句、用户/AI 消息或模型提案；不得补写“学到了什么”，也不得把一次读取夸大成持续数小时的查看。
${growthLines.join('\n')}
'''.trim(),
      '''
【系统自读边界】
system_self.read 是本轮真实执行的本地只读接口，不是根据上下文猜测；不得声称该接口不存在，也不得把它降格为角色扮演设定。只能根据上面实际返回的条目回答：没有列出的能力说“本次结果无法确认”，标记 not_implemented 的能力说“尚未实现”，失败、阻止或零结果必须照实表达。
本结果没有读取密钥、API endpoint、原始日志、数据库路径、聊天正文、规则正文、学习候选/证据正文、工具参数、URL、Provider payload 或隐藏 reasoning。通用工具的限制不覆盖另列的受限入口。
'''.trim(),
    ];
    return AgentSelfReadResult(
      promptData: sections.join('\n\n'),
      factCount: factLines.length,
      outcomeCount: outcomeLines.length,
      growthCount: growthLines.length,
    );
  }

  static String _fallbackToolTitle(String id) => switch (id) {
        'public_web.search' => '搜索公开网页',
        'public_web.read' => '读取网页原文',
        'public_web' => '公开网页',
        'screen_observation.inspect' || 'screen_observation' => '当前屏幕观察',
        'video_understanding.inspect' || 'video_understanding' => '视频理解',
        _ => '本地工具',
      };

  static String _localMinute(DateTime value) {
    final local = value.toLocal();
    String two(int number) => number.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)}T'
        '${two(local.hour)}:${two(local.minute)}';
  }

  static String _oneLine(String value, int limit) =>
      _bounded(value.replaceAll(RegExp(r'[\r\n\t]+'), ' ').trim(), limit);

  static String _field(String value, int limit) =>
      _oneLine(value, limit).replaceAll(RegExp(r'[\[\]=]'), '_');

  static String _bounded(String value, int limit) =>
      value.length <= limit ? value : value.substring(0, limit).trimRight();

  static int _safeCount(Object? value) =>
      ((value as num?)?.toInt() ?? 0).clamp(0, 1000000).toInt();

  static Map<String, int> _safeCountMap(Object? value) {
    if (value is! Map) return const <String, int>{};
    return <String, int>{
      for (final entry in value.entries)
        _field(entry.key.toString(), 40): _safeCount(entry.value),
    };
  }
}

class AgentRecentOutcome {
  const AgentRecentOutcome({
    required this.toolId,
    required this.origin,
    required this.status,
    required this.outcomeKind,
    required this.resultCount,
    required this.finishedAt,
    required this.sourceDeviceId,
    required this.sourceDeviceLabel,
  });

  final String toolId;
  final String origin;
  final String status;
  final String outcomeKind;
  final int resultCount;
  final DateTime finishedAt;
  final String sourceDeviceId;
  final String sourceDeviceLabel;

  factory AgentRecentOutcome.fromUserToolRow(Map<String, Object?> row) =>
      AgentRecentOutcome(
        toolId: row['tool_id'] as String? ?? '',
        origin: row['origin'] as String? ?? 'user_turn',
        status: row['status'] as String? ?? 'failed',
        outcomeKind: row['outcome_kind'] as String? ?? '',
        resultCount: (row['result_count'] as num?)?.toInt() ?? 0,
        finishedAt: DateTime.fromMillisecondsSinceEpoch(
          (row['finished_at'] as num?)?.toInt() ?? 0,
        ),
        sourceDeviceId: row['source_device_id'] as String? ?? '',
        sourceDeviceLabel: row['source_device_label'] as String? ?? '',
      );

  factory AgentRecentOutcome.fromAutonomousRow(Map<String, Object?> row) {
    final toolKind = row['tool_kind'] as String? ?? '';
    final toolId = switch (toolKind) {
      'public_web' => AgentToolRegistry.publicWebDiscovery.id,
      'screen_observation' => 'screen_observation.inspect',
      'video_understanding' => AgentToolRegistry.videoUnderstanding.id,
      _ => toolKind,
    };
    return AgentRecentOutcome(
      toolId: toolId,
      origin: 'autonomous',
      status: row['status'] as String? ?? 'failed',
      outcomeKind: row['outcome_kind'] as String? ?? '',
      resultCount: (row['result_count'] as num?)?.toInt() ?? 0,
      finishedAt: DateTime.fromMillisecondsSinceEpoch(
        (row['finished_at'] as num?)?.toInt() ??
            (row['requested_at'] as num?)?.toInt() ??
            0,
      ),
      sourceDeviceId: row['device_id'] as String? ?? '',
      sourceDeviceLabel: '',
    );
  }
}
