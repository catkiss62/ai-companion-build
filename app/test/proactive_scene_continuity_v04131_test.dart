import 'package:ai_companion_localfirst/core/desire/proactive_scene_continuity_policy.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:flutter_test/flutter_test.dart';

ChatMessage message({
  required String id,
  required String role,
  required String content,
  required DateTime at,
  bool proactive = false,
}) =>
    ChatMessage(
      id: id,
      role: role,
      content: content,
      createdAt: at,
      isProactive: proactive,
    );

void main() {
  final now = DateTime(2026, 9, 4, 0, 40);

  for (final (user, reply, closure) in [
    ('明天见客户，今天得做什么？', '「明天见客户前先整理好报价单。」', false),
    ('我明天见导师', '明天见导师记得带论文。', false),
    ('我明天拜访客户', '先把报价准备好。', false),
    ('“晚安”', '「他说的是“晚安”。」', false),
    ('你不是才说晚安？', '「说了晚安就不能聊天了吗？」', false),
    ('我先睡了', '（她翻了翻晚安故事）\n「先等一下。」', false),
    ('晚安。还有一件事。', '「晚安。你接着讲。」', false),
    ('好，明天见。', '「嗯，明天见！」', true),
    ('我先睡了，晚安～', '「晚安。」\n（把灯关了）', true),
  ]) {
    test('R29.7.16 distinguish the spoken farewell from its mention: $user', () {
      for (final age in [9, 10, 45, 90, 91]) {
        final at = now.subtract(Duration(minutes: age));
        final result = ProactiveSceneContinuityPolicy.evaluate(now: now, recent: [
          message(id: 'u', role: 'user', content: user, at: at.subtract(const Duration(seconds: 2))),
          message(id: 'a', role: 'assistant', content: reply, at: at),
        ]);
        expect(result.hold, age < 10 || (closure && age <= 90), reason: 'minute $age');
        if (age < 10) expect(result.reason, 'recent_active_conversation');
      }
    });
  }

  test('mutual goodnight holds unrelated proactive curiosity for 90 minutes', () {
    final result = ProactiveSceneContinuityPolicy.evaluate(
      now: now,
      recent: [
        message(
          id: 'u1',
          role: 'user',
          content: '你也困了，那去睡吧，我现在也去睡，晚安。',
          at: now.subtract(const Duration(minutes: 12)),
        ),
        message(
          id: 'a1',
          role: 'assistant',
          content: '「嗯，晚安。我要睡了。」',
          at: now.subtract(const Duration(minutes: 11)),
        ),
      ],
    );

    expect(result.hold, isTrue);
    expect(result.reason, 'recent_mutual_rest_closure');
  });

  test('rest closure expires so fresh topics are not permanently suppressed', () {
    final result = ProactiveSceneContinuityPolicy.evaluate(
      now: now,
      recent: [
        message(
          id: 'u1',
          role: 'user',
          content: '先睡了，晚安。',
          at: now.subtract(const Duration(hours: 3)),
        ),
        message(
          id: 'a1',
          role: 'assistant',
          content: '「晚安。」',
          at: now.subtract(const Duration(hours: 3)),
        ),
      ],
    );

    expect(result.hold, isFalse);
    expect(result.reason, 'rest_closure_expired');
  });

  test(
      'a later real user turn clears the closed rest scene and starts the sliding ten minute quiet window',
      () {
    final result = ProactiveSceneContinuityPolicy.evaluate(
      now: now,
      recent: [
        message(
          id: 'u1',
          role: 'user',
          content: '晚安。',
          at: now.subtract(const Duration(minutes: 20)),
        ),
        message(
          id: 'a1',
          role: 'assistant',
          content: '「晚安，我也睡了。」',
          at: now.subtract(const Duration(minutes: 19)),
        ),
        message(
          id: 'u2',
          role: 'user',
          content: '等等，我忽然想起一件事。',
          at: now.subtract(const Duration(minutes: 2)),
        ),
      ],
    );

    expect(result.hold, isTrue);
    expect(result.reason, 'recent_active_conversation');
  });

  test('ordinary conversation releases after ten quiet minutes', () {
    final result = ProactiveSceneContinuityPolicy.evaluate(
      now: now,
      recent: [
        message(
          id: 'u1',
          role: 'user',
          content: '刚才那局挺有意思。',
          at: now.subtract(const Duration(minutes: 12)),
        ),
        message(
          id: 'a1',
          role: 'assistant',
          content: '「下次还要赢回来。」',
          at: now.subtract(const Duration(minutes: 11)),
        ),
      ],
    );

    expect(result.hold, isFalse);
    expect(result.reason, 'latest_pair_not_mutual_rest_closure');
  });
}
