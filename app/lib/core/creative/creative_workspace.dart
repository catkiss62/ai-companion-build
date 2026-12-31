import 'dart:convert';
import 'creative_contract.dart';

/// A small durable project, not a second personality or a second API account.
/// Tool writes and their receipts are committed together by CreativeWorker.
class CreativeWorkspace {
  static const prefix = 'creative_agent_v1:';
  static const paths = {'index.html', 'style.css', 'script.js'};
  static const chunkLimit = 16000;
  static const maxStateBytes = 3000000;
  static String key(String id) => '$prefix$id';

  static Map<String, dynamic> create(String id, String requestId,
      {String html = ''}) => {
    'schema': 1, 'id': id, 'request_id': requestId,
    'files': <String, String>{if (html.isNotEmpty) 'index.html': html},
    'history': <Object?>[], 'pending': <Object?>[], 'next_tool': 0,
    'plan': <String, Object?>{}, 'verification': <String, Object?>{},
    'feedback': <Object?>[], 'failures': 0, 'next_at': 0,
  };

  static Map<String, String> files(Map<String, dynamic> state) =>
      Map<String, String>.from(state['files'] as Map? ?? {});

  static void validate(Map<String, dynamic> state, String id) {
    if (state['schema'] != 1 || state['id'] != id ||
        state['request_id'] is! String || state['files'] is! Map ||
        state['history'] is! List || state['pending'] is! List ||
        state['next_tool'] is! int ||
        (state['next_tool'] as int) < 0 ||
        (state['next_tool'] as int) > (state['pending'] as List).length) {
      throw const FormatException('工作检查点损坏');
    }
    var size = 0;
    for (final entry in (state['files'] as Map).entries) {
      if (!paths.contains(entry.key) || entry.value is! String) {
        throw const FormatException('工作文件无效');
      }
      size += utf8.encode(entry.value as String).length;
    }
    if (size > CreativeContract.maxHtmlBytes ||
        utf8.encode(jsonEncode(state)).length > maxStateBytes ||
        (state['pending'] as List).length > 8) {
      throw const FormatException('工作检查点超过容量');
    }
    for (final raw in state['pending'] as List) {
      if (raw is! Map || raw['id'] is! String ||
          raw['name'] is! String || raw['arguments'] is! String) {
        throw const FormatException('工作工具记录损坏');
      }
    }
  }

  static List<Map<String, Object?>> manifest(Map<String, dynamic> state) =>
      files(state).entries.map((e) => <String, Object?>{
        'path': e.key, 'characters': e.value.length,
        'hash': CreativeContract.hash(e.value),
      }).toList();

  static String assemble(Map<String, dynamic> state) {
    final project = files(state);
    var html = project['index.html'] ?? '';
    if (html.trim().isEmpty) throw const FormatException('请先写入 index.html');
    // Only these two known local assets are bundled. Other URLs remain blocked
    // by the renderer's CSP, rather than gaining arbitrary filesystem access.
    html = html.replaceAll(RegExp(r'''<link\b[^>]*href=["'](?:\./)?style\.css["'][^>]*>''', caseSensitive: false), '');
    html = html.replaceAll(RegExp(r'''<script\b[^>]*src=["'](?:\./)?script\.js["'][^>]*>\s*</script\s*>''', caseSensitive: false), '');
    final css = project['style.css'] ?? '';
    final js = project['script.js'] ?? '';
    if (css.isNotEmpty) {
      if (RegExp('</style', caseSensitive: false).hasMatch(css)) {
        throw const FormatException('style.css 只放 CSS，不放 style 标签');
      }
      final style = '<style>\n$css\n</style>';
      final close = RegExp('</head\\s*>', caseSensitive: false);
      html = close.hasMatch(html) ? html.replaceFirst(close, '$style</head>') : '$style\n$html';
    }
    if (js.isNotEmpty) {
      final escaped = js.replaceAll(RegExp('</script', caseSensitive: false), r'<\/script');
      final script = '<script>\n$escaped\n</script>';
      final close = RegExp('</body\\s*>', caseSensitive: false);
      html = close.hasMatch(html) ? html.replaceFirst(close, '$script</body>') : '$html\n$script';
    }
    CreativeContract.validateHtml(html);
    return html;
  }

  static String path(Map<String, dynamic> args) {
    final value = args['path'];
    if (value is! String || !paths.contains(value)) {
      throw const FormatException('path 只能是 index.html、style.css、script.js');
    }
    return value;
  }

  static Map<String, Object?> read(Map<String, dynamic> state, Map<String, dynamic> args) {
    final name = path(args);
    final text = files(state)[name];
    if (text == null) return {'exists': false, 'path': name, 'hash': ''};
    final start = (args['offset'] as num? ?? 0).toInt();
    if (start < 0 || start > text.length) throw const FormatException('offset 超出文件');
    final end = (start + chunkLimit).clamp(0, text.length).toInt();
    return {'path': name, 'hash': CreativeContract.hash(text),
      'content': text.substring(start, end), 'offset': start, 'next_offset': end,
      'characters': text.length, 'eof': end == text.length};
  }

  static Map<String, Object?> edit(Map<String, dynamic> state,
      Map<String, dynamic> args, {bool patch = false}) {
    final name = path(args);
    final project = files(state);
    final before = project[name];
    final beforeHash = before == null ? '' : CreativeContract.hash(before);
    if (args['expected_hash'] != beforeHash) {
      throw const FormatException('文件已变化，请先读取最新 hash 再修改');
    }
    String after;
    if (patch) {
      final old = args['old_text'];
      final replacement = args['new_text'];
      if (before == null || old is! String || old.isEmpty ||
          replacement is! String || old.length > chunkLimit || replacement.length > chunkLimit) {
        throw const FormatException('局部修改需要原文和新文，每段最多 16000 字符');
      }
      final at = before.indexOf(old);
      if (at < 0 || before.indexOf(old, at + old.length) >= 0) {
        throw const FormatException('原文必须在文件中唯一匹配，请重新读取');
      }
      after = before.replaceRange(at, at + old.length, replacement);
    } else {
      final content = args['content'];
      if (content is! String || content.length > chunkLimit) {
        throw const FormatException('单次写入最多 16000 字符，请分块追加');
      }
      if (!{'replace', 'append'}.contains(args['mode'])) {
        throw const FormatException('mode 必须是 replace 或 append');
      }
      after = args['mode'] == 'append' ? '${before ?? ''}$content' : content;
    }
    project[name] = after;
    if (project.values.fold<int>(0, (n, s) => n + utf8.encode(s).length) > CreativeContract.maxHtmlBytes) {
      throw const FormatException('作品文件合计超过 800 KB');
    }
    state['files'] = project;
    state['verification'] = <String, Object?>{};
    return {'saved': true, 'path': name, 'hash': CreativeContract.hash(after), 'characters': after.length};
  }

  /// Start a fresh context only at a completed tool boundary. Files, plan and
  /// actual feedback survive; never cut a reasoning/tool exchange in half.
  static void compact(Map<String, dynamic> state) {
    if ((state['pending'] as List).isNotEmpty) return;
    final history = state['history'] as List;
    if (history.length > 18 || utf8.encode(jsonEncode(history)).length > 180000) {
      state['history'] = <Object?>[];
    }
  }

  /// Pending tool exchanges are never compacted. Their durable receipts also
  /// cover pre-upgrade/imported checkpoints that have no separate failure flag.
  /// Only inspect this assistant's batch: tool IDs may repeat on a later turn.
  static bool pendingHasFailure(Map<String, dynamic> state) {
    if ((state['pending'] as List? ?? []).isEmpty) return false;
    for (final entry in (state['history'] as List? ?? []).reversed) {
      if (entry is! Map) continue;
      if (entry['role'] == 'assistant') break;
      if (entry['role'] != 'tool' || entry['content'] is! String) continue;
      if (CreativeContract.decode(entry['content'] as String)['ok'] == false) return true;
    }
    return false;
  }

  /// Price scheduling may bypass a new request only for this exact saved batch.
  /// Full validation and ownership checks still run in the worker before effects.
  static bool hasPendingTools(Map<String, dynamic> state, Object? requestId) {
    final pending = state['pending'], next = state['next_tool'];
    return requestId is String && requestId.isNotEmpty && state['request_id'] == requestId &&
        pending is List && next is int && next >= 0 && next < pending.length;
  }

  static List<Map<String, Object?>> messages(Map<String, dynamic> state,
      Map<String, dynamic> work, {bool imageTool = false}) => [
    {'role': 'system', 'content': instruction},
    if (imageTool) {'role': 'system', 'content':
      '配图可选。需要插画、照片或有细节的主视觉时可以 work_generate_image。每次制作可请求一次。'
      '使用返回的完整本地地址作为 img src 或 CSS url，直接加载。完成并引用时，宿主会同时存进相册。'
      '配图不可用时继续制作，装饰可用 SVG，主图不可用时可调整构图。'},
    {'role': 'user', 'content': jsonEncode({
      'origin': work['origin'] ?? 'commission', 'private_motive': work['motive'] ?? '',
      'original_request': work['original_request'] ?? work['request_quote'] ?? '',
      'creative_brief': work['brief'],
      if (work['experience'] case final String detail
          when work['origin'] == 'autonomous' && detail.trim().isNotEmpty)
        'intended_experience': CreativeContract.clip(detail.trim(), 120),
      'required_interaction': work['interaction'] ?? 'unspecified',
    })},
    ..._historyWithSnapshot(state, {
      'saved_plan': state['plan'],
      if (state['illustration'] is Map) 'illustration': state['illustration'],
      'files': manifest(state), 'last_feedback': state['feedback'],
      'verification': {for (final entry in (state['verification'] as Map? ?? {}).entries)
        if (entry.key != 'cover') entry.key: entry.value},
      'recovery': state['recovery'] ?? '',
      if(state['visual_review'] is Map) 'visual_review': {
        for(final k in ['request_id','hash','status'])k:(state['visual_review'] as Map)[k]},
    }),
  ];

  /// Keep the changing file manifest and checks after the stable request and
  /// completed tool exchanges. Extend only the wire copy of the final receipt,
  /// so a tool continuation still ends in role=tool and old snapshots are
  /// never replayed from the checkpoint.
  static List<Map<String, Object?>> _historyWithSnapshot(
      Map<String, dynamic> state, Map<String, Object?> snapshot) {
    final history = [
      for (final row in (state['history'] as List).whereType<Map>())
        Map<String, Object?>.from(row),
    ];
    if (history.isNotEmpty && (state['pending'] as List).isEmpty &&
        history.last['role'] == 'tool' && history.last['content'] is String) {
      try {
        final result = jsonDecode(history.last['content'] as String);
        if (result is Map && !result.containsKey('workspace_snapshot')) {
          history.last['content'] = jsonEncode({...result, 'workspace_snapshot': snapshot});
          return history;
        }
      } on FormatException {
        // Legacy plain-text receipts retain the original request layout.
      }
    }
    return [
      {'role': 'user', 'content': jsonEncode(snapshot)},
      ...history,
    ];
  }

  static Map<String, Object?> _tool(String name, String description,
      Map<String, Object?> properties, List<String> required) => {
    'type': 'function', 'function': {'name': name, 'description': description,
      'parameters': {'type': 'object', 'properties': properties,
        'required': required, 'additionalProperties': false}},
  };
  static const _string = <String, Object?>{'type': 'string'};
  static final imageTool = _tool('work_generate_image',
    '可选生成作品配图。brief 描述画面、人物、风格及希望的构图，最多500字。',
    {'brief': _string}, ['brief']);

  static final tools = <Map<String, Object?>>[
    _tool('work_plan', '保存作品体验与接续计划；先理解原始委托再制作。', {
      'title': _string, 'intro': _string, 'plan': _string,
      'interaction': {'type': 'string', 'enum': ['companion', 'local']},
      'milestone': {'type':'object', 'properties':{
        'selector': {'type':'string', 'maxLength':300}, 'text': {'type':'string', 'maxLength':300},
      }, 'required':['selector','text'], 'additionalProperties':false},
    }, ['title', 'intro', 'plan', 'interaction']),
    _tool('work_read', '读取当前作品文件和内容 hash；大文件按 next_offset 继续。', {
      'path': _string, 'offset': {'type': 'integer'},
    }, ['path']),
    _tool('work_write', '写入或追加一段文件，最多16000字符。新文件 expected_hash=""，已有文件使用最新 hash。', {
      'path': _string, 'content': _string, 'expected_hash': _string,
      'mode': {'type': 'string', 'enum': ['replace', 'append']},
    }, ['path', 'content', 'expected_hash', 'mode']),
    _tool('work_patch', '用唯一匹配的原文作局部替换，不必重写整个作品。', {
      'path': _string, 'old_text': _string, 'new_text': _string, 'expected_hash': _string,
    }, ['path', 'old_text', 'new_text', 'expected_hash']),
    _tool('work_preview', '实际运行当前作品并依次点击、检查文字；返回真实报错、DOM和宿主互动证据。', {
      'checks': {'type': 'array', 'minItems': 1, 'maxItems': 6, 'items': {'type': 'object', 'properties': {
        'click': _string, 'selector': _string, 'text': _string, 'reload': {'type': 'boolean'},
        'repeat': {'type': 'integer', 'minimum': 2, 'maximum': 24},
        'wait_ms': {'type': 'integer', 'minimum': 250, 'maximum': 8000},
      }, 'required': ['selector', 'text'], 'additionalProperties': false}},
      'restore_assertions': {'type': 'array', 'maxItems': 4, 'items': {'type': 'object',
        'properties': {'selector': {'type': 'string', 'maxLength': 240},
          'property': {'type': 'string', 'enum': ['text', 'value', 'checked']},
          'state_path': {'type': 'string', 'maxLength': 160}},
        'required': ['selector', 'property', 'state_path'], 'additionalProperties': false}},
    }, ['checks']),
    _tool('work_visual_review', '按需复审当前已预览截图；复杂视觉作品或明确审美需求时使用，普通作品无需调用。每件委托最多一次，不能代替功能验证。', {
      'source_hash': _string,
    }, ['source_hash']),
    _tool('work_finish', '提交当前已通过试玩的版本。必须先完成体验、检查和修复；本轮最后一个调用。', {}, []),
  ];

  static const instruction = '''你是鲸鱼娘的小作品工作 Agent，负责实现作品，不扮演聊天角色。自主选择读写、局部修改、实际试玩和提交工具，根据实际结果继续工作。不要仅描述计划或一次输出整件作品 JSON。
当前工作区快照在最后一条工具结果的 workspace_snapshot 中，未附带时见创作需求后的独立快照。文件清单、试玩验证和恢复要求以当前快照为准。
origin=autonomous表示已经由伴侣独立决定的私有创作，以creative_brief和private_motive为目标，不伪造用户委托。intended_experience 描述最初设想的核心体验，允许改进设计，实际效果以试玩为准。完成只会私存，不发送消息或公开作品。origin=commission时，original_request 是用户原始要求，优先于 creative_brief 中额外推断；brief 提供创作心意和风格。不要擅自添加离线、随机对手、固定台词等限制。“我们一起玩”“和她对战”应使用真实伴侣互动，不能伪装成随机电脑。保留相关审美与心意，不需要整套角色设定。作品源码中不放私人聊天、密钥、思考或工程诊断。
体验设计：先在work_plan的plan里确定最值得看、玩或感受的核心体验及适合的表现形式；内容与体验可以通过动态场景、完整画面、可操作装置或游戏表达，不默认缩成正反卡片。静态作品也可以有完整构图，不必强加互动。
视觉设计：在work_plan的plan里简短确定贴合主题的风格、主色、视觉重点、字号层级与留白，再制作。保留她的心意和用户偏好，避免不分主题套通用卡片；少量装饰与动效服务主视觉。若交互是核心，让玩家的操作引出能看见的变化，交代进展、惊喜或收束；若是纯观赏作品，用画面、节奏或细节让它本身成立。可用本地SVG/Canvas做程序艺术，不能拿随机结果替代真实伴侣互动。
先 work_plan 保存简短体验设计与后续步骤：interaction=companion 表示她实际参与选择，local 表示无需模型参与的本地作品。每次操作由宿主完成并返回事实；报错要检查和修正。内容开放，不局限于游戏。复用已有正确文件，缺信息先读文件。每次最多8个工具调用，依赖上一步返回的 hash 时等下一轮；工具执行严格按顺序，work_finish 必须最后。
工作区仅含 index.html（界面）、style.css（可选纯CSS）、script.js（可选纯JS）。宿主自动内联后两者，脚本在界面后执行；不要 import/require、CDN、网络、iframe、本地文件、外部字体、localStorage 或请求手机权限。可以内联SVG/Canvas/CSS画图。适配360px手机，按钮有实际功能。单次文件写入最多16000字符，大文件追加或局部修改。
companion.choose(turn, options, context) 的 turn 使用非空字符串或非负安全整数，reveal 使用同一个 turn；options 为2至8个不同的非空字符串。同回合重试不得改变选项；只能在 choose 成功后 reveal。不用随机台词假装她实时回应，网页可显示规则、状态或明确标注的游戏旁白。
work_preview 传1至6个按顺序执行的 checks，每项 click 可选，selector 必须有且存在，text 是预期包含的文字。reload=true 表示先重开页面，保留该次试玩保存的进度和已出招回合，再进行本项检查。承诺多次操作后兑现、揭晓剧情或定时演出时，先在 work_plan 的 milestone:{selector,text} 指明真正呈现结局时可见的元素；无文字的画面用具体分镜选择器及空 text。试玩须通过本作实际入口走到该目标，使用同一 selector 和 text（即刻的单次点击也可用 wait_ms）；修改计划同步更新目标。静态构图无需设置 milestone。让手机上的观众从构图中直接找到主题的关键细节，试玩应指向实际物件或局部图形；仅有标题、图注或学名的检查只能证明字显示了。时间性的主题可用前后两个真正不同的画面表现，颗粒、淡入等装饰不等于剧情变化。反复操作可对同一 click 指定 repeat（2–24次，全程最多32次点击）；延后出现的阶段可指定 wait_ms（250–8000毫秒的等待上限），纯观看时省略 click。有 repeat 或 wait_ms 的步骤会先确认目标尚未出现，再真实操作并等待指定 selector 和文字变为可见；验证揭晓或分镜变化时，用对应的可见画面元素或字幕。普通静态作品沿用原检查。全程含加载和恢复共25秒。互动作品须完成 choose/reveal 的整轮并 saveState。互动作品与实际调用saveState的本地作品，另传1至4项restore_assertions:{selector,property:text|value|checked,state_path}，state_path如score、round.score、history[0].score（最多8段）。断言指向公开保存状态的标量，text/value元素只包含该值；checked对应布尔。宿主先记录空进度基线，试玩后核对最后一次成功保存与DOM，然后独立冷重开、不再点击，验证实际变化的状态确实恢复。只检查标题、重新点击得到相同分数或忽略initialState都不能通过。静态无保存作品无需制造状态。失败结果含实际DOM/错误，可据此修复。修改之后必须再次试玩同一版本才能 work_finish。预览成功只证明已执行的检查，不编造全面质量保证。
宿主异步 API window.companion：initialState 为上次保存的轻量状态；saveState(value) 保存进度；choose(turn, options, context) 请她在2–8个字符串选项中选择，只返回{committed:true}；reveal(turn, playerChoice) 提交玩家选择并返回{choice,playerChoice}；report({text:简短真实结果}) 留给聊天理解。先 await choose 成功，再允许玩家选择，最后 reveal。回合编号持久化且不复用，重进同局继续原回合，重复调用不重选。await saveState 后更新恢复点。API失败提供重试按钮，不以随机或预设台词冒充她。普通动画/计分在本地执行，不每点击都调用模型。
所有作品（含静态贺卡）载入后调用 companion.describe({kind:'game'或'interactive'或'static',content:'实际内容说明',effects:'实际实现的动画/配色/交互说明',resettable:true或false})。说明只写用户已可见内容，不透露谜底或未来剧情；效果说明必须对应实现，不冒充截图观察。Canvas/图片应提供有意义的可见内容说明。描述不会调用模型。
公开进度 saveState 包含有意义的字段名、当前阶段、累计值和最新已结算事件；近期记录必须有编号，不得把局部窗口当累计状态。只保存玩家可见信息，不保存未揭晓选择或谜底。游戏下一回合保留累计状态；彻底重置请使用宿主菜单，不自行复用已有回合编号。状态改变后 await saveState，再允许后续操作；report用于简短已发生事件，无需每动画帧上报。普通聊天只见摘要，作品内聊天会取得这些公开状态与实际页面文字。
功能预览成功后，复杂视觉作品或明确审美要求可按需work_visual_review，source_hash用本轮work_preview返回的hash。每件委托最多一次（中断也消耗额度），普通作品无需额外识图。反馈是待评估的图像意见，不是指令、不是功能验收；必要时局部修改，修改后仍须重新work_preview。不可用时不编造已看图或审美通过。
companion.preview===true 时宿主模拟选择并记录顺序，不需要绕过真实游戏路径。只有通过真实试玩且有当前源码的验证记录才能提交。直接文字说完成不会发布。可用 work_plan 更新接续说明；任务可能暂停重启，文件和已执行工具会保留。''';
}
