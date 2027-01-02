import '../models/autonomous_action.dart';
import 'agent_tool.dart';

/// The single capability catalog used by both direct chat work and autonomous
/// Desire actions. A registry entry describes a real capability; it never
/// grants Android permission or turns a prompt-only Skill into executable code.
class AgentToolRegistry {
  const AgentToolRegistry._();

  static const creativeStop = AgentToolDefinition(
    id: 'creative_work.stop', title: '暂停作品制作',
    description: '用户本轮明确要求停止制作时暂停已有作品任务；不开始、重做或修改作品。',
    risk: AgentToolRisk.proposal, executable: true,
    userTurnAvailable: true, autonomousAvailable: false,
  );
  static const creativeCommission = AgentToolDefinition(
    id: 'creative_work.commission', title: '委托制作小作品',
    description: '仅在本轮深度思考中明确要求制作或修改时，将 HTML 小作品委托交给后台。闲聊、评价、设想不执行。',
    risk: AgentToolRisk.proposal, executable: true,
    userTurnAvailable: true, autonomousAvailable: false,
  );

  static const publicWebSearch = AgentToolDefinition(
    id: 'public_web.search',
    title: '搜索公开网页',
    description: '搜索公开网页，提供来源、读取范围及可引用的原文。只有线索时另行标明。',
    risk: AgentToolRisk.readOnly,
    executable: true,
    userTurnAvailable: true,
    autonomousAvailable: false,
  );
  static const publicWebRead = AgentToolDefinition(
    id: 'public_web.read', title: '读取网页原文',
    description: '读取指定公开网页，返回阅读状态、来源目录和可追读的原文证据。',
    risk: AgentToolRisk.readOnly, executable: true,
    userTurnAvailable: true, autonomousAvailable: false,
  );
  // Scheduler-only capability. Keeping this distinct from publicWebSearch
  // prevents an autonomous model turn from gaining arbitrary web access while
  // allowing the budgeted Desire discovery engine to pass the registry gate.
  static const publicWebDiscovery = AgentToolDefinition(
    id: 'public_web.discover_autonomous',
    title: '自主发现公开网页',
    description: '由欲望系统在预算、隐私与来源核验约束下发起一次只读公开网页发现。',
    risk: AgentToolRisk.readOnly,
    executable: true,
    userTurnAvailable: false,
    autonomousAvailable: true,
  );
  static const rulesRead = AgentToolDefinition(
    id: 'rules.read',
    title: '读取当前规则',
    description: '从本地数据库读取七大规则或指定规则，不修改内容。',
    risk: AgentToolRisk.readOnly,
    executable: true,
    userTurnAvailable: true,
    autonomousAvailable: true,
  );
  static const memorySearch = AgentToolDefinition(
    id: 'memory.search',
    title: '检索本地记忆',
    description: '按当前问题检索本地长期记忆、历史版本与未完成话题。',
    risk: AgentToolRisk.readOnly,
    executable: true,
    userTurnAvailable: true,
    autonomousAvailable: false,
  );
  static const arcadeRecent = AgentToolDefinition(
    id: 'arcade.recent_results', title: '核对游戏厅本地战绩',
    description: '普通私聊按需读取游戏厅已保存的结果，不切换游戏或推进进度。',
    risk: AgentToolRisk.readOnly, executable: true,
    userTurnAvailable: true, autonomousAvailable: false,
  );
  static const valleyFishing = AgentToolDefinition(
    id: 'valley.latest_fishing', title: '核对山谷最近一竿',
    description: '普通聊天明确问起钓鱼时，只读本机已绑定居民随档保存的最近一竿。',
    risk: AgentToolRisk.readOnly, executable: true,
    userTurnAvailable: true, autonomousAvailable: false,
  );
  static const valleyFacts = AgentToolDefinition(
    id: 'valley.saved_facts', title: '核对山谷生活记录',
    description: '普通聊天按问题只读已授权、已绑定居民随档保存的有限游戏经历。',
    risk: AgentToolRisk.readOnly, executable: true,
    userTurnAvailable: true, autonomousAvailable: false,
  );
  static const workspaceLookup = AgentToolDefinition(
    id:'workspace.lookup',title:'回看工作区',description:'按用户明确要求查看工作任务或指定文件的原文。',
    risk:AgentToolRisk.readOnly,executable:true,userTurnAvailable:true,autonomousAvailable:false,
  );
  static const qqHistorySearch = AgentToolDefinition(
    id:'qq_history.search',title:'查找QQ档案与群记录',
    description:'只读查询已归档QQ私聊/群聊目录；按中文群名定位，唯一目标可直接带回近期原文。连接关闭仍可查已有档案，不等于联网读取全部QQ。',
    risk:AgentToolRisk.readOnly,executable:true,userTurnAvailable:true,autonomousAvailable:false,
  );
  static const qqHistoryRead = AgentToolDefinition(
    id:'qq_history.read',title:'追读QQ档案原文',
    description:'按QQ目录返回的真实会话ID、消息序号或分页位置追读原文；区分群友与本人，保留来源，不授予发送或认主权限。',
    risk:AgentToolRisk.readOnly,executable:true,userTurnAvailable:true,autonomousAvailable:false,
  );
  static const chatHistorySearch = AgentToolDefinition(
    id: 'chat_history.search', title: '查找聊天原文目录',
    description: '按原文关键词、实际发言日期或记忆ID查普通聊天目录，包含没有提炼成记忆的细节。',
    risk: AgentToolRisk.readOnly, executable: true,
    userTurnAvailable: true, autonomousAvailable: false,
  );
  static const chatHistoryRead = AgentToolDefinition(
    id: 'chat_history.read', title: '按需追读聊天原文',
    description: '按目录句柄、真实来源ID或分页游标读取历史原话和前后文，不新增记忆或行动许可。',
    risk: AgentToolRisk.readOnly, executable: true,
    userTurnAvailable: true, autonomousAvailable: false,
  );
  static const albumSearch = AgentToolDefinition(
    id: 'album.search',
    title: '回想已存相册',
    description: '按内容检索或按保存时间浏览自己的 App 相册，可按标签筛选。返回图片句柄和已存索引，观察画面继续用 album.inspect。',
    risk: AgentToolRisk.readOnly,
    executable: true,
    userTurnAvailable: true,
    autonomousAvailable: false,
  );
  static const albumInspect = AgentToolDefinition(
    id: 'album.inspect',
    title: '看已存相册的图片',
    description: '用当前识图设置观察一张相册图片的实际像素。用目录或手机记录返回的 handle；明确指最新或刚画完时可按最新及标签定位。',
    risk: AgentToolRisk.readOnly,
    executable: true,
    userTurnAvailable: true,
    autonomousAvailable: false,
  );
  static const deviceContextRead = AgentToolDefinition(
    id: 'device_context.read',
    title: '查看当前手机状态',
    description: '读取当前 App 名称、屏幕/锁屏状态与粗粒度忙碌度。',
    risk: AgentToolRisk.readOnly,
    executable: true,
    userTurnAvailable: true,
    autonomousAvailable: false,
  );
  static const systemSelfRead = AgentToolDefinition(
    id: 'system_self.read',
    title: '读取自身系统事实',
    description: '只读查看当前真实能力、未实现边界与无正文的近期工具 Outcome。',
    risk: AgentToolRisk.readOnly,
    executable: true,
    userTurnAvailable: true,
    autonomousAvailable: false,
  );
  static const roomHistorySearch = AgentToolDefinition(
    id:'room_history.search',title:'查找房间历史',
    description:'只读查找模型对谈（含暂离未结束）或已结束沉浸房间，返回带来源的目录和摘要。',
    risk:AgentToolRisk.readOnly,executable:true,userTurnAvailable:true,autonomousAvailable:false,
  );
  static const roomHistoryRead = AgentToolDefinition(
    id:'room_history.read',title:'回看房间记录',
    description:'按句柄读取房间摘要、按需详细整理或有界分页原文；不写公共记忆。',
    risk:AgentToolRisk.readOnly,executable:true,userTurnAvailable:true,autonomousAvailable:false,
  );
  static const videoSearch = AgentToolDefinition(
    id:'video.search', title:'查找分享过的视频', description:'按主题、日期或标题查询用户分享的视频目录。',
    risk:AgentToolRisk.readOnly, executable:true, userTurnAvailable:true, autonomousAvailable:true,
  );
  static const videoRead = AgentToolDefinition(
    id:'video.read', title:'回看已分享的视频', description:'按真实视频记录标识读取已保存的摘要、时间段、字幕和画面笔记。',
    risk:AgentToolRisk.readOnly, executable:true, userTurnAvailable:true, autonomousAvailable:true,
  );
  static const phoneSearch = AgentToolDefinition(
    id: 'phone.search',
    title: '搜索自己的手机',
    description: '只读搜索查手机中的日记、随笔、心情、愿望、购物车、塔罗、浏览器和相册，不触发刷新或已读。',
    risk: AgentToolRisk.readOnly,
    executable: true,
    userTurnAvailable: true,
    autonomousAvailable: false,
  );
  static const phoneRead = AgentToolDefinition(
    id: 'phone.read',
    title: '读取自己的手机内容',
    description: '按栏目、条目句柄或关键词只读取得一条查手机内容，不生成新内容、不标记已读。',
    risk: AgentToolRisk.readOnly,
    executable: true,
    userTurnAvailable: true,
    autonomousAvailable: false,
  );
  static const attachmentSave = AgentToolDefinition(
    id: 'attachment.save',
    title: '保存用户当前图片',
    description: '仅在用户本轮明确要求时，确认同一条图片附件已由唯一相册写入链保存；不猜测成功。',
    risk: AgentToolRisk.proposal,
    executable: true,
    userTurnAvailable: true,
    autonomousAvailable: false,
  );
  static const imageFindAndSave = AgentToolDefinition(
    id: 'image.find_and_save',
    title: '联网找图并保存',
    description: '仅按用户本轮明确命令，搜索带图片的公开候选、识别同一图片并把同一缩略图保存到私有相册。',
    risk: AgentToolRisk.proposal,
    executable: true,
    userTurnAvailable: true,
    autonomousAvailable: false,
  );
  static const stickerSend = AgentToolDefinition(
    id: 'sticker.send',
    title: '发送本地表情包',
    description: '仅按用户本轮明确要求，从已启用的内部表情图库选择一张真实图片作为整条回复，不附带对白；不会写入查手机相册。',
    risk: AgentToolRisk.proposal,
    executable: true,
    userTurnAvailable: true,
    autonomousAvailable: false,
  );
  static const webImageSend = AgentToolDefinition(
    id: 'image.web_send',
    title: '联网寻找并发送图片',
    description: '仅按用户本轮明确要求，搜索公开图片、下载同一候选并经像素核验后随当前回复发送；不保存到她的相册。',
    risk: AgentToolRisk.proposal,
    executable: true,
    userTurnAvailable: true,
    autonomousAvailable: false,
  );
  static const albumImageSend = AgentToolDefinition(
    id: 'album.image_send',
    title: '发送已存相册图片',
    description: '仅按用户本轮明确要求，从她已保存的本地相册中语义匹配一张真实图片随当前回复发送；不联网识图、不改相册。',
    risk: AgentToolRisk.proposal,
    executable: true,
    userTurnAvailable: true,
    autonomousAvailable: false,
  );
  static const cedarToyListGames = AgentToolDefinition(
    id: 'cedar_toy.list_games',
    title: '读取 Cedar Toy 游戏列表',
    description: '从 Cedar Toy MCP 取得此刻真实游戏列表；网络请求不是模型调用。',
    risk: AgentToolRisk.readOnly,
    executable: true,
    userTurnAvailable: true,
    autonomousAvailable: true,
  );
  static const cedarToyGetGuide = AgentToolDefinition(
    id: 'cedar_toy.get_guide',
    title: '读取 Cedar Toy 游戏指南',
    description: '只为真实列表中的一个游戏取得远端指南。',
    risk: AgentToolRisk.readOnly,
    executable: true,
    userTurnAvailable: true,
    autonomousAvailable: true,
  );
  static const cedarToyPlay = AgentToolDefinition(
    id: 'cedar_toy.play',
    title: '游玩 Cedar Toy 游戏',
    description: '仅按完整真实指南中的动作调用远端游戏，并返回真实 Outcome。',
    risk: AgentToolRisk.proposal,
    executable: true,
    userTurnAvailable: true,
    autonomousAvailable: true,
  );
  static const cedarToyTimedPlay = AgentToolDefinition(
    id: 'cedar_toy.start_timed_play',
    title: '按用户指定时长游玩',
    description: '登记明确授权的1至30分钟指定游戏任务；正式回复提交后由唯一后台执行器推进，到时或提前结束回报真实结果。',
    risk: AgentToolRisk.proposal,
    executable: true,
    userTurnAvailable: true,
    autonomousAvailable: false,
  );
  static const cedarToyManageActivity = AgentToolDefinition(
    id: 'cedar_toy.manage_activity',
    title: '管理 Cedar 游戏活动',
    description: '在本机暂停、暂离或恢复一个 Cedar session；不调用远端离席、认输或删档。',
    risk: AgentToolRisk.proposal,
    executable: true,
    userTurnAvailable: true,
    autonomousAvailable: false,
  );
  static const videoUnderstanding = AgentToolDefinition(
    id: 'video_understanding.inspect',
    title: '理解视频片段',
    description: '后续视频理解能力。',
    risk: AgentToolRisk.readOnly,
    executable: false,
    userTurnAvailable: false,
    autonomousAvailable: true,
  );
  static const memoryProposal = AgentToolDefinition(
    id: 'memory.propose_change',
    title: '提出记忆修改',
    description: '生成可审查的记忆修改提案；不会直接写入。',
    risk: AgentToolRisk.proposal,
    executable: false,
    userTurnAvailable: false,
    autonomousAvailable: false,
  );
  static const personalityProposal = AgentToolDefinition(
    id: 'personality.propose_change',
    title: '提出自画像/人设修改',
    description: '生成高风险差异提案，必须由男朋友确认。',
    risk: AgentToolRisk.proposal,
    executable: false,
    userTurnAvailable: false,
    autonomousAvailable: false,
  );
  static const rulesProposal = AgentToolDefinition(
    id: 'rules.propose_change',
    title: '提出规则修改',
    description: '生成规则差异提案，必须明确确认后才能应用。',
    risk: AgentToolRisk.proposal,
    executable: false,
    userTurnAvailable: false,
    autonomousAvailable: false,
  );
  static const reminderSchedule = AgentToolDefinition(
    id: 'reminder.schedule',
    title: '设置真实提醒',
    description: '把“半小时后找我”等约定落到 Android 调度。',
    risk: AgentToolRisk.proposal,
    executable: false,
    userTurnAvailable: false,
    autonomousAvailable: false,
  );
  static const mcpInvoke = AgentToolDefinition(
    id: 'mcp.invoke',
    title: '调用 MCP',
    description: '后续由 MCP Registry 提供的外部能力。',
    risk: AgentToolRisk.privileged,
    executable: false,
    userTurnAvailable: false,
    autonomousAvailable: false,
  );

  static const all = <AgentToolDefinition>[
    creativeCommission,
    creativeStop,
    publicWebSearch,
    publicWebRead,
    publicWebDiscovery,
    rulesRead,
    memorySearch,
    valleyFishing,
    valleyFacts,
    arcadeRecent,
    workspaceLookup,
    qqHistorySearch,
    qqHistoryRead,
    chatHistorySearch,
    chatHistoryRead,
    albumSearch,
    albumInspect,
    deviceContextRead,
    systemSelfRead,
    roomHistorySearch,
    roomHistoryRead,
    videoSearch,
    videoRead,
    phoneSearch,
    phoneRead,
    attachmentSave,
    imageFindAndSave,
    stickerSend,
    webImageSend,
    albumImageSend,
    cedarToyListGames,
    cedarToyGetGuide,
    cedarToyPlay,
    cedarToyManageActivity,
    cedarToyTimedPlay,
    videoUnderstanding,
    memoryProposal,
    personalityProposal,
    rulesProposal,
    reminderSchedule,
    mcpInvoke,
  ];

  static AgentToolDefinition? byId(String id) {
    for (final definition in all) {
      if (definition.id == id) return definition;
    }
    return null;
  }

  static List<AgentToolDefinition> get userTurnExecutable => all
      .where((tool) =>
          tool.executable &&
          tool.userTurnAvailable &&
          tool.risk == AgentToolRisk.readOnly)
      .toList(growable: false);

  /// Executable tools that may be described to the model for a narrowly
  /// matched current request. Proposal-risk tools remain hidden from ordinary
  /// chat and still require an explicit local intent check before execution.
  static List<AgentToolDefinition> get userTurnModelCallable => all
      .where((tool) => tool.executable && tool.userTurnAvailable)
      .toList(growable: false);

  static AgentToolDefinition? definitionForAutonomous(
    AutonomousToolKind kind,
  ) => switch (kind) {
        AutonomousToolKind.publicWeb => publicWebDiscovery,
        AutonomousToolKind.screenObservation => null,
        AutonomousToolKind.videoUnderstanding => videoUnderstanding,
      };
}
