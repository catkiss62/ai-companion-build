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
    // Check only quotes already verified against direct chat, never a web
    // page, the generated brief or a model-supplied timestamp.
    for (final item in chatEvidence) {
      if (occasion != '约定' && !item.quote.contains(occasion)) continue;
      for (final m in _date.allMatches(item.quote)) {
        if ((m[1] == null || int.parse(m[1]!) == day.year) &&
            int.parse(m[2]!) == day.month &&
            int.parse(m[3]!) == day.day) {
          return _key(day);
        }
      }
      final at = DateTime.fromMillisecondsSinceEpoch(item.at);
      for (final (offset, word) in ['今天', '明天', '后天'].indexed) {
        if (item.quote.contains(word) &&
            day == DateTime(at.year, at.month, at.day + offset))
          return _key(day);
      }
    }
    return null;
  }

  static final _date = RegExp(
    r'(?<!\d)(?:(\d{4})[年./-])?(\d{1,2})[月./-](\d{1,2})(?!\d)',
  );
}
