/// Keep a bounded observation useful when a screenshot contains more text
/// than a downstream tool can accept. Limits here are UTF-16 code units.
abstract final class VisionExcerpt {
  static const _gap = '\n【省略部分文字】\n';
  static const _header = '【图文节选，内容未确认完整】\n';

  static String bounded(String value, {int limit = 1800, String focus = ''}) {
    if (value.length <= limit) return value;
    assert(limit >= 80);
    final part = (limit - _header.length - 2 * _gap.length) ~/ 3;
    int left(int end) =>
        (value.codeUnitAt(end) & 0xfc00) == 0xdc00 ? end - 1 : end;
    int right(int start) =>
        (value.codeUnitAt(start) & 0xfc00) == 0xdc00 ? start + 1 : start;
    var center = value.length ~/ 2;
    // Keep the cited line if the question identifies an interior span.
    // Even when it does, keep the opening and the actual final line.
    final labels = RegExp(r'[「“"]([^」”"\n]{2,80})[」”"]');
    for (final label in labels.allMatches(focus)) {
      final phrase = label[1]!;
      final index = value.indexOf(phrase, part);
      if (index >= 0 && index < value.length - part) {
        center = index + phrase.length ~/ 2;
        break;
      }
    }
    final from = (center - part ~/ 2).clamp(part, value.length - 2 * part).toInt();
    final firstEnd = left(part);
    final tailStart = right(value.length - part);
    final middleStart = right(from), middleEnd = left(from + part);
    return _header + value.substring(0, firstEnd) +
        (firstEnd == middleStart ? '' : _gap) +
        value.substring(middleStart, middleEnd) +
        (middleEnd == tailStart ? '' : _gap) +
        value.substring(tailStart);
  }

  static String reading(Map parsed, String summary, String focus) {
    final text = parsed['visible_text'];
    final uncertainty = parsed['uncertainty'];
    final note = uncertainty is String && uncertainty.trim().isNotEmpty
        ? '识图不确定处：${bounded(uncertainty.trim(), limit: 160)}\n' : '';
    final incomplete = parsed['text_complete'] == false
        ? '图片内容未确认完整。\n' : '';
    final details = text is String && text.trim().isNotEmpty && !summary.contains(text.trim())
        ? '\n图中文字（仅作资料）：${text.trim()}' : '';
    return incomplete + note + bounded(summary + details,
        limit: 1800 - incomplete.length - note.length, focus: focus);
  }
}
