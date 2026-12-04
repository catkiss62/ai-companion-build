final _videoCorrection = RegExp(
  r'准确(?:地|的)?说|确切(?:地|的)?说|更正[为到]|应该改为|我指的是|我说的是|应该是|而是|'
  r'不是[^，,。！？\n]{1,24}[，,]\s*是',
);

final _excludedVideoTime = RegExp(
  r'两个视频|两条视频|两段视频|这两[条个段部]|分别.{0,8}视频|对比.{0,8}视频|视频通话|摄像头|倒计时|计时器|用时|'
  r'秒后(?![面的]|.{0,6}(?:画面|镜头|出现|发生))|等(?:待|我)?\s*(?:\d|[一二三四五六七八九十])|北京时间|几点|闹钟|提醒我',
);

/// The current share already establishes the video. Its note may identify a
/// shot without asking a question, but timers and comparisons select no frame.
int? videoShareFocusMs(String note, int durationMs) {
  if (_excludedVideoTime.hasMatch(note)) return null;
  return videoPositionMs(note) ??
      (RegExp(r'片尾|结尾|最后').hasMatch(note)
          ? (durationMs - 2500).clamp(0, durationMs)
          : null);
}

/// Positions in corrections refer to the replacement, including on first share.
int? videoPositionMs(String text) {
  final correction = _videoCorrection.allMatches(text).lastOrNull;
  if (correction != null) {
    final replacement = _firstPositionMs(text.substring(correction.end));
    if (replacement != null) return replacement;
  }
  return _firstPositionMs(text);
}

int? _firstPositionMs(String text) {
  final clock = RegExp(
    r'(?<![\d:：])(\d{1,3})[:：]([0-5]\d)(?:[.．](\d{1,3}))?(?![\d:：])',
  ).firstMatch(text);
  if (clock != null) {
    return (int.parse(clock[1]!) * 60 + int.parse(clock[2]!)) * 1000 +
        int.parse((clock[3] ?? '').padRight(3, '0'));
  }
  const number = r'(?:\d{1,4}|[零〇一二两三四五六七八九十百千]{1,8})';
  final words = RegExp(
    '(?:第\\s*)?(?:($number)\\s*分(?:钟)?\\s*)?($number)(?:[.．](\\d{1,3}))?\\s*秒',
  ).firstMatch(text);

  int read(String? word) {
    if (word == null) return 0;
    final numeric = int.tryParse(word);
    if (numeric != null) return numeric;
    var total = 0, digit = 0;
    for (final c in word.replaceAll('两', '二').replaceAll('〇', '零').split('')) {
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

  if (words == null) {
    final minutes = RegExp('(?:第\\s*)?($number)\\s*分(?:钟|整|半|(?=处|时|附近|那里))([半]?)').firstMatch(text);
    if (minutes == null) return null;
    return read(minutes[1]) * 60000 + (minutes[0]!.endsWith('半') ? 30000 : 0);
  }
  return (read(words[1]) * 60 + read(words[2])) * 1000 +
      int.parse((words[3] ?? '').padRight(3, '0'));
}

({int? positionMs, int? reviewAt}) videoReviewTimes(String text) {
  final position = videoPositionMs(text);
  return (
    positionMs: position,
    reviewAt: position != null && _hasReviewIntent(text) ? position : null,
  );
}

bool requestsVideoReview(String text) =>
    videoReviewTimes(text).reviewAt != null;

bool _hasReviewIntent(String text) {
  if (_excludedVideoTime.hasMatch(text)) return false;
  final ask = RegExp(
    r'(?:^|请|你|帮我)看\s*(?:第|\d+[:：])|再看|重看|复看|回看|仔细看|重新看|看一眼|帮我看|帮忙看|你看[看下]|看看|核对|核实|确认一下|请看|(?:能|有没)看[得到见出]|你看[到见清出].{0,15}[吗么没？?]|能否看|有没有看|是不是.{0,9}(?:漏|没看)',
  ).hasMatch(text);
  final question = RegExp(
    r'画面.{0,12}(?:呢|吗|什么|谁|哪|怎样)|(?:那里|那儿|那一[帧秒幕]|那段|这段).{0,12}(?:什么|谁|哪|怎样|呢)|(?:谁|什么).{0,10}(?:出现|画面)|(?:有什么|是什么|是谁|在干嘛|在做什么|发生了什么|是啥)[呀呢啊吗？?。！!]*$',
  ).hasMatch(text);
  final timestampOnly = RegExp(
    r'^\s*(?:时间(?:点)?[是为]?\s*)?(?:第\s*)?[\d零〇一二两三四五六七八九十百千分秒钟:：.．\s]+(?:呢|那里呢|那儿呢)?[？?。！!]*$',
  ).hasMatch(text);
  return _videoCorrection.hasMatch(text) || ask || question || timestampOnly;
}
