import '../perception/festival_context.dart';

/// A delivery date is optional metadata on an independently approved idea.
/// Calendar hints never make a source eligible or trigger a creation review.
abstract final class CreativeOccasion {
  static String _key(DateTime day) => day.toIso8601String().substring(0, 10);

  static Map<String, List<String>> calendar(DateTime instant) {
    final now = instant.toLocal();
    final dates = <String, List<String>>{};
    for (var i = 0; i <= 7; i++) {
      final day = DateTime(now.year, now.month, now.day + i);
      final names = FestivalContext.onDate(day);
      if (names.isNotEmpty) dates[_key(day)] = names;
    }
    return dates;
  }

  static DateTime? _parse(Object? value) {
    if (value is! String || value.length != 10) return null;
    final day = DateTime.tryParse(value);
    return day != null && _key(day) == value ? day : null;
  }

  static String? targetDay({
    required DateTime now,
    required Map<String, List<String>> festivalDates,
    required Map decision,
    required Iterable<({String quote, int at})> chatEvidence,
    Object? heldDay,
  }) {
    // Starting a held idea can omit the optional fields. Preserve the original
    // day even after expiry so a late finish can go directly to the library.
    if (_parse(heldDay) != null &&
        decision['gift_for_partner'] != false &&
        (decision['target_day'] == null || decision['target_day'] == heldDay)) {
      return heldDay as String;
    }
    if (decision['gift_for_partner'] != true) return null;
    final day = _parse(decision['target_day']);
    final occasion = decision['occasion'];
    if (day == null ||
        _key(day).compareTo(_key(now.toLocal())) < 0 ||
        occasion is! String) {
      return null;
    }
    if (!const {'生日', '纪念日', '约定'}.contains(occasion)) {
      final key = _key(day);
      return festivalDates[key]?.contains(occasion) == true ? key : null;
    }
    for (final item in chatEvidence) {
      final at = DateTime.fromMillisecondsSinceEpoch(item.at);
      for (final clause in quotedClauses(item.quote, item.quote)) {
        for (final m in _date.allMatches(clause)) {
          final before = clause.substring(0, m.start).trim();
          final after = clause.substring(m.end).trim();
          if (!_belongsToPartner(occasion, before, after)) continue;
          final relative = m[4];
          if (relative != null) {
            final offset = ['今天', '明天', '后天'].indexOf(relative);
            if (day == DateTime(at.year, at.month, at.day + offset)) {
              return _key(day);
            }
          } else if ((m[1] == null || int.parse(m[1]!) == day.year) &&
              int.parse(m[2]!) == day.month &&
              int.parse(m[3]!) == day.day) {
            return _key(day);
          }
        }
      }
    }
    return null;
  }

  // Never let a model excerpt remove a denial, a speaker or a question mark.
  // Uncertain dates only lose the optional scheduling metadata.
  static Iterable<String> quotedClauses(String text, String quote) sync* {
    if (_withdrawn.hasMatch(text)) return;
    var reported = false;
    for (final part in text.split(_separator)) {
      final clause = part.trim();
      if (!reported && clause.isNotEmpty && quote.contains(clause) &&
          !_uncertain.hasMatch(clause)) yield clause;
      reported = _reported.hasMatch(clause);
    }
  }

  static final _separator = RegExp(r'[，,。！!；;\n]');
  static final _uncertain = RegExp(
    r'[?？“”「」『』"]|假如|假设|如果|例如|比如|可能是|也许|好像是|'
    r'不是|并非|不在|取消|作废|说错|记错|弄错|改期|不算|吗|是不是',
  );
  static final _reported = RegExp(r'(?:说|写|问|告诉我|假设|如果|比如)[：:]?$');
  static final _withdrawn = RegExp(
    r'别送|不要送|不用送|(?:日子|日期|生日|约定).{0,5}(?:记错|弄错|说错|取消|作废)|'
    r'(?:^|[，,。；;])(?:我)?(?:说错了|记错了|弄错了|改期了|取消了|算了|不对|不算数)',
  );
  static final _date = RegExp(
    r'(?<!\d)(?:(\d{4})[年./-])?(\d{1,2})[月./-](\d{1,2})(?!\d)[日号]?|'
    r'(?<!大)(今天|明天|后天)',
  );
  static const _birthday = r'我(?:自己)?的?生日';
  static const _anniversary = r'(?:我们(?:俩|两个)?|咱们|咱俩|我和你|你和我)的?(?:相识|恋爱|结婚|在一起)?(?:周年)?纪念日';
  static final _owners = {
    '生日': RegExp('^$_birthday(?:就|定)?(?:是|在|是定在|[：:])?\$'),
    '纪念日': RegExp('^$_anniversary(?:就|定)?(?:是|在|[：:])?\$'),
    '约定': RegExp(r'^(?:那就|我们(?:俩)?|咱们|咱俩|我和你|你和我)?(?:就)?(?:约好|约定|说好|约在)(?:了)?(?:在|是)?$'),
  };
  static final _subjects = {
    '生日': RegExp('^(?:(?:就)?是$_birthday|我过生日|我生日)'),
    '纪念日': RegExp('^(?:就)?是$_anniversary'),
    '约定': RegExp(r'^(?:是)?(?:我们|咱俩|咱们|你和我|我和你)约(?:定|好)的日子'),
  };

  static bool _belongsToPartner(String occasion, String before, String after) {
    return _owners[occasion]!.hasMatch(before) ||
        (before.isEmpty && _subjects[occasion]!.hasMatch(after));
  }
}
