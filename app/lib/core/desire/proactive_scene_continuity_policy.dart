import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../database/post_turn_reextract.dart';
import '../models/chat_message.dart';
import '../models/chat_segment.dart';

class ProactiveSceneContinuityDecision {
  const ProactiveSceneContinuityDecision({
    required this.hold,
    required this.reason,
    this.closedAt,
  });

  final bool hold;
  final String reason;
  final DateTime? closedAt;
}

/// A small, time-bounded scene guard for proactive contact.
///
/// Fresh-topic proactive lanes intentionally do not reuse old dialogue as
/// writing material. They must still respect a just-completed real-world
/// scene, though: after both sides say goodnight, an unrelated curiosity
/// Thought must not immediately behave as if nobody went to sleep.
class ProactiveSceneContinuityPolicy {
  const ProactiveSceneContinuityPolicy._();

  static const restClosureHold = Duration(minutes: 90);
  static const activeConversationHold = Duration(minutes: 10);

  static final RegExp _restClosure = RegExp(
    r'(晚安|明天见|我(?:先|要|去)?睡(?:了|觉)?|去睡吧|先睡(?:了|吧)?|早点睡|休息吧|先休息)',
  );

  static String _spoken(ChatMessage assistant) => assistant.displaySegments
      .where((part) => part.kind == ChatSegmentKind.dialogue)
      .map((part) => part.text).join('\n').trim();

  // This cue can request one field from an already scheduled extraction.
  // It cannot by itself start a 90-minute hold.
  static bool shouldReview(ChatMessage user, ChatMessage assistant) =>
      user.isUser && assistant.isAssistant && !assistant.isProactive &&
      user.content.trim().isNotEmpty && _spoken(assistant).isNotEmpty &&
      (_restClosure.hasMatch(user.content) || _restClosure.hasMatch(_spoken(assistant)));

  // Without a current interpretation, require a direct sign-off on each
  // side. Match final speech, not an object after 见, an action or a quote.
  static final _signOff = RegExp(
    r'(?:^|[，,。!！；;…~～\s])(?:那|嗯|好)?(?:我|你)?(?:也|现在)?'
    r'(?:晚安|明天见|(?:先|要|去)?睡(?:觉)?(?:了|吧)|早点睡|休息吧|先休息了?)'
    r'[啦呀啊哦喽噢哈呢吧]*[。.!！~～…\s\p{So}\p{M}]*$',
    unicode: true,
  );

  static Future<ProactiveSceneContinuityDecision> evaluateRecent({
    required DatabaseExecutor sql,
    required List<ChatMessage> recent,
    required DateTime now,
  }) async {
    final local = evaluate(recent: recent, now: now);
    if (local.reason == 'recent_active_conversation') return local;
    final pair = recent.reversed.where((m) => !m.isProactive).take(2).toList();
    if (pair.length != 2 || !shouldReview(pair.last, pair.first)) return local;
    final user = pair.last, assistant = pair.first;
    final age = now.difference(assistant.createdAt);
    if (age.isNegative || age > restClosureHold) return local;
    final rows = await sql.query('post_turn_jobs', columns: ['result_json'],
        where: "assistant_message_id = ? AND user_message_id = ? AND status = 'done'",
        whereArgs: [assistant.id, user.id], limit: 1);
    if (rows.isEmpty) return local;
    try {
      final result = jsonDecode(rows.single['result_json'] as String);
      if (result is! Map || !const {'rest', 'open'}.contains(result['scene_closure'])) return local;
      if (!await PostTurnReextract.currentPair(sql, result[PostTurnReextract.sourcesKey],
          user.id, assistant.id)) return local;
      final hold = result['scene_closure'] == 'rest';
      return ProactiveSceneContinuityDecision(hold: hold,
          reason: hold ? 'reviewed_mutual_rest_closure' : 'reviewed_scene_open',
          closedAt: hold ? assistant.createdAt : null);
    } on FormatException {
      return local;
    }
  }

  static ProactiveSceneContinuityDecision evaluate({
    required List<ChatMessage> recent,
    required DateTime now,
  }) {
    final ordinary = recent
        .where((message) => !message.isProactive)
        .toList(growable: false);
    if (ordinary.isNotEmpty) {
      final latest = ordinary.last;
      final age = now.difference(latest.createdAt);
      if (!age.isNegative && age < activeConversationHold) {
        return ProactiveSceneContinuityDecision(
          hold: true,
          reason: 'recent_active_conversation',
          closedAt: latest.createdAt,
        );
      }
    }
    if (ordinary.length < 2) {
      return const ProactiveSceneContinuityDecision(
        hold: false,
        reason: 'no_recent_mutual_rest_closure',
      );
    }

    final assistant = ordinary.last;
    final user = ordinary[ordinary.length - 2];
    if (!user.isUser || !assistant.isAssistant) {
      return const ProactiveSceneContinuityDecision(
        hold: false,
        reason: 'latest_scene_not_user_assistant_pair',
      );
    }
    if (!_signOff.hasMatch(user.content.trim()) ||
        !_signOff.hasMatch(_spoken(assistant))) {
      return const ProactiveSceneContinuityDecision(
        hold: false,
        reason: 'latest_pair_not_mutual_rest_closure',
      );
    }

    final age = now.difference(assistant.createdAt);
    if (age.isNegative || age > restClosureHold) {
      return ProactiveSceneContinuityDecision(
        hold: false,
        reason: 'rest_closure_expired',
        closedAt: assistant.createdAt,
      );
    }
    return ProactiveSceneContinuityDecision(
      hold: true,
      reason: 'recent_mutual_rest_closure',
      closedAt: assistant.createdAt,
    );
  }
}
