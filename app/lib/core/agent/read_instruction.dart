import '../phone/phone_history_request.dart' show PhoneReadScope;
import '../memory/original_policy.dart' show SpokenWindow;

/// Explicit limits on this user's turn. Never derive permission from a
/// planner's paraphrase, a speaker's quoted dialogue or the tool arguments.
class ReadInstruction {
  ReadInstruction(String raw) : text = unquoted(raw);
  final String text;
  // Keep the original label for exact lookup. Preserve offsets so a refusal
  // immediately before the label still identifies the right file.
  static final workspaceName = RegExp(r'(?:报告|停用技能|技能|作品)-[^/\\，。；！？,;?\n「」“”"]+?\.(?:md|html)',caseSensitive:false);
  static String maskWorkspaceNames(String text) =>
      text.replaceAllMapped(workspaceName, (match) => '□' * (match.end - match.start));
  late final String instructionText = maskWorkspaceNames(text);

  static final _quotes = RegExp(r'「[^」]*」|“[^”]*”|『[^』]*』|‘[^’]*’|"[^"]*"|`[^`]*`');
  static final _instruction = RegExp(r'查|读|请念|帮我念|给我念|念给|念出|念一下|翻|搜索|检索|回看|核对|检查|看看|调用|联网|上网|说了|聊了|说过|聊过|谁|有哪些|什么|原文|原话|第.{1,3}段|别再|别用|不用|不要|请你|使用|提取|动用|调阅|访问');
  static String unquoted(String raw) => raw
      .replaceAll(RegExp(r'^\s*>[^\n]*', multiLine:true), '')
      .replaceAllMapped(_quotes, (m) {
        final body = m[0]!;
        // A quoted label is still an object, not an instruction.
        if (!_instruction.hasMatch(body) ||
            RegExp(r'^[「“『‘"`](?:报告|技能|停用技能|作品)-[^，。！？\n]+\.(?:md|html)[」”』’"`]$',caseSensitive:false).hasMatch(body)) return body;
        return ' ';
      }).trim();

  static final split = RegExp(r'[，,。；;！!？?\n]+');
  static const negative = r'(?:不要|不用|不必|不需要|不准|禁止|无需|不得|(?<![分特])别)(?:再|去|帮我|主动)*';
  static final decline = RegExp(negative + r'(?:检查|自查|查询|查看|查|看|翻|读取?|搜|打开|找|调取)');
  static final _all = RegExp('(?:$negative(?:调用|用|使用|启动)|不用)' +
      r'(?:任何|所有)?(?:工具|agent)',caseSensitive:false);
  static final _stop = RegExp(negative + r'(?:再)?(?:查|查询|检查|自查|搜|翻)(?:记录|了|啦|吧|啊|哦|哈|\s)*$');
  static bool stopsLookup(String clause) => _stop.hasMatch(clause);
  static final _system = RegExp(negative + r'(?:(?:查|检查|看|核对|查询)(?:一下|下)?(?:你的|自己的)?系统|自查)');
  static final _resumeSystem = RegExp(r'【检查系统】|(?:查|检查|查询|看看)(?:一下|下)?(?:你的|自己的)?系统|自查');
  late final bool noTools = _all.hasMatch(instructionText);
  late final bool noSystem = _deniesSystem();
  bool _deniesSystem() {
    var denied = false;
    for (final clause in instructionText.split(split)) {
      if (_system.hasMatch(clause) || _stop.hasMatch(clause)) {
        denied = true;
      } else if (_resumeSystem.hasMatch(clause) && !decline.hasMatch(clause)) {
        denied = false;
      }
    }
    return denied;
  }

  static final _stored = RegExp(r'记忆(?!力|测试)|长期(?:资料|事实|偏好)');
  static final _chat = RegExp(r'以前聊过|之前说过|旧聊天|聊天(?:原文|记录)|(?:昨天|前天|昨日|昨晚|当天|那天|之前|以前)的?记录|普通聊天|我们.{0,10}(?:说过|聊过)');
  static final _memory = RegExp('${_stored.pattern}|${_chat.pattern}');
  static final _room = RegExp(r'对谈|模型对话室|沉浸房间|两个模型');
  static final _otherLookup = RegExp(r'QQ|群聊|群里|私聊|工作区|对谈|沉浸房间|相册|网页|上网|网上|联网|网站|记忆力|记忆测试',caseSensitive:false);
  static final _lookup = RegExp(r'查|检索|搜|翻|找|读|回看|看看|核对|调取');
  static final _denyRead = RegExp('(?:$negative|先不|不|停止|取消)'
      r'(?:继续|再)?(?:查|检索|搜|翻|找|读|回看|看|核对|调取|打开)');
  static RegExpMatch? deniedRead(String clause) => _denyRead.firstMatch(clause);
  static bool deniesRead(String clause) => deniedRead(clause) != null;
  static final _memoryCommand = RegExp(
      r'(?:查|检索|搜|翻|找|读|回看|看看|核对|调取).{0,10}(?:(?:长期|本地|聊天|你的|我的|我们)?记忆(?!力)|以前聊过|之前说过|聊天原文|聊天记录|普通聊天|我们.{0,10}(?:说过|聊过))|'
      r'(?:记忆库|记忆[里中]|长期记忆|聊天记录|普通聊天).{0,8}(?:查|检索|搜|翻|找|回看|看看|核对|调取)');
  static final _nonRequest = RegExp(r'^(?:如果|假如|假设|比如|举例|他说|她说|转述|转告)|功能|按钮|误判|怎么设置|如何实现|设计成');
  bool get discussion => _nonRequest.hasMatch(instructionText);

  // Mentions, hypotheticals and questions about how retrieval works
  // cannot undo a refusal. Require a fresh request for that source.
  static final _declineMemoryUse = RegExp('(?:$negative|先不|不|停止|取消)'
      r'(?:继续|再)?(?:调用|使用|用|提取|调阅|动用|访问|从.+(?:查|搜|找|读|提取))|(?:不用|无需)(?:我的|你的)?长期记忆');
  static final _requestAgain = RegExp(
      r'^(?:这次|现在|不过|还是|那|但|请|你|再|帮我|替我|改为|改成|改|允许|可以|先|只|麻烦|直接|重新|顺便|然后|另外|去|给我|也)*'
      r'(?:查|检索|搜|翻|找|读|回看|看看|核对|调取|打开|调用|使用|提取)');
  // A source-specific refusal must survive re-planning with different arguments.
  // "别查记忆，查模型对谈" still permits the second, independent read.
  // Null means the owner has not separately requested or refused this source.
  // Reopening one source never erases the boundary on the other.
  ({bool? stored, bool? chat}) _readMemoryScope() {
    bool? stored, chat;
    var otherSource = false;
    for (final raw in instructionText.split(split)) {
      final clause = raw.replaceAll(RegExp(r'\s+'), '');
      final facts = _stored.hasMatch(clause);
      var history = _chat.hasMatch(clause);
      if (facts || history) {
        otherSource = false;
      } else if (_room.hasMatch(clause) || _otherLookup.hasMatch(clause) || SpokenWindow.outside(clause)) {
        otherSource = true;
      } else if (!otherSource && clause.contains('原话')) {
        history = clause.contains('聊天原话') || SpokenWindow.hasDate(clause);
      }
      if (!facts && !history) {
        if (_stop.hasMatch(clause)) stored = chat = false;
        continue;
      }
      final denied = _denyRead.hasMatch(clause) || _declineMemoryUse.hasMatch(clause);
      if (!denied && (!_requestAgain.hasMatch(clause) || _nonRequest.hasMatch(clause))) continue;
      if (facts) stored = !denied;
      if (history) chat = !denied;
    }
    return (stored:stored, chat:chat);
  }

  bool _deniesRoom() {
    var denied = false;
    for (final raw in instructionText.split(split)) {
      final clause = raw.replaceAll(_excludedView, ' ');
      if (_stop.hasMatch(clause) || _room.hasMatch(clause) && _denyRead.hasMatch(clause)) {
        denied = true;
      } else if (_room.hasMatch(clause) && _lookup.hasMatch(clause)) {
        denied = false;
      }
    }
    return denied;
  }

  // Public lookups are independent of model transport and local evidence.
  // A second clause must explicitly reopen this source, not just ask to
  // look up something else. Never use planner text to infer that permission.
  static final _denyWeb = RegExp('(?:$negative|先不|暂不|不|停止|取消)'
      r'(?:联网|上网|(?:查|搜|搜索|打开|读|读取|访问|刷新)(?:一下)?(?:公开)?(?:网页|网站|网址|网络))');
  static final _allowWeb = RegExp(
      r'^(?:这次|现在|还是|改成|改为)?(?:请|可以|允许|帮我|直接|重新)*(?:上网|联网)(?:查|看|搜|读|吧|了|$)');
  // Limit public-page reads independently of room transcripts. A later
  // explicit request for the page can reopen reading in this turn.
  late final String webInstruction = instructionText.replaceAll(_quotes, ' ');
  late final bool webSummaryOnly = _webSummaryLimit();
  late final String webEngineOnly = RegExp(
    r'(?:只|仅)(?:允许|能)?(?:使用|用|走)\s*(百度|Tavily)', caseSensitive: false,
  ).allMatches(webInstruction).lastOrNull?[1]?.toLowerCase() ?? '';
  late final bool noOfficialWebRecovery = webEngineOnly.isNotEmpty || RegExp(
    r'(?:只|仅)(?:允许|能)?(?:使用|用|走)\s*(?:订阅|M\s*Plan)|'
    r'(?:别|不用|禁止|不要)(?:再)?(?:使用|用|走)?(?:官方补查|官方搜索|DeepSeek补查|付费补查)',
    caseSensitive: false,
  ).hasMatch(webInstruction);
  bool _webSummaryLimit() {
    var limited = false;
    for (final raw in webInstruction.split(split)) {
      final clause = raw.replaceAll(RegExp(r'\s+'), '');
      if (RegExp(r'对谈|房间|群聊|档案|记忆').hasMatch(clause) &&
          !RegExp(r'网页|网址|网站|搜索结果').hasMatch(clause)) continue;
      if (RegExp(r'(?:只|仅)(?:要|看|读|查|需|用)(?:看|读)?(?:已有的?|网页的?|搜索(?:结果)?的?)?(?:摘要|片段|标题)|(?:不要|禁止|别|不许|不用)(?:再)?(?:点开|打开|抓取|读|读取|查阅)(?:网页)?(?:原文|正文|全文)').hasMatch(clause)) {
        limited = true;
      } else if (RegExp(r'^(?:现在|还是|改成|改为|可以|请|再)*(?:打开|读|读取|看|通读)(?:网页)?(?:原文|正文|全文)').hasMatch(clause)) {
        limited = false;
      }
    }
    return limited;
  }

  late final bool noWeb = _deniesWeb() ||
      RegExp(r'(?:禁止|不要|不得|不允许)(?:将[^。！？]{0,15})?外发').hasMatch(webInstruction);
  bool _deniesWeb() {
    var denied = false;
    for (final raw in instructionText.split(split)) {
      final clause = raw.replaceAll(RegExp(r'\s+'), '');
      if (_denyWeb.hasMatch(clause)) {
        denied = true;
      } else if (_allowWeb.hasMatch(clause)) {
        denied = false;
      }
    }
    return denied;
  }

  late final phoneScope = PhoneReadScope.parse(instructionText);
  late final _sources = _readMemoryScope();
  bool get noLongTerm => _sources.stored == false;
  // Do not replace declined recall with an unrequested archive search.
  bool get noChatHistory => _sources.chat == false || noLongTerm && _sources.chat == null;
  // Legacy callers ask whether ordinary chat archives may be consulted.
  bool get noMemory => noChatHistory;
  late final bool noRoom = _deniesRoom() ||
      (_roomScope.excludesOriginal && !_positiveView.hasMatch(_roomScope.words));
  bool get memoryRequest => !noTools && !discussion &&
      instructionText.split(split).any((c) => _memoryCommand.hasMatch(c) && !_denyRead.hasMatch(c) &&
          !_otherLookup.hasMatch(c) && (_stored.hasMatch(c) && !noLongTerm ||
              _chat.hasMatch(c) && !noChatHistory));

  // Only explicit wording can override a suggested view. Excluding a view
  // (e.g. "不要摘要") is different from declining the entire lookup.
  static final _original = RegExp(r'原话|原文|逐字|一字不差|具体怎么说|说的哪句');
  static final _positiveView = RegExp(r'摘要|总结|概括|详细|回看|翻看|查|读|看看|回顾|说了什么');
  static const _viewName = r'(?:摘要|概括|总结|原话|原文|逐字稿?|详细内容)';
  static const _viewVerb = r'(?:查看|查阅|读取|调取|读出|展示|贴出|引用|查|看|读|发|给)';
  static final _excludedView = RegExp(
      '(?:$negative|先不|不)(?:给我|让我|只)?$_viewVerb?(?:一下)?(?:给我)?(?:完整的?)?$_viewName|'
      '$_viewName(?:就)?(?:$negative|先不|不)(?:给我)?$_viewVerb(?:给我)?' r'[了吧]?$');
  static final _otherSource = RegExp(r'工作区|QQ|群聊|相册|网页|视频|普通聊天',caseSensitive:false);
  late final _roomScope = _scopeRoom();
  ({String words, bool excludesOriginal}) _scopeRoom() {
    // A leading restriction belongs to the first named source. Do not
    // borrow a later workspace or chat clause for the room request.
    final parts = instructionText.split(split);
    bool other(String s) => _memory.hasMatch(s) || _otherSource.hasMatch(s);
    final firstSource = parts.where((s) => _room.hasMatch(s) || other(s)).firstOrNull;
    var inRoom = firstSource == null || _room.hasMatch(firstSource);
    var excludesOriginal = false;
    final clauses = <String>[];
    for (final clause in parts) {
      if (_room.hasMatch(clause)) {
        inRoom = true;
      } else if (other(clause)) {
        inRoom = false;
      }
      if (!inRoom) continue;
      clauses.add(clause.replaceAllMapped(_excludedView, (match) {
        if (_original.hasMatch(match[0]!)) excludesOriginal = true;
        return ' ';
      }));
    }
    final words = clauses.join('，');
    return (words: words, excludesOriginal: excludesOriginal);
  }

  // Whether to offer a read and how much it may expose are independent.
  // A feature mentioned as the topic cannot lift an explicit summary limit.
  late final bool summaryOnly = _roomScope.excludesOriginal ||
      RegExp(r'(?:只要|只看|只读|仅需|只需|仅看|仅读)(?:已有的?)?摘要').hasMatch(_roomScope.words);
  late final bool roomRequest = !noRoom && _room.hasMatch(instructionText) &&
      RegExp(r'^(?:请|帮我|麻烦|我想|再)*(?:查看|查阅|查一下|翻看|回顾|回看|读取?|找一下|核对)')
          .hasMatch(instructionText) && summaryOnly;

  String? get roomView {
    if (noTools || noRoom) return null;
    if (summaryOnly) return 'summary';
    if (discussion) return null;
    final words = _roomScope.words;
    if (_original.hasMatch(words)) return 'transcript';
    if (RegExp(r'详细|具体说了|完整内容|来龙去脉').hasMatch(words)) return 'detail';
    if (RegExp(r'摘要|概括|总结').hasMatch(words)) return 'summary';
    return null;
  }

  bool blocksCall(String id, Map<String,String> args) => blocks(id) ||
      (noLongTerm && id.startsWith('chat_history.') && (args['memory_id'] ?? '').isNotEmpty) ||
      (id.startsWith('phone.') && !phoneScope.allows(args['section'] ?? 'all'));

  bool blocks(String id) => noTools ||
      (id == 'public_web.read' && (webSummaryOnly || webEngineOnly == '百度')) ||
      (noWeb && (id.startsWith('public_web.') || id == 'image.find_and_save' || id == 'image.web_send')) ||
      (id == 'system_self.read' && noSystem) ||
      (id == 'memory.search' && (noLongTerm || noChatHistory && _sources.stored != true)) ||
      (id.startsWith('chat_history.') && noChatHistory) ||
      ((id.startsWith('phone.') || id.startsWith('album.')) && phoneScope.blocks(id)) ||
      (id.startsWith('room_history.') && noRoom);
}


/// Explicit system inspection has three independent read permissions.
/// A topic such as "学习功能" names a capability, not its private statistics.
class InspectionSections {
  static const command = '【检查系统】';
  static const _sections = ['facts', 'outcomes', 'growth'];
  static final _deny = RegExp(ReadInstruction.negative +
      r'(?:检查|查询|查看|读取?|查|看|翻|包含|包括)?|不(?:检查|查|看|读|含|包括)|排除|跳过');
  static final _facts = RegExp(r'功能|能力|系统事实|实现|支持|边界|会什么|能做什么');
  static final _outcomes = RegExp(r'结果|记录|调用|行动|执行|做了什么|干了什么');
  static final _growth = RegExp(r'人格|学习|成长|学到|学了|候选|证据|成熟度|梦境整理');
  static final _recent = RegExp(r'最近|近期|刚才|上次|工具|联网|搜索|mcp', caseSensitive: false);

  static Set<String> _topics(String text) {
    final result = <String>{};
    if (_facts.hasMatch(text)) result.add('facts');
    final nouns = text.replaceAll(RegExp(r'(?:人格|成长|学习|搜索|联网|工具|调用)+(?:的)?(?:功能|能力)'), '');
    if (_growth.hasMatch(nouns)) result.add('growth');
    if (_outcomes.hasMatch(nouns) ||
        (result.isEmpty && _recent.hasMatch(nouns))) result.add('outcomes');
    if (result.isEmpty && RegExp(r'全部|所有|全面').hasMatch(nouns)) result.addAll(_sections);
    if (result.isEmpty && RegExp(r'系统|状态').hasMatch(nouns)) result.add('facts');
    return result;
  }

  // Null means no section is authorized. Do not fall back to an unrestricted
  // query after an explicit restriction, even if a later tool call asks.
  static String? resolve(String raw, {String proposed = 'all'}) {
    final explicit = raw.trimLeft().startsWith(command);
    final instruction = ReadInstruction(raw);
    if (instruction.blocks('system_self.read')) return null;
    final text = instruction.text;
    final body = explicit && text.startsWith(command) ? text.substring(command.length).trim() : text;
    final included = <String>{}, excluded = <String>{};
    for (final clause in body.split(ReadInstruction.split)) {
      final negative = _deny.firstMatch(clause);
      if (negative == null) {
        included.addAll(_topics(clause));
      } else {
        final after = _topics(clause.substring(negative.end));
        if (after.isEmpty) {
          excluded.addAll(_topics(clause));
        } else {
          excluded.addAll(after);
          included.addAll(_topics(clause.substring(0, negative.start)));
        }
      }
    }
    if (!explicit && excluded.isEmpty) return proposed;
    if (explicit && raw.trim() == command) return 'all';
    if (explicit && body.isEmpty) return null;
    if (included.isEmpty && excluded.isEmpty) {
      if (_deny.hasMatch(body)) return null;
      return RegExp(r'全部|所有|全面').hasMatch(body) ? 'all' : 'facts';
    }
    if (!explicit && proposed != 'all') {
      included.retainAll(proposed.split('+'));
    }
    final result = _sections.where((s) => included.contains(s) && !excluded.contains(s)).toList();
    return result.isEmpty ? null : result.length == _sections.length ? 'all' : result.join('+');
  }
}
