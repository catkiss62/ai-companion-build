/// Explicit limits on this user's turn. Never derive permission from a
/// planner's paraphrase, a speaker's quoted dialogue or the tool arguments.
class ReadInstruction {
  ReadInstruction(String raw) : text = unquoted(raw);
  final String text;
  static final _quotes = RegExp(r'「[^」]*」|“[^”]*”|『[^』]*』|"[^"]*"|`[^`]*`');
  static final _instruction = RegExp(r'查|读|翻|搜索|检查|看看|调用|联网|说了|聊了|说过|聊过|谁|有哪些|什么|原文|第.{1,3}段|别再|不用|不要|请你');
  static String unquoted(String raw) => raw
      .replaceAll(RegExp(r'^\s*>[^\n]*', multiLine:true), '')
      .replaceAllMapped(_quotes, (m) {
        final body = m[0]!;
        // A quoted label is still an object, not an instruction.
        if (!_instruction.hasMatch(body) ||
            RegExp(r'^[「“『"`](?:报告|技能|作品)-[^，。！？\n]+\.(?:md|html)[」”』"`]$',caseSensitive:false).hasMatch(body)) return body;
        return ' ';
      }).trim();

  static final split = RegExp(r'[，,。；;！!？?\n]+');
  static const negative = r'(?:不要|不用|不必|不需要|不准|禁止|无需|不得|(?<![分特])别)(?:再|去|帮我|主动)*';
  static final decline = RegExp(negative + r'(?:检查|自查|查询|查看|查|看|翻|读取?|搜|打开|找|调取)');
  static final _all = RegExp('(?:$negative(?:调用|用|使用|启动)|不用)' +
      r'(?:任何|所有)?(?:工具|agent)',caseSensitive:false);
  static final _stop = RegExp(negative + r'(?:再)?(?:查|查询|检查|自查|搜|翻)(?:记录|了|啦|吧|啊|哦|哈|\s)*$');
  static final _system = RegExp(negative + r'(?:(?:查|检查|看|核对|查询)(?:一下|下)?(?:你的|自己的)?系统|自查)');
  static final _resumeSystem = RegExp(r'【检查系统】|(?:查|检查|查询|看看)(?:一下|下)?(?:你的|自己的)?系统|自查');
  late final bool noTools = _all.hasMatch(text);
  late final bool noSystem = _deniesSystem();
  bool _deniesSystem() {
    var denied = false;
    for (final clause in text.split(split)) {
      if (_system.hasMatch(clause) || _stop.hasMatch(clause)) {
        denied = true;
      } else if (_resumeSystem.hasMatch(clause) && !decline.hasMatch(clause)) {
        denied = false;
      }
    }
    return denied;
  }

  bool blocks(String id) => noTools || (noSystem && id == 'system_self.read');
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
