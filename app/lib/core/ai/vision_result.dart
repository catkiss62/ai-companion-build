import 'dart:convert';

/// Messages are safe to display. Never include raw replies or model text.
class VisionIssue extends FormatException {
  const VisionIssue(this.kind, String text) : super(text);
  final String kind;
  static const length = VisionIssue('length', '识别结果达到输出上限，内容未完整返回');
  static const filtered = VisionIssue('filtered', '服务未提供完整的识别内容');
  static const malformed = VisionIssue('json', '识别结果格式不完整，请重试');
  static const fields = VisionIssue('fields', '识别结果缺少必要字段，请重试');
  static const envelope = VisionIssue('envelope', '识图服务返回的数据无法解析');
  static const stopped = VisionIssue('stopped', '识图服务未正常结束输出');
}

abstract final class VisionResult {
  static String finish(Map root) {
    final list = root['choices'];
    if (list is! List || list.isEmpty || list.first is! Map) return 'missing';
    final value = (list.first as Map)['finish_reason'];
    if (value == null || value == '') return 'missing';
    return const {'length','stop','content_filter','tool_calls'}.contains(value)
        ? value as String : 'other';
  }

  static void check(Map root, String task) {
    if (root['error'] != null) throw VisionIssue.envelope;
    final choices = root['choices'];
    if (choices is! List || choices.isEmpty || choices.first is! Map) {
      throw VisionIssue.envelope;
    }
    final reason = finish(root);
    if (reason == 'length') throw VisionIssue.length;
    if (reason == 'content_filter') throw VisionIssue.filtered;
    if (reason != 'stop' && reason != 'missing') throw VisionIssue.stopped;
    final message = (choices.first as Map)['message'];
    if (message is! Map || message['content'] is! String) throw VisionIssue.fields;
    var content = (message['content'] as String).trim();
    if (content.startsWith('```')) {
      content = content.replaceFirst(RegExp(r'^```(?:json)?\s*'), '').replaceFirst(RegExp(r'\s*```$'), '');
    }
    final Object? parsed;
    try { parsed = jsonDecode(content); } on FormatException { throw VisionIssue.malformed; }
    if (parsed is! Map || parsed['summary'] is! String ||
        (parsed['summary'] as String).trim().isEmpty) throw VisionIssue.fields;
    if (task == 'videoReview' && parsed['recognized'] is! bool) throw VisionIssue.fields;
    if (task.startsWith('lens') && (parsed['reply'] is! String ||
        task != 'lensTravel' && (parsed['reply'] as String).trim().isEmpty)) {
      throw VisionIssue.fields;
    }
  }
}
