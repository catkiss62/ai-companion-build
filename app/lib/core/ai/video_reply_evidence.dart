import 'dart:convert';

class VideoReplyEvidence {
  static final _tag = RegExp(
    r'<video_discussed>([^<>]{1,500})</video_discussed>',
    caseSensitive: false,
  );
  static final _open = RegExp(r'</?video_discussed\b', caseSensitive: false);

  static String visible(String raw) {
    var value = raw.replaceAll(_tag, '');
    final start = _open.firstMatch(value);
    if (start != null) value = value.substring(0, start.start);
    final tail = value.lastIndexOf('<');
    if (tail >= 0 &&
        [
          '<video_discussed>',
          '</video_discussed>',
        ].any((tag) => tag.startsWith(value.substring(tail).toLowerCase()))) {
      value = value.substring(0, tail);
    }
    return value;
  }

  static bool delivered(String raw, String context, {String? visibleReply, String? expectedId}) {
    final tags = _tag.allMatches(raw).toList();
    final start = context.indexOf('\n{');
    if (tags.length != 1 || start < 0 || visible(raw).trim().isEmpty)
      return false;
    try {
      final source = jsonDecode(context.substring(start + 1)) as Map;
      final proof = jsonDecode(tags.single.group(1)!) as Map;
      final quote = proof['quote'];
      final response = proof['reply_quote'];
      final body = visibleReply ?? visible(raw);
      if (response is! String ||
          response.trim().isEmpty ||
          response.length > 300 ||
          !body.contains(response.trim()))
        return false;
      if ((expectedId != null && proof['id'] != expectedId) ||
          proof['id'] != source['video_id'] ||
          proof['id'] is! String ||
          quote is! String ||
          quote.trim().isEmpty ||
          quote.length > 200)
        return false;
      // A page can prove only what was actually returned for that minute.
      // Never use the prompt, title, or the rest of the stored transcript.
      if (source.containsKey('minute')) {
        final minute = source['minute'], count = source['时段总数'];
        final page = source['时段资料'];
        return minute is int && count is int && minute >= 0 && minute < count &&
            (!proof.containsKey('minute') || proof['minute'] == minute) &&
            page is String && page.contains(quote);
      }
      return [
        source['阅读摘要'],
        ...(source['相关时段'] as List? ?? []),
      ].whereType<String>().any((line) => line.contains(quote));
    } on FormatException {
      return false;
    } on TypeError {
      return false;
    }
  }
}
