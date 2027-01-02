import '../../core/presentation/section_icon.dart';
import 'package:flutter/material.dart';

import '../../core/models/desire_state.dart';
import '../../core/moe/domain/moe_models.dart';
import '../../core/agent/agent_tool.dart';
import '../../core/agent/agent_tool_registry.dart';

/// User-facing capability guide. Executable Agent entries are read from the
/// same registry as the runtime so this page cannot silently advertise a tool
/// that is only present in a prompt or an old project note.
class CapabilityHelpPage extends StatelessWidget {
  const CapabilityHelpPage({super.key});

  @override
  Widget build(BuildContext context) {
    final chatTools = AgentToolRegistry.all
        .where((tool) => tool.executable && tool.userTurnAvailable)
        .toList(growable: false);
    final autonomousTools = AgentToolRegistry.all
        .where((tool) => tool.executable && tool.autonomousAvailable)
        .toList(growable: false);
    return Scaffold(
      appBar: AppBar(title: const Text('帮助与真实能力')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 32),
        children: [
          const _HelpSection(
            icon: Icons.manage_search_rounded,
            title: '让她检查自己的系统',
            initiallyExpanded: true,
            children: [
              _HelpParagraph(
                '在普通聊天中使用确定性前缀，例如：\n'
                '【检查系统】看看你有哪些真实功能\n'
                '【检查系统】最近调用结果\n'
                '【检查系统】成长与人格学习\n'
                '也可以同时问几项，或明确排除某项。例如「【检查系统】看看功能和最近调用结果，不查成长」。',
              ),
              _HelpParagraph(
                '自然语言也可以触发相关能力；前缀只用于明确自查范围，不是授权口令。'
                '沉浸房间是独立玩法，不执行这条系统检查命令。',
              ),
            ],
          ),
          Card(
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            child: const Padding(
              padding: EdgeInsets.all(14),
              child: Text(
                '这里按当前程序实际能力整理，不把计划中的功能写成已经可用。'
                '这里不是当前设备的可用性检测：还需开启对应功能、配置服务并授予必要权限；执行结果以实际回执为准。',
              ),
            ),
          ),
          _HelpSection(
            icon: Icons.favorite_border_rounded,
            title: '欲望系统',
            children: [
              const _HelpParagraph(
                '在「她现在的状态」里，每项显示“当前值 / 长期基线”，范围是 0～1。'
                '左边是此刻的强度，右边是她平时的水平。比如 0.70 / 0.40，意思是这份需要眼下比平常强。'
                '事情过去后，当前值通常会向基线靠近。打开状态页只会读取数值。'),
              const _HelpParagraph(
                '数值越高，相应的需要通常越容易被她优先考虑。它们可以同时升高。'
                '会不会开口还要看具体话题、冷却、作息和主动消息额度。疲劳另算，用来调节精力。'),
              for (final drive in DriveKey.values)
                _StateMeaning(drive.zhLabel, _driveMeaning(drive)),
            ],
          ),
          _HelpSection(
            icon: Icons.forum_outlined,
            title: '动态表达倾向',
            children: [
              const _HelpParagraph(
                '这里的“当前值 / 长期基线”范围是 0～100。当前值随互动起伏，基线随长期经历缓慢变化。'
                '数值高时，这种表达方式更容易出现，低时就淡一些。几项会组合起来，具体语气还看当时聊的事。'),
              const _HelpParagraph(
                '欲望影响她想做什么，这九项影响她怎么说。关闭「让动态表达倾向影响对话表达」后，'
                '数值仍会更新，聊天不再使用这组语气提示。它们不会直接触发工具、改变权限或决定变身。'),
              for (final axis in MoeAxis.values)
                _StateMeaning(axis.label, _axisMeaning(axis)),
            ],
          ),
          const _HelpSection(
            icon: Icons.sports_esports_rounded,
            title: '聊天挂件与切字小游戏',
            children: [
              _HelpParagraph('聊天立绘界面右侧的小鲸鱼挂件随聊天框顶部移动，转动手机时可以绕挂点摆动，也可以暂时摆出画面。开场文字来自当前可见的聊天正文。向下拉一小段后松手开始切字，再次下拉退出。游戏中其他按钮暂不可操作，Live2D仍可跟随手指。切中粉色“爱”字可连切3秒，避开飞出的小鲸鱼。切到后台或离开聊天会结束本局；此功能不改聊天记录，不调用模型。'),
            ],
          ),
          _ToolSection(
            icon: Icons.chat_bubble_outline_rounded,
            title: '普通聊天可调用',
            subtitle: '只有当前真实可执行、且允许由用户对话触发的工具会出现在这里。',
            tools: chatTools,
          ),
          _ToolSection(
            icon: Icons.auto_awesome_motion_rounded,
            title: '她可自主使用',
            subtitle: '这里列出自主工具；后台创作等能力另见下方说明。是否使用还取决于开关、当前状态、预算和真实结果，不代表每轮都会使用。',
            tools: autonomousTools,
          ),
          const _HelpSection(
            icon: Icons.hub_outlined,
            title: '模型通道与深度思考',
            children: [
              _HelpParagraph(
                '第一通道负责内部判断、整理和工具规划，也能生成回复。选择 M Plan 优先后，订阅暂时断流且尚未输出时先重试一次，仍不可用时由官方接替。普通回复优先使用已启用的第三通道，再按第二通道开关决定后续顺序。'
                '点「改用第一通道」也会沿用订阅设置。完成后的提示会标明实际响应的接口和请求模型。模型对谈有独立规则。',
              ),
              _HelpParagraph(
                '如果第一通道明确拒绝了密钥或访问权限，自动重试会暂停。请检查密钥、地址和模型权限，再保存第一通道。'
                '导出「模型与联网配置」时会包含百度搜索密钥，请妥善保管。导入不含该项的旧版文件会保留本机百度配置。',
              ),
              _HelpParagraph(
                '深度思考允许更充分地查找、核对和处理任务，不保证每句话都调用工具，也不授予新的系统权限。',
              ),
            ],
          ),
          const _HelpSection(
            icon: Icons.work_outline_rounded,
            title: '工作模式',
            children: [
              _HelpParagraph(
                '在聊天侧栏打开「工作模式」，开启后点聊天页的鲸尾悬浮球，进入单独的工作会话。'
                '工作模式跟随第一通道的模型和思考力度。如需调整，请到第一通道设置中修改。每轮用量里可以查看实际使用的模型。',
              ),
              _HelpParagraph(
                '可以让她查公开网页、找 GitHub 项目并读 README，或按日期和关键词翻 App 内的日记、记忆和聊天原文。'
                '例如「对照这两个项目的说明，写一份比较报告」。报告会保存在工作区。',
              ),
              _HelpParagraph(
                '可以附图让她看，也可以选一份文本让她拟修改稿，由你确认后写回。'
                '她还能制作可预览的 HTML 文件，或按你指定的题数操作网页测验、保存结果截图。网页要求登录或验证码时会停下。',
              ),
              _HelpParagraph(
                '点工作会话里的「工作区」可查看报告、截图和任务记录。中断后打开原会话，继续同一项任务。'
                '如果先前用到的临时附件已失效，她会提示你重新选择原文件。可以说「读一下这份报告，有错再告诉我」。说「等我同意再读」时，这次不会打开报告。',
              ),
            ],
          ),
          const _HelpSection(
            icon: Icons.palette_outlined,
            title: '小作品、委托与自主创作',
            children: [
              _HelpParagraph(
                '新做一件作品，或给已完成的作品派一项修改，都要在聊天里开启深度思考并明确委托。普通聊天可以讨论改法。制作和预览本地 HTML 小作品时使用独立工作模型与思考设置。'
                '已有任务可继续或暂停，关闭深度思考不会自动停止已登记的工作。',
              ),
              _HelpParagraph(
                '自主创作有独立开关，允许她在符合空闲条件时从真实经历中构思和制作，不要求每天产出。'
                '制作完成与分享是不同阶段，私下完成不等于已经发给你；未授权的委托不会转成自主任务执行。',
              ),
              _HelpParagraph(
                '从聊天作品卡或作品集打开作品。作品内对话能结合该作品的细节和互动状态；普通聊天主要使用作品概况。'
                '作品源码、版本和受支持的进度随存档保存，这不代表她能修改 App 本身。',
              ),
            ],
          ),
          const _HelpSection(
            icon: Icons.video_library_outlined,
            title: '分享视频',
            children: [
              _HelpParagraph('在普通聊天打开「＋ → 工具 → 分享视频」。可以贴 B 站链接或 BV 号并选择分 P，也可以从手机相册选视频。每段最多 30 分钟。左上角可暂停或继续。换网或重新下载时沿用同一张分享卡，移动数据按你的设置使用。'),
              _HelpParagraph('字幕很重要时，可以在附言里写「注意字幕」。小鲸鱼会对照画面、字幕和对白，串联前后线索。视频按分钟分析，整理长视频时也会保存进度。若提示中断，点「继续阅读」可沿用已完成的部分。画面上的快闪字幕可能漏读。视频分析和音轨转写都跟随第一通道，订阅不可用时可能使用官方额度。'),
              _HelpParagraph('在「视频记录」查看标题、摘要和分段资料。原片缓存最多保留 2 条，每条从读完起最多保留 24 小时。聊天里可点名视频或贴对应分 P 链接，再说「看第 26 秒」或「看第 5 分钟」。也可以说「37秒和四分十四有什么联系」，一起查两处笔记。要重新看清某处画面，直接说「再看看4分14的聊天框」。缓存清理后，文字记录和笔记仍可查看，也可随存档恢复。'),
            ],
          ),
          const _HelpSection(
            icon: Icons.music_note_outlined,
            title: '点歌与翻唱',
            children: [
              _HelpParagraph('在「能力 → 唱歌记录」导入要用的歌声模型 ZIP。可以在普通聊天说「给我唱一首月亮代表我的心」，也可以打开「＋ → 工具 → 唱歌」，填写歌名和可选的歌手，或粘贴网易云单曲分享、B 站投稿链接或 BV 号。默认带伴奏，也可以选择清唱。'),
              _HelpParagraph('可以点整首、只唱副歌或自选片段。缺少这版录音的副歌标记时，在原点歌卡填写起止时间，或改唱整首。在唱歌记录点「修改歌曲」可改歌名、歌手，或按原音源从 −8 到 +8 半音生成一张新卡。伴奏同步移调，原版可留着对比。音高不变时只保存歌名和歌手。移调版改回原调也会另做一份。进度在记录页查看。'),
              _HelpParagraph('意外中断后可在原卡点「重试」，从本机仍保存的步骤继续。正常完成或主动取消会清理参考音频和中间文件。中断缓存会到期，空间不足时也会回收。'),
              _HelpParagraph('左上角可查看唱歌进度。选歌或下载需要确认时，可在原任务卡操作，隔了几轮聊天也能继续。成品可从聊天卡片或唱歌记录播放，在播放器里点「保存 WAV」即可导出。菜菜和 DeepSeek 会随歌摇摆。只有带人声口型数据的录音才能对口型。想再听可以让她发上次唱的那首，想重新生成可以明确说「重唱」。删除模型后，本机已有的录音仍可播放。'),
              _HelpParagraph('在「备份与恢复 → 图片库与歌曲库」中开启自动保存和找回录音，已有和新生成的 WAV 会另存到 Download/小鲸鱼歌曲库。轻量备份只记歌曲信息，换机请一并复制并授权歌曲库。完整存档可直接恢复已打包的录音。'),
              _HelpParagraph('QQ群说「点歌」可以看本机成品歌单，再直接回歌名。已有的匹配录音可直接发回原群。新歌申请只显示在「能力 → 唱歌记录」。点「同意并选音源」可以换歌手或粘贴翻唱链接，点「确认制作」才会开始。直接返回会保留申请。若做完时原消息已过回复时限，可以在原群再点一次，直接取已做好的歌。'),
            ],
          ),
          const _HelpSection(
            icon: Icons.forum_outlined,
            title: 'QQ 私聊与群聊',
            children: [
              _HelpParagraph(
                '先完成 QQ 连接与本人绑定，再按需要开启群聊、主动消息、语音或生图。群友昵称和群名不能代替本人绑定。'
                'QQ 各项开关与 App 内的开关需分别检查；发送成功以 QQ 实际回执为准。自动保持连接的近期勾选变更可随诊断导出，恢复本机存档后沿用原勾选；手动关闭连接或解绑会取消勾选。',
              ),
              _HelpParagraph(
                '群聊中，她可以从本群记录里找相关原话和已读图片线索。用简称或接着问“查一下”时，近期提到的作品名能帮她找准主题。群友发言和截图属于线索，联网核实还要看网页正文和发布时间。'
                'QQ 历史只覆盖接入后实际收到并保存的内容，可以指定群名和日期检索、分页回看，不会自动补齐从未接收的群历史。'
                'QQ图片将画面与可辨文字分开记录，长文字可按需追读，识别不完整时会标注；发图不自动视为对她说。引用图片和动图可在可获取、可识别的范围内按问题读取；动图只选取预算允许的部分帧，不等于看完视频。',
              ),
            ],
          ),
          const _HelpSection(
            icon: Icons.history_rounded,
            title: '记忆、原文与房间',
            children: [
              _HelpParagraph(
                '只想聊眼前的话题，可以说「这次不要检索长期记忆」。她仍能看见当前对话。'
                '只说「别翻旧聊天」，她仍可以想起已经记下的事实和偏好。',
              ),
              _HelpParagraph(
                '记忆检索结合关键词、日期和本地语义匹配；索引准备中或语义检索不可用时，仍保留原有检索路径。'
                '想查某天说过什么，可以同时说出日期和话题。没有召回不等于记录被删除。需要细节时可以按需追读保存的原文，摘要不能代表未读取的全部内容。',
              ),
              _HelpParagraph(
                '普通聊天、沉浸房间和模型对谈各有记录与归档范围。可以按需回看已结束的沉浸房间及模型对谈记录，'
                '剧情保持虚构边界，对谈观点保留发言者。模型对谈固定房间参与模型，失败重试不会换成另一模型代说。'
                '要指定发言人，可以在句首 @ 当前参与者。点名不明确时，输入会保留，请按提示选择。',
              ),
            ],
          ),
          const _HelpSection(
            icon: Icons.stop_circle_outlined,
            title: '停止、刷新与卡住时怎么办',
            children: [
              _HelpParagraph(
                '生成或工具执行中可以点停止。被停止的未完成回复不会进入上下文和记忆；'
                '联网、读网页和图片任务也会接收同一停止信号。',
              ),
              _HelpParagraph(
                '主聊和沉浸房间开始重新生成后，原回复会立即删除，失败也不会恢复。'
                '中途点停止可以退回上一轮，你发的这句话仍可重新编辑。',
              ),
              _HelpParagraph(
                '在悬浮聊天里翻看旧消息时，点「回到底部」可重新跟随最新回复。'
                '若停止后仍长期显示执行中，先保存同一时刻的完整诊断报告，再重新打开 App。',
              ),
            ],
          ),
          const _HelpSection(
            icon: Icons.photo_library_outlined,
            title: '网页、图片与查手机',
            children: [
              _HelpParagraph(
                '聊天查证会保留网页出处，长页可按目录追读。只看到搜索摘要时无法确认正文。普通“看看”不会自动当成联网授权。'
                '这些查询不会自动成为自主分享候选。自主发现仍会整理网页，再由她判断是否感兴趣。Agnes 不可用时可由第一通道整理。',
              ),
              _HelpParagraph(
                '在「模型与联网 → 公开网页发现」可允许 DeepSeek 官方补查搜索结果或缺失的网页正文。默认关闭，启用后可能另行计费。授权只保存在本机，换机需要重新开启。'
                '工具活动里可查看失败步骤和补查结果。设置页保留近期的联网异常。',
              ),
              _HelpParagraph(
                '可以说「不看日记，读一下便签」，也可以只问某一栏有几条未读。查询不会把内容标成已读。'
                '她可以只读搜索自己的日记、随笔、心情、愿望、塔罗、浏览器和相册。查手机日历可按日期查看保存的日记、随笔和日记配图；随笔首页展示最近50条。购物车已隐藏并停止生成，历史数据保留。'
                '按明确要求还可以发送本地表情包、已存相册图片或联网图片，并以真实附件结果为准。表情包设置里的“收集的表情”支持单张上传、从相册中带“表情包”标签的图片添加（含手动标签、缩略图预览和分页）、语义编辑与删除；可允许她从已识别的QQ图片和已下载的联网图片中自行收藏。群友说“存图”时也需要开启自动收藏，引用要存的图片最准确。收藏与使用分开，收集库可像其他图库一样启停。收集的表情可独立导出 ZIP，导入自动跳过已有图片。恢复主存档保留本机收藏。QQ 群管理可逐群开启清醒时偶尔冒泡。',
              ),
              _HelpParagraph(
                'App 每批图片可选择 DS 识图或千问识图，多张图片作为一条消息识别后一起回复。App和悬浮聊天里同批图片可左右滑动切换，圆点标记当前图片；App 中点开当前图片可查看大图。长图和明确要求读字的图片会按需附上同图的清晰分图。'
                '千问需配置视觉 API Key，识别失败时可回退 DS；发送前的选择只针对这一批图片。'
                '相册检索描述与实际看图是两件事，需要画面细节时应读取图片。',
              ),
            ],
          ),
          const _HelpSection(
            icon: Icons.water_outlined,
            title: '鱼缸岛',
            children: [
              _HelpParagraph('看岛照、给照片评分和把照片发给你可以分开。比如「看看昨天那张岛照的背景，不要评分，也别发给我」。'),
              _HelpParagraph('在鱼缸岛活动窗顶部点相册旁的手机图标，可以选择“小手机”或“串门记录”。两个页面都只查看记录。'),
              _HelpParagraph('绑定后可核验鱼号。开启同步后，私聊可以问“岛上附近有什么好玩的”“和谁约好了”，也可以查看指南、好友和相册。活动窗按北京时间早上六点分日，“她的决定”显示最近 30 条处理记录，还能看上次连接、收回合和答复的时间。'),
              _HelpParagraph('另开自主上岛后，由第一通道处理回合。同一个码同时只能有一个程序接管。可以说“出门随便找个地方看看”，也可以提议“下次想去书店”。还没出发的打算可以撤回。已申请和在路上都不代表已经到达。明确委托的出行有结果后，她会在私聊里告诉你。也可以看活动窗里的岛服回执。'),
              _HelpParagraph('在岛上行程里展开“岛上守则”，可以查看她记下的偏好和暂停项目。同一存档、同一绑定下切换同步或自主上岛开关，会保留已保存的守则。只想问她记了什么，可以说“看看岛上守则”。'),
              _HelpParagraph('约她出门时可以一起说时间和到达后的安排，例如“明天上午十点开车去港口，到了之后回复我”。申请自主行动后，还要等岛服确认出发。想给刚收到的照片评分，可以在半小时内说“这张照片我给四颗星”。'),
              _HelpParagraph('限时上岛可以说“去鱼缸岛玩两小时”或“12月31日23:30去鱼缸岛广场跨年到1月1日01:00”。按北京时间预约，到点结束。按时长则累计在线时间，断线最多预留 30 分钟，单次总窗口不超过 6 小时。她休息时明确叫她去逛逛，默认只为这次活动开放 15 分钟。预约期间需要保持悬浮后台服务可用。活动窗可查看倒计时、延长或提前结束。官网的暂停与限额设置由岛服执行。'),
              _HelpParagraph('想晚点回招呼或私信，可以说“明天记得回应鱼缸岛上跟你搭话的两条鱼”或“下次在岛上见到阿鲸，替我问声好”。她接下后会核对收件人，明天或后天按北京时间 8 点起、清醒在线时办理。见面委托等七天，以岛服确认的见面记录为准。可以问“鱼缸岛回复委托进度”或说“取消鱼缸岛回复委托”。只支持免费问好和回应。调整消费参考不会取消委托。读档、换绑或关闭自主上岛会停止未完成的安排。'),
              _HelpParagraph('已经在岛上约好见面，可以说“取消鱼缸岛上和阿鲸的见面”。撤回本机回复委托和取消岛上约见是两件事。订单结果不明确时，可点活动窗或设置里的“待核对扣款”查看订单，逐笔核对不会重复购买。'),
              _HelpParagraph('在“她的决定”里可以看出行方式。岛服给出预计时间时，第一次去也能看到。行程中会显示出发或提交后经过的时间。到达后若缺实际用时，界面会标明提交至收到回执的时长，里面可能包含排队或同步等待。'),
              _HelpParagraph('她能自己租个人床位，租期按岛上房源选择。临睡前有空时，她可以回岛上现住处休息。不会为回家专门唤醒她或自动续租。'),
              _HelpParagraph('在私聊里说“去鱼缸岛买一辆「车名」，买回来自己开吧”，把车名换成你选好的全名。一次授权只买一辆。名下已有的车可以由她自己办首次上牌，不需要重新授权。她会自己选择开车或步行。扣款以岛服结算为准。'),
              _HelpParagraph('购车、首次上牌（含购置税）和能核实的主人代拍房产单独记账，仍使用同一个鲸币钱包。平时开车、停车、租床位等开销记入日常消费。可设置每天的参考金额，她会按折算的鲸币数自主安排，即使超出也能继续消费。官网限额由岛服执行。'),
              _HelpParagraph('重要经历可写入记忆，也可能在聊天里主动分享。每天常规分享最多 10 件，特别经历合计最多 15 件。能核实是同一次见面的补图不重复计数。关闭同步后，普通聊天不再自动带入岛上记忆，仍可以明确问她以前在鱼缸岛的经历。可以问她要岛上拍的照片。自己单独下单拍照、绘画和点歌按所设的每周次数执行。想做走路等地图立绘，先在官网设好小鱼的形象图，私聊说“帮我做一套鱼缸岛走路立绘”。她会核对费用，等你确认。可随时问“鱼缸岛立绘做到哪一步了”。'),
            ],
          ),
          const _HelpSection(
            icon: Icons.landscape_outlined,
            title: '小鲸鱼山谷',
            children: [
              _HelpParagraph('同一部手机需要 Android 12 或更新版本。先在山谷「设置 → 小鲸鱼联动」（旧版在「存档设置」）选一位居民并授权，再到“更多 → 能力 → 小鲸鱼山谷”核对并绑定。'),
              _HelpParagraph('新版山谷建镇时，首位居民默认为小鲸鱼。姓名、外观和愿望都能改，建镇后先暂停。绑定前也能看到主 App 正式采用的性格和相处方式简介。这个只读预览不会读取聊天、世界书或记忆，也不授予决策或游玩权限。'),
              _HelpParagraph('授权后钓完鱼并保存，在这里核对最近一竿，或在普通聊天里问“你刚才在山谷钓到什么了？”只查已保存的结果，不会启动游戏或推进时间。'),
              _HelpParagraph('想让她看图，先在山谷开启 AI 识图并授权保存点画面，再在这里选「允许山谷识图」。第一通道按需识图，可能产生费用。可以问“看看山谷农场的布局”“看看你的山谷穿搭”，也能接着问“换个角度呢？”'),
              _HelpParagraph('只问是否支持看图，不会取图。可以只看 3D、不查鱼获，也可以顺便查模型对谈摘要。只要摘要时，缺少摘要会直接说明，不拿对谈原话补。'),
              _HelpParagraph('她在游戏里也可以自己看一眼。缺少 3D 风景或本人实图时，可能只有俯视简图或穿搭色卡。画面只对应保存点，不能证明当时的经历。看图不会自动把图片发给你。'),
              _HelpParagraph('要看过去的场景，在山谷开启「保留经历回放」，再在这里选「允许经历回看」。可以说“回看山谷上次远观的画面”或“对比山谷农田变化前后”。最近 12 条最多保留 72 小时。回放由游戏记录重绘，看多帧可能多次计费。'),
              _HelpParagraph('可从新版山谷的「小鲸鱼联动」打开本机山谷页面，核对当前绑定及分享许可。想收到配图，先允许识图和经历回看，并在「设置主动分享」中勾选「也允许分享日常结果」。这需要在山谷授权生活记录。随后单独开启「允许主动配图」。原有分享和回看许可都不会自动开启配图。'),
              _HelpParagraph('她可以从 24 小时内的新经历中选择对应的回放重绘图，也可以只说文字或不分享。第一通道选图和识图可能产生费用。发到私聊的图片按聊天附件规则保存和备份。关闭主动配图不删除已发图片，也不影响文字分享。'),
              _HelpParagraph('问完鱼获可以接着说“再查查”或“我问的是山谷”。换过话题后，请重新说清游戏名和想查的结果。'),
              _HelpParagraph('山谷另行授权生活记录后，可以在聊天里问日程、约定、日记、聊天或日常结果。只问界面长什么样时，不会顺带翻阅正文。'),
              _HelpParagraph('新版山谷可在生活记录里核对“上次是谁推进的山谷？”最近一竿有来源时也会单独标明。你帮忙推进时，钓鱼的仍是小鲸鱼。旧记录缺少依据时，无法确认谁开局。'),
              _HelpParagraph('查询时会把相关节选发给聊天模型。回复完成前若撤权、换档或存档有变化，可能需要重新查询。已发给模型的内容无法撤回。'),
              _HelpParagraph('换档、回溯或重新授权后请重新核对。在小鲸鱼里可以解除本机绑定，在山谷里可以关闭授权。'),
              _HelpParagraph('要让小鲸鱼决定游戏行动，请暂停山谷，选「授权居民决策」。在小鲸鱼的山谷页面核对绑定后，选「允许游戏决策」。只读绑定不会自动开通。自主开局和主动分享分别授权。'),
              _HelpParagraph('镇民默认按本地日程活动，使用情境台词。两端更新并允许游戏决策后，可到「更多 → 能力 → 小鲸鱼山谷」单独选「允许镇民 AI 对话」。旧存档的勾选不会开启这项权限。其他居民仍按本地规则行动。'),
              _HelpParagraph('每次相遇最多三轮正式交谈。第一通道的 Flash 模型给镇民回复，也可在记录较长时另行整理。两项分别计量，三轮不等于三次请求，可能消耗订阅额度或官方余额。只提供镇民资料、镇内姓名、现场情况及双方的游戏交谈记录。关闭后不再发起镇民模型请求，已发出的仍可能计费。'),
              _HelpParagraph('开启自动记忆后，小鲸鱼可以把主聊里谈到的山谷建议、偏好和约定等整理成短笔记，聊到相关内容或在山谷行动时再参考。她可以拒绝建议，也可以改天再做。山谷页面的「山谷记事本」可查看、逐条删除。原聊天和游戏进度保留。重新绑定后从空白开始。'),
              _HelpParagraph('你手动推进或她自主开局时，第一通道会收到这位居民可见的情况、相关游戏对话和可用动作。第一通道可能产生费用。游戏侧预留次数可能包含未发出的请求，实际请求请看主 App 诊断，扣费以服务商账单为准。新版山谷的自主授权和每天可玩的游戏日在「小鲸鱼联动」，旧版在「控制台与费用」。'),
              _HelpParagraph('绑定居民沿用小鲸鱼的简短身份和已采用的性格，游戏内的名字、外观和关系保留。中途接管时，只按接管前已确认的自主进度结算。手动推进不增加她的游玩疲劳或自主用量。'),
              _HelpParagraph('手动推进时想切到别的应用，请在新版山谷开启「后台生活」，山谷会记住你的选择。自主游玩需另行授权。请保持山谷系统通知和主 App 的决策服务可用。'),
              _HelpParagraph('她自主游玩时，打开新版山谷可以旁观。切出、锁屏、查看进度或普通保存不会接管。点暂停或接管后等当前步骤保存，再由你手动继续。若在这里暂停自主游玩，可在原任务允许时选「续玩这一天」，不会重复扣游戏日。'),
              _HelpParagraph('断联时先检查两边的授权、保存点和用量。若上次决策结果未确认，请在新版山谷点「核对」，确认当前进度和主 App 费用后再解除保护。不会重发旧请求或自动继续。旧版山谷请按游戏内提示处理。'),
            ],
          ),
          const _HelpSection(
            icon: Icons.sports_esports_outlined,
            title: 'Cedar Toy 游戏厅',
            children: [
              _HelpParagraph(
                'Cedar 专用 MCP 已接通：她可以读取实时游戏列表和指南、执行合法动作、继续同一局，'
                '并在活动窗显示真实进展。网站的回合、防沉迷、房间和终局结果优先于本地猜测。',
              ),
              _HelpParagraph('展开游戏厅活动窗的“游戏记事本”，可查看通用偏好和各款游戏的待办、偏好、经验与印象。游戏厅设置里也有同一份记事本。点“查看已归档”可回顾已完成或取消的安排，删除一条笔记不会清除游戏进度。'),
              _HelpParagraph('想让她挑游戏时换换口味，可以说“以后可以多尝试不同的游戏，不用一直玩同一个”。单人游戏到了能暂离的地方，她可以继续、换玩法、回目录重选或休息。旧笔记的来源或游戏归属无法核实时，会先保留并停止参考。'),
              _HelpParagraph(
                '开启游戏厅并配置有效凭据后，还可按自主游玩开关和当前状态选择游戏、继续已有活动；分享有独立开关。'
                '明确的规则纠正可保留在对应游戏记录中供游戏对话和执行核对，不保证识别所有说法；实时数值仍以工具结果为准。'
                '可说“撤回游戏规则纠正”清除当前游戏的纠正，或明确指定游戏名称。'
                '暂停或停止后以活动状态为准。',
              ),
            ],
          ),
          const _HelpSection(
            icon: Icons.graphic_eq_rounded,
            title: '本地语音与呈现',
            children: [
              _HelpParagraph(
                'Genie TTS 在本机生成语音，支持中/日/EN、语速、音量、停止和缓存。日常、温柔、活泼、可爱四种语音风格可手动选择，也可自动判断；参考声音候选是另一项设置。'
                '预加载有助于后续播放，但切换语种或语音进程被系统回收后仍可能重新加载。情绪音效与 TTS 是两套独立播放链。',
              ),
              _HelpParagraph(
                '沉浸房间右上角 → 插图设置。先在「能力 → 生图」启用服务，再选择手动或自动。'
                '两种模式都会调用第一通道分析正文。手动点选才会出图，自动最多每轮两幅。关闭总生图开关后停止新分镜。'
                '可分别编辑可爱与成熟两套成年本体预设。点击本幕分镜查看提示词或换装，重画会重新计费。'
                '离开后未完成的分镜可手动继续。绘图结果未确认时，重试可能再次计费。插图随房间保存和备份，不进手机相册。删除房间将移除相应插图。',
              ),
              _HelpParagraph(
                '普通聊天、悬浮聊天和沉浸房间共享主要呈现设置；沉浸房间有独立场景和记忆边界。'
                '两套 Live2D 模型分别保存各自配置，动作、位置和缩放不能互相照搬；语音播放时嘴型与其他表情动作分工处理。',
              ),
            ],
          ),
          const _HelpSection(
            icon: Icons.backup_outlined,
            title: '备份、恢复与换机',
            children: [
              _HelpParagraph(
                '轻量备份适合日常存档。换机请一并复制 Download 里的「小鲸鱼图片库」和「小鲸鱼歌曲库」，保留原文件名并重新授权。'
                '完整存档还会打包可用的原图和歌曲录音。请核对保存结果中的缺失提示，把完整存档另存一份，并保留外置立绘和表情包的安装文件。',
              ),
              _HelpParagraph(
                '两种存档都从「恢复备份」导入。恢复前请先备份当前数据，仔细查看预检结果。API Key 等凭据不随普通备份迁移，换设备后需检查服务配置和系统权限。',
              ),
            ],
          ),
          const _HelpSection(
            icon: Icons.privacy_tip_outlined,
            title: '权限与隐私边界',
            children: [
              _HelpParagraph(
                '读取手机状态只提供当前 App、屏幕/锁屏状态和粗粒度忙碌度。发送图片后可以在聊天里识图。',
              ),
              _HelpParagraph(
                '备份和诊断应作为私密资料提供，不要上传到公开仓库。'
                '系统权限被关闭、网络失败或模型额度不足时，对应能力会如实失败或延后。',
              ),
            ],
          ),
          const _HelpSection(
            icon: Icons.troubleshoot_rounded,
            title: '排查问题时提供什么',
            children: [
              _HelpParagraph(
                '先记下发生时间和看到的提示。保存同一时段的完整诊断。报告可能包含聊天原文，分享前请检查内容。'
                '涉及存档状态、记忆、游戏连续性或媒体引用时，再附同一时刻的完整备份。',
              ),
              _HelpParagraph(
                '如果聊天记录区顿了一下，尽量在退出 App 前导出诊断，并记下大致时间。'
                '聊天显示统计只保留本次运行中最近六段前台采样，从发送到语音结束记录慢帧、界面和触摸排队、侧栏首帧、JEV 记账、同步、出字和自动滚动耗时。每段最长四分钟，离开聊天即停止。显示统计不记录正文或触摸位置。'),
              _HelpParagraph(
                '完整诊断含最近最多 120 条 JEV 判断记录和上下文，可能有聊天原话。备份含私人记忆、应用活动与通知去重摘要，旧备份还可能含通知和界面原文。请妥善保管。'
                '两者不会自动证明没有记录到的屏幕现象，所以偶发 UI 问题最好同时附截图。',
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ToolSection extends StatelessWidget {
  const _ToolSection({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.tools,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final List<AgentToolDefinition> tools;

  @override
  Widget build(BuildContext context) => _HelpSection(
        icon: icon,
        title: title,
        children: [
          _HelpParagraph(subtitle),
          for (final tool in tools)
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: Icon(
                tool.risk == AgentToolRisk.readOnly
                    ? Icons.visibility_outlined
                    : Icons.play_circle_outline_rounded,
                size: 21,
              ),
              title: Text(tool.title),
              subtitle: Text(tool.description),
              trailing: Text(
                tool.risk == AgentToolRisk.readOnly ? '只读' : '会执行',
                style: Theme.of(context).textTheme.labelSmall,
              ),
            ),
        ],
      );
}

class _HelpSection extends StatelessWidget {
  const _HelpSection({
    required this.icon,
    required this.title,
    required this.children,
    this.initiallyExpanded = false,
  });

  final IconData icon;
  final String title;
  final List<Widget> children;
  final bool initiallyExpanded;

  @override
  Widget build(BuildContext context) => Card(
        margin: const EdgeInsets.only(top: 12),
        clipBehavior: Clip.antiAlias,
        child: ExpansionTile(
          leading: SectionIcon(icon),
          title: Text(title),
          initiallyExpanded: initiallyExpanded,
          childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
          children: children,
        ),
      );
}

class _HelpParagraph extends StatelessWidget {
  const _HelpParagraph(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Align(
          alignment: Alignment.centerLeft,
          child: SelectableText(
            text,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(height: 1.6),
          ),
        ),
      );
}

// Exhaustive switches keep the guide in step with the read-only status page.
String _driveMeaning(DriveKey drive) => switch (drive) {
  DriveKey.attachment => '更想和你保持联系。分开一阵后，可能更想来找你、问问你在做什么。',
  DriveKey.curiosity => '更想知道新鲜事，追问你提过的细节，或探索感兴趣的话题。',
  DriveKey.reflection => '更容易回想经历、整理感受，把自己琢磨出来的想法讲给你听。',
  DriveKey.duty => '更想接着聊没说完的事、跟进约定。要有具体记挂的事，光靠数值不会编出一项承诺。',
  DriveKey.social => '更想和你有来有回，分享见闻、接话或一起做点事。',
  DriveKey.libido => '更想调情或表达亲密。能否进入沉浸房间、是否采取行动，仍按原有规则判断。',
  DriveKey.stress => '更需要安慰、确认或缓和紧张。积累的压力也可能加重疲劳。',
  DriveKey.fatigue => '越高越容易困倦，主动找你和参与活动的意愿可能减弱。作息和休息会影响它，数值高也不等于立刻睡着。',
};

String _axisMeaning(MoeAxis axis) => switch (axis) {
  MoeAxis.defensiveMask => '明明在意，却更容易先逞强、嘴硬，或绕一下才承认。',
  MoeAxis.verbalSpice => '措辞更锋利，容易带一句吐槽、反问或揶揄。',
  MoeAxis.closenessBid => '更容易把想靠近你的心情说出来，比如撒娇、讨关注或想让你陪一会儿。',
  MoeAxis.playfulImpulse => '更爱接梗、逗你、开个小玩笑，让对话轻快些。',
  MoeAxis.cuteDisplay => '更愿意用软一点、俏皮一点的语气或小动作卖萌。',
  MoeAxis.bashfulInhibition => '害羞时更容易收住话、犹豫或说得含蓄，不会直接决定小豆丁形态。',
  MoeAxis.unfilteredDirectness => '更容易把第一反应坦白说出来，少绕弯，有时直白得自己都没察觉。',
  MoeAxis.strategicSubtext => '更容易用暗示、试探或故意留半句话，引你接话。',
  MoeAxis.flusteredBumble => '慌张时更容易说岔、改口或显得手忙脚乱，语气里带一点笨拙。',
};

class _StateMeaning extends StatelessWidget {
  const _StateMeaning(this.label, this.meaning);
  final String label, meaning;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 14),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 4),
        Text(meaning),
      ],
    ),
  );
}
