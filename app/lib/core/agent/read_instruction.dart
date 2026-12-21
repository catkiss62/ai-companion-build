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
