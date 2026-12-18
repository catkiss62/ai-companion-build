import '../models/unfinished_thread.dart';
import 'memory_retrieval_policy.dart';

/// Only the unfinished-topic prompt lane. Do not rewrite the actual turn,
/// media evidence, memory search, or agent input.
class UnfinishedThreadPolicy {
  static final _attachment = RegExp(
    r'^\s*\[用户发送了(?:一张|一个|一段)?(?:表情包|图片|照片|视频|贴图|语音)[^\n]*\]\s*(?:附言[：:]\s*)?',
    multiLine: true,
  );
  static const _generic = {
    '用户', '发送', '表情', '图片', '附言', '一张', '一起', '下次', '这次',
    '以后', '之前', '一下', '记得', '继续', '还有', '到时', '再说',
    'user', 'assistant', 'project', 'game', 'shared', 'activity',
  };

  static String queryText(String raw) =>
      raw.replaceAll(_attachment, '').trim();

  static bool matches(Set<String> query, UnfinishedThread t) {
    if (query.isEmpty) return false;
    final title = MemoryRetrievalPolicy.tokensFor('${t.title} ${t.topicKey}');
    final detail = MemoryRetrievalPolicy.tokensFor(t.detail);
    final common = query.where((word) =>
        !_generic.contains(word) && (title.contains(word) || detail.contains(word)));
    // A specific name or object in the title can stand alone. In supporting
    // prose require corroboration, not a single incidental pair of characters.
    return common.any(title.contains) || common.length >= 2 ||
        (query.length == 1 && common.isNotEmpty);
  }

  static String identity(UnfinishedThread t) {
    final key = t.topicKey.trim().toLowerCase();
    final title = t.title.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
    return key.isEmpty || title.isEmpty ? 'id:${t.id}' : '$key\u0000$title';
  }

  // A suggestion to wander about the island is not a commitment to report.
  // Keep explicit follow-ups, named errands, and time-bound plans.
  static bool ambientIsland(String topic, String title, String detail,
      {String userText = ''}) {
    if (!RegExp(r'鱼缸岛|鲸鱼岛|fish_tank_island|fishbowl').hasMatch('$topic $title')) {
      return false;
    }
    if (!RegExp(r'多走走|多逛逛|到处走走|随便逛|随便走|熟悉岛|探索全岛').hasMatch(title)) {
      return false;
    }
    return !RegExp(r'提醒|汇报|告诉我|告诉他|给我看|发给|帮我|约好|约了|见面|碰面|交付|委托|订单|打卡|拍照|明天|后天|今晚|下周|周[一二三四五六日末]|\d+[:：点时日号]|[一二三四五六七八九十]+点')
        .hasMatch('$title $detail $userText');
  }
}
