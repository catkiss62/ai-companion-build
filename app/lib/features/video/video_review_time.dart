final _videoCorrection = RegExp(
  r'准确(?:地|的)?说|确切(?:地|的)?说|更正[为到]|应该改为|我指的是|我说的是|应该是|而是|'
  r'不是[^，,。！？\n]{1,24}[，,]\s*是',
);

final _excludedVideoTime = RegExp(
  r'两个视频|两条视频|两段视频|这两[条个段部]视频|视频通话|摄像头|倒计时|计时器|用时|'
  r'秒后(?![面的]|.{0,6}(?:画面|镜头|出现|发生))|等(?:待|我)?\s*(?:\d|[一二两三四五六七八九十])[^，,。!?！？\n]{0,6}[分秒]|'
  r'北京时间|几点|闹钟|提醒我',
);

const _digits = r'零〇一二两三四五六七八九十百千';
const _number = '(?:[0-9]{1,4}|[$_digits]{1,8})';

// Keep clock, spoken and abbreviated times in the order in which they are
// mentioned. A bare number is neither a timestamp nor a seek request.
final _timeToken = RegExp(
  r'(?<!\d)(?<!\d[:：])(?<clock>\d{1,3})[:：](?<seconds>[0-5]\d)(?:[.．](?<fraction>\d{1,3}))?(?!\d|[:：]\d)|'
  '(?<![0-9$_digits])(?:第\\s*)?(?:'
  '(?<minute>$_number)\\s*分(?<unit>钟)?'
  '(?:\\s*(?<tail>$_number)(?:[.．](?<decimal>\\d{1,3}))?\\s*(?<suffix>秒)?|\\s*(?<whole>整|半))?'
  '|(?<standalone>$_number)(?:[.．](?<millis>\\d{1,3}))?\\s*秒)',
);

int _readNumber(String word) {
  final numeric = int.tryParse(word);
  if (numeric != null) return numeric;
  word = word.replaceAll('两', '二').replaceAll('〇', '零');
  if (!RegExp(r'[十百千]').hasMatch(word)) {
    return word.split('').fold<int>(
      0, (n, c) => n * 10 + '零一二三四五六七八九'.indexOf(c),
    );
  }
  var total = 0, digit = 0;
  for (final c in word.split('')) {
    final unit = const {'十': 10, '百': 100, '千': 1000}[c];
    if (unit == null) {
      digit = '零一二三四五六七八九'.indexOf(c);
    } else {
      total += (digit == 0 ? 1 : digit) * unit;
      digit = 0;
    }
  }
  return total + digit;
}

int? _position(RegExpMatch match, String text) {
  final before = text.substring(match.start > 14 ? match.start - 14 : 0, match.start);
  final after = text.substring(match.end).trimLeft();
  if (RegExp(r'(?:时长|长度|持续|耗时|花了|用了|只有|长达|总共|看了|等了|还剩|打分|得分|得了|评分|打了?)(?:是|为|约|有)?\s*$').hasMatch(before) ||
      RegExp(r'^(?:的)?(?:视频|短片|广告|挑战|片长|时长|倒计时|长度|时间之内)').hasMatch(after)) {
    return null;
  }
  if (match.namedGroup('clock') != null &&
      RegExp(r'(?:今天|明天|昨天|今晚|明晚|上午|早上|下午|晚上|凌晨)\s*$').hasMatch(before)) {
    return null;
  }
  final m = match.namedGroup('minute') ?? match.namedGroup('clock');
  final s = match.namedGroup('tail') ?? match.namedGroup('seconds') ??
      match.namedGroup('standalone');
  final minutes = m == null ? 0 : _readNumber(m);
  if (s == null) {
    final whole = match.namedGroup('whole');
    if (whole == null && match.namedGroup('unit') == null &&
        !RegExp(r'^(?:处|时|附近|那里)').hasMatch(after)) return null;
    return minutes * 60000 + (whole == '半' ? 30000 : 0);
  }
  final seconds = _readNumber(s);
  if (m != null && seconds >= 60) return null;
  if (match.namedGroup('tail') != null && match.namedGroup('suffix') == null &&
      RegExp(r'^[0-9零〇一二两三四五六七八九十百千元块点年月日号次人个期集比%％]').hasMatch(after)) {
    return null;
  }
  final fraction = match.namedGroup('fraction') ?? match.namedGroup('decimal') ??
      match.namedGroup('millis') ?? '';
  return (minutes * 60 + seconds) * 1000 + int.parse(fraction.padRight(3, '0'));
}

/// Marker used only for the unknown-title check. Keep unrelated nouns so
/// "回看海边四分十四" cannot silently pick a different bound video.
String maskVideoPositions(String text) => text.replaceAllMapped(_timeToken,
    (m) => _position(m as RegExpMatch, text) == null ? m[0]! : '⏱');

/// For corrections, only the replacement is relevant. Keep other distinct
/// anchors together, e.g. "37秒和四分十四是同一句话".
List<int> videoPositionsMs(String text) {
  if (_excludedVideoTime.hasMatch(text)) return const [];
  final correction = _videoCorrection.allMatches(text).lastOrNull;
  final positions = <int>{};
  for (final match in _timeToken.allMatches(text)) {
    final ms = _position(match, text);
    if (ms == null) continue;
    if (correction != null && match.start >= correction.end &&
        text.substring(correction.end, match.start).trim().isEmpty) {
      positions.clear();
    }
    positions.add(ms);
  }
  return positions.toList();
}

/// The current share already establishes the video. Its note may identify a
/// shot without asking a question, but timers and comparisons select no frame.
List<int> videoShareFocusPoints(String note, int durationMs) {
  if (_excludedVideoTime.hasMatch(note) || durationMs <= 0) return const [];
  final positions = videoPositionsMs(note);
  if (positions.isEmpty && RegExp(r'片尾|结尾|最后').hasMatch(note)) {
    return [durationMs > 2500 ? durationMs - 2500 : 0];
  }
  // One detail frame per minute, at most two minutes per initial share.
  final minutes = <int>{};
  return positions
      .where((ms) => ms < durationMs && minutes.add(ms ~/ 60000))
      .take(2)
      .toList();
}

int? videoShareFocusMs(String note, int durationMs) =>
    videoShareFocusPoints(note, durationMs).firstOrNull;

int? videoPositionMs(String text) => videoPositionsMs(text).firstOrNull;

// Only a multiple-anchor, explicit visual request can add one closed
// question to the existing router. No new classification request is made.
final _reviewVerb = RegExp(
  r'再看|重看|重新看|仔细看|复看|回看|看一[眼下]|看看|帮(?:我|忙)看|核实|核对|确认一下|请看|你看(?!过|懂|明白|清楚了|完|到了)|能否看|^看(?!过|懂|明白|清楚了|完|到了)',
);
final _declined = RegExp(r'(?:别|不(?:要|用|必|需要)|无需|禁止)(?:帮我|你)?(?:重新|仔细|再|回|复)?(?:看|核对|核实)');
final _clauseBreak = RegExp(r'[，,。；;！？!?\n]');
final _comparison = RegExp(r'联系|关联|关系|区别|差别|对比|比较|呼应|一样|相同|不同|同一句|两者|两处有');

List<int> videoReviewCandidates(String text) {
  if (!_reviewVerb.hasMatch(text)) return const [];
  final positions = videoPositionsMs(text);
  return positions.length == 2 ? positions : const [];
}

int? _oneReview(String text, List<int> positions, String? hint) {
  if (positions.isEmpty) return null;
  if (positions.length == 1) return _hasReviewIntent(text) ? positions.first : null;
  if (positions.length > 2 || !_reviewVerb.hasMatch(text) ||
      hint == 'notes' || hint == 'ambiguous') return null;

  final direct = <int>{}, declined = <int>{};
  for (final part in text.split(_clauseBreak)) {
    final clause = part.trim();
    final at = videoPositionsMs(clause).where(positions.contains).toSet();
    if (_declined.hasMatch(clause)) {
      if (at.isEmpty) return null;
      declined.addAll(at);
    } else if (at.length == 1 && _reviewVerb.hasMatch(clause) &&
        !_comparison.hasMatch(clause)) {
      direct.add(at.single);
    }
  }
  direct.removeAll(declined);
  if (direct.length == 1) {
    if (hint != null && int.tryParse(hint) != direct.single) return null;
    return direct.single;
  }
  // A semantic answer is a candidate from this turn, never a free-form time.
  // A conflicting/unknown time, a refusal or a comparison cannot select a frame.
  if (_comparison.hasMatch(text) || _declined.hasMatch(text)) return null;
  if (hint != null) {
    final selected = int.tryParse(hint);
    return selected != null && positions.contains(selected) ? selected : null;
  }
  // An explicit request to inspect both in order still has a one-frame cap.
  // Keep the first there only. A bare pair or an unresolved pronoun gets notes.
  final askBoth = RegExp(r'(?:再看|重新看|回看|复看|仔细看|帮我看)(?:看)?\s*(?:《[^》]+》)?\s*⏱\s*(?:和|及|、)\s*⏱(?:的?(?:屏幕|画面|镜头))?[啊吧呀。！!\s]*$');
  return askBoth.hasMatch(maskVideoPositions(text)) ? positions.first : null;
}

({int? positionMs, int? reviewAt, List<int> positionsMs}) videoReviewTimes(
    String text, {String? hint}) {
  final positions = videoPositionsMs(text);
  return (positionMs: positions.firstOrNull, positionsMs: positions,
      reviewAt: _oneReview(text, positions, hint));
}

bool requestsVideoReview(String text) =>
    videoReviewTimes(text).reviewAt != null;

bool _hasReviewIntent(String text) {
  if (_excludedVideoTime.hasMatch(text) ||
      _declined.hasMatch(text)) return false;
  final ask = RegExp(
    r'(?:^|请|你|帮我)看\s*(?:第|[\d零〇一二两三四五六七八九十百千]+\s*[:：分秒])|再看|重看|复看|回看|仔细看|重新看|看一眼|帮我看|帮忙看|你看[看下]|看看|核对|核实|确认一下|请看|(?:能|有没)看[得到见出]|你看[到见清出].{0,15}[吗么没？?]|能否看|有没有看|是不是.{0,9}(?:漏|没看)',
  ).hasMatch(text);
  final question = RegExp(
    r'画面.{0,12}(?:呢|吗|什么|谁|哪|怎样)|(?:那里|那儿|那一[帧秒幕]).{0,12}(?:什么|谁|哪|怎样|呢)|(?:谁|什么).{0,10}(?:出现|画面)',
  ).hasMatch(text);
  final timestampOnly = RegExp(
    r'^\s*(?:时间(?:点)?[是为]?\s*)?(?:第\s*)?[\d零〇一二两三四五六七八九十百千分秒钟:：.．\s]+(?:呢|那里呢|那儿呢)?[？?。！!]*$',
  ).hasMatch(text);
  final correction = _videoCorrection.allMatches(text).lastOrNull;
  final correctedPosition = correction != null &&
      _timeToken.matchAsPrefix(text.substring(correction.end).trimLeft()) != null;
  return correctedPosition || ask || question || timestampOnly;
}
