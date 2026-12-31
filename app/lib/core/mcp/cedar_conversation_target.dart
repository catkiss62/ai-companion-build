import '../models/chat_message.dart';
import 'cedar_game_protocol.dart';

/// A recent, explicit catalog reference is evidence for the Agent, not a
/// command to start a game. The pre-reply Jev gate remains authoritative.
class CedarConversationTarget {
  const CedarConversationTarget._();

  // Veto only. These checks never grant a control action, select a new game
  // on the user's behalf, or reinterpret "don't pause" as a request to resume.
  static final _pause = RegExp(r'暂停|停一下|停一停|停下|停止|停掉|\bpause\b',caseSensitive:false);
  static final _noPause = RegExp(
    r'(?:不要|不用|无需|不必|不想|别|不需要|(?<!能)不能|取消|撤回|撤销|不)(?:再|去|让你|帮我|先|真的?|实际|执行)*'
    r'(?:把.{1,12}?|刚才的?)?(?:暂停|停)|(?:暂停|停下).{0,6}(?:取消|撤回|撤销|不用了|不要了|别执行)|\b(?:do not|don.t|never) pause\b',
    caseSensitive:false);
  static final _askPause = RegExp(
    r'请问|能否|是否|能不能|可不可以|支持|(?:可以|能).{0,12}(?:暂停|停下)|暂停.{0,10}(?:吗|功能|键|按钮)|'
    r'怎么|如何|什么|会不会|会怎样|\b(?:can|could) (?:you|I|we) pause\b',
    caseSensitive:false);
  static final _withdraw = RegExp(
    r'^(?:那|现在|还是|我|先|刚才的?)?(?:算了(?:当我没说)?|当我没说|(?:先)?(?:不用|不要|别)(?:了|执行|停|操作)|'
    r'(?:撤回|撤销|取消)(?:刚才|之前|上面|这个|那句|这句|刚刚|前面)?(?:说的|的)?(?:话|要求|命令|指令|请求|操作|那句话)?)'
    r'(?:了|吧|啊|啦)?$');

  static bool withdrawsReference(String text) =>
      _withdraw.hasMatch(text.trim().replaceFirst(RegExp(r'[，,。；;！!？?.]+$'), '').trimRight());

  static bool pauseVetoed(String text) {
    var blocked = false;
    for (final part in text.split(RegExp(r'[，,。；;！!？?\n]+'))) {
      final clause = part.trim();
      if (_withdraw.hasMatch(clause)) {
        blocked = true;
      } else if (_pause.hasMatch(clause) || _noPause.hasMatch(clause)) {
        final delegate = RegExp(r'帮我|替我|给我|麻烦|请(?!问)|please',caseSensitive:false).hasMatch(clause);
        blocked = _noPause.hasMatch(clause) ||
            RegExp(r'只(?:是)?(?:想)?(?:问|了解|知道|讨论)|假如|如果|例如|比如').hasMatch(clause) ||
            !delegate && _askPause.hasMatch(clause);
      } else if (RegExp(r'^(?:我)?只(?:是)?(?:想)?(?:问问|问一下|问下|了解一下|讨论一下)(?:而已)?$').hasMatch(clause)) {
        blocked = true;
      }
    }
    return blocked;
  }

  static final _before = RegExp(
    r'(?:除了?|排除|跳过|换掉|不是|不要|不想|不用|别|不再|不许|禁止|不)'
    r'(?:再|去|要|想|玩|继续|进|打开|选|上次|之前|刚才|原来|那个|这个|的|旧|老|玩了|\s)*[「“《"]?$|'
    r'\b(?:except|skip|not|avoid|don.t play)\s+$', caseSensitive:false);
  static final _after = RegExp(
    r'^[\s」”》"]*(?:这个游戏|这局|游戏)?(?:就|先|暂时|还是)?(?:算了|除外|排除|放一放|放放|'
    r'(?:不想|不再|不要|别|不)(?:再|继续|去)?(?:玩|选|进|要了))');

  /// Last explicit mention wins within a message. An excluded name is never
  /// a positive target; no reference at all still permits short acceptances.
  static bool? _reference(String text, String id, String title) {
    final names = {id.toLowerCase(),title.toLowerCase(),...CedarCatalogParser.displayAliases(id)};
    final runes = title.toLowerCase().runes.toList(growable:false);
    for (var length=runes.length-1; length>=4; length--) {
      names.add(String.fromCharCodes(runes.take(length)));
    }
    var start=-1, end=-1;
    for (final name in names) {
      if (name.isEmpty) continue;
      final pos=text.lastIndexOf(name);
      if (pos>=0 && (pos+name.length>end || (pos+name.length==end && pos<start))) {
        start=pos;
        end=pos+name.length;
      }
    }
    if (start<0) return null;
    final before=text.substring(0,start), after=text.substring(end);
    if (RegExp(r'除了?[\s「“《"]*$').hasMatch(before) &&
        RegExp(r'^[\s」”》"]*(?:以?外)?[，,\s]*(?:其他|其它|别的|其余|别的游戏|其他游戏)(?:的|游戏)?(?:都|一概)?不').hasMatch(after)) {
      return true;
    }
    return !_before.hasMatch(before) && !_after.hasMatch(after);
  }

  static bool excluded(String text,String gameId,String title) =>
      _reference(text.toLowerCase(),gameId,title)==false;

  static Set<String> exclusions(String raw, String catalog, Map<String,String> sessions) {
    if (!RegExp(r'除|跳过|换掉|不|别|禁止|算了|放放|放一放|except|skip|not|avoid|don.t',caseSensitive:false).hasMatch(raw)) {
      return const {};
    }
    final text=raw.toLowerCase();
    return {
      for(final entry in CedarCatalogParser.parse(catalog))
        if (_reference(text,entry.id,entry.title)==false) entry.id,
      for(final entry in sessions.entries)
        if (_reference(text,entry.key,entry.value)==false) entry.key,
    };
  }

  static String recentGameId({
    required String latestUserText,
    required DateTime now,
    required List<ChatMessage> previous,
    required String catalog,
  }) {
    final entries = CedarCatalogParser.parse(catalog);
    String? target(String raw) {
      final text=raw.toLowerCase();
      var found='';
      var excluded=false;
      for (final entry in entries) {
        final positive=_reference(text,entry.id,entry.title);
        if (positive==null) continue;
        if (!positive) { excluded=true; continue; }
        if (found.isNotEmpty) return '';
        found=entry.id;
      }
      if (found.isNotEmpty) return found;
      return excluded || RegExp(r'换(?:一)?个(?:别的)?游戏|换别的|换一个|不玩这个').hasMatch(text) ? '' : null;
    }
    final current = target(latestUserText);
    if (current!=null) return current;
    for (final message in previous.reversed.take(6)) {
      if (message.createdAt.isAfter(now)) continue;
      if (!message.isUser) continue;
      final earlier = target(message.content);
      if (earlier!=null) return earlier;
    }
    return '';
  }

  static bool conflictsWithPlan({
    required String targetGameId,
    Set<String> excludedGameIds=const {},
    required Iterable<({String toolId, String gameId})> calls,
  }) => calls.any((call) =>
      (call.toolId == 'cedar_toy.get_guide' ||
          call.toolId == 'cedar_toy.play' || call.toolId == 'cedar_toy.start_timed_play') &&
      (excludedGameIds.contains(call.gameId) ||
          (targetGameId.isNotEmpty && call.gameId != targetGameId)));
}
