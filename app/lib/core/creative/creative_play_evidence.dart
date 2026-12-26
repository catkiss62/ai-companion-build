/// Host-recorded, revealed interactions only. This never authorizes Cedar
/// operations, live activity claims, arbitrary scores, or sealed choices.
class CreativePlayEvidence {
  const CreativePlayEvidence({this.works = const {}, this.scopedAt});
  final Map<String, int> works;
  final int? scopedAt;

  // These name the external operations already guarded by the Cedar adapter.
  // A local game must not turn its existence into permission to claim them.
  static final _externalOperation = RegExp(
      r'Cedar|MCP|游戏厅|钓鱼|鱼漂|浮标|鱼竿|池塘|钓点|鱼饵|饵盒|下矿|挖矿|采矿|矿洞|图鉴|花园|种植|浇水|旅行|探索|决斗|对弈|'
      r'(钓了|甩了|抛了).{0,10}(竿|条|鱼)|'
      r'(这就|马上|现在就).{0,6}(进去|进房|加入|开局|开始玩|杀进去)',
      caseSensitive: false);

  // Permit just a statement of play. Substitute one exact title (including
  // any quotation marks) so a second title, a result, or a round count cannot
  // silently ride along with a match. Never infer a win from page-owned data.
  static const _title = '\u0001';
  static final _interaction = RegExp(
    r'^(?:我(?:们)?|咱俩|和你|跟你|一起|之前|以前|(?:刚才|刚刚|昨晚|昨天|今天|\u0001)[，,]?|'
    r'这局|这一局|那局|那一局|已经|真的|确实|曾经|在|这款|这个|游戏)*'
    r'(?:玩了|玩过|打了|开了|体验了|体验过)'
    r'(?:一局|一把|一次)?(?:\u0001)?(?:(?:这个|那个|这款|那款|这|那)?游戏)?'
    r'(?:了|啦|呀|啊|哦|呢)?[。！!，,；;]*$',
  );

  bool supports(String sentence, {bool recent = false, DateTime? now}) {
    if (_externalOperation.hasMatch(sentence) || sentence.contains(_title)) return false;
    final text = sentence.replaceAll(RegExp(r'\s+'), '');
    final local = (now ?? DateTime.now()).toLocal();
    final instant = local.millisecondsSinceEpoch;
    bool valid(int at) {
      final immediate = recent || text.contains('刚刚') || text.contains('刚才');
      if (at == 0) return !immediate && !RegExp(r'今天|昨天|昨晚').hasMatch(text);
      if (at < 0 || at > instant || (immediate && instant - at > 3600000)) return false;
      final played = DateTime.fromMillisecondsSinceEpoch(at);
      final date = DateTime(played.year, played.month, played.day);
      if (text.contains('今天') && date != DateTime(local.year, local.month, local.day)) return false;
      if ((text.contains('昨天') || text.contains('昨晚')) &&
          date != DateTime(local.year, local.month, local.day - 1)) return false;
      return !text.contains('昨晚') || played.hour >= 18;
    }
    for (final entry in works.entries) {
      final title = entry.key;
      if (title.length <= 1 || !sentence.contains(title)) continue;
      final name = title.replaceAll(RegExp(r'\s+'), '');
      if (name.isEmpty) continue;
      for (final form in ['《$name》', '「$name」', '“$name”', name]) {
        if (text.contains(form) && _interaction.hasMatch(text.replaceFirst(form, _title))) {
          return valid(entry.value);
        }
      }
    }
    // Only an explicitly scoped, unnamed interaction may use a pronoun.
    return scopedAt != null && valid(scopedAt!) && _interaction.hasMatch(text);
  }
}
