import '../mcp/cedar_game_correction.dart';

/// A current request about a game does not establish a standing habit. This
/// check has no storage side effects and never changes the original messages.
abstract final class CedarMemoryScope {
  static final _game = RegExp(
    r'游戏厅|街机|游戏币|筹码|奖柜|兑奖|兑换额度|老虎机|轮盘|扭蛋|游戏存档|游戏关卡|'
    r'(?:玩|打|一局|几局|来局)\s*(?:21点|二十一点)|Cedar\s*Toy|\bwinnings\b',
    caseSensitive: false,
  );
  static final _island = RegExp(r'鱼缸岛|鱼缸小镇|鲸鱼岛|鲸币|鲸遇|饭票|岛服|上岛');
  static final _habit = RegExp(
    r'每次|每回|每一?局|每玩|以后|往后|今后|平时|平常|一向|通常|习惯|长期|总是|一直都|随时|不用再问|'
    r'我(?:很|更|最|不|就|只|比较|一直|一直都)?(?:喜欢|偏爱|偏好|讨厌)|别总|别再|不要再|不要总|不用一直|禁止|不许',
  );
  static final _rule = RegExp(
    r'不等于|≠|不同于|两回事|不是.{0,12}而是|只能用|不能[用换]|才(?:能|可以)兑换|规则是|是指',
  );
  static final _experience = RegExp(
    r'(?:我们?|咱们|一起|上次|刚才|第一次).{0,20}(?:[玩抽领买兑查攒换打]了|玩过|抽到|换到|领到|通关了)',
  );
  static final _gameAction = RegExp(r'兑换|奖品|查奖|玩.{0,8}游戏|攒币|换什么|查余额|下注');
  static final _action = RegExp(
    r'看看|看下|看一[看下眼]|瞅瞅|查看|查|逛|试试|抽|兑换|兑奖|换个|能换|换什么|攒|玩|领|买|开局|种下|下注|押注|打几|钓|探索',
  );
  static final _request = RegExp(
    r'这次|本次|这回|本局|这局|下一?次|下回|下局|今天|今晚|明天|等会|待会|现在|先去|再去|'
    r'可以|要不|不如|建议|试试|看看|瞅瞅|去查|去玩|去换|去逛|去兑|想换什么|查一下|看一下|看下|[吗吧？?]',
  );

  /// Call only for a scoped game suggestion. A short reply can omit the
  /// game name, so the caller must establish that context independently.
  static bool temporaryAdvice(String userText) =>
      _action.hasMatch(userText) &&
      _request.hasMatch(userText) &&
      !_island.hasMatch(userText) &&
      !_habit.hasMatch(userText) &&
      !_experience.hasMatch(userText) &&
      !_rule.hasMatch(userText) &&
      !CedarGameCorrection.accepts(userText);

  static String hint(String user, String assistant, {required bool gameShare}) {
    if (!gameShare && !_game.hasMatch(user) && !_game.hasMatch(assistant)) {
      return '';
    }
    return '游戏厅里，单次查奖、试玩、攒币和临时许可不写入或强化长期偏好。需要后续执行的单次安排只记 game_arrangements 的 once。'
        '持续偏好须有用户明确原话，保留真实规则纠正和值得纪念的共同经历。';
  }

  /// Check the cited sentence, including timing qualifiers omitted from a
  /// shorter quote. Do not use an active session or an unrelated game tag
  /// alone to disqualify other facts in the same turn.
  static bool blocksPersonalClaim({
    required String userText,
    required String quote,
    required String content,
    required Iterable<String> tags,
  }) {
    if (_island.hasMatch(content)) return false;
    final named = _game.hasMatch(content);
    if (!named && !_gameAction.hasMatch(content)) {
      return false;
    }
    final gameClaim = named || tags.any(_game.hasMatch);
    final matching = RegExp(r'[^。！？!?；;\n]+[。！？!?；;\n]*')
        .allMatches(userText)
        .map((m) => m[0]!)
        .where((s) => s.trim().isNotEmpty && s.contains(quote));
    bool temporary(String s) => (gameClaim || _game.hasMatch(s)) && temporaryAdvice(s);
    if (matching.isEmpty) return temporary(quote);
    return matching.every(temporary);
  }
}
