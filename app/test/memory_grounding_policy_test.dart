import 'package:ai_companion_localfirst/core/memory/memory_grounding_policy.dart';
import 'package:ai_companion_localfirst/core/models/memory_item.dart';
import 'package:flutter_test/flutter_test.dart';

MemoryItem _memory({
  String content = '用户正在调整 AI 的 Live2D 模型的呆毛动画',
  String kind = 'user_profile',
  String semanticType = 'current_fact',
  String subjectKey = '',
  String actorKey = 'unknown',
  String relationKey = '',
  String objectKey = '',
  String ownerKey = 'unknown',
  String temporalScope = 'unknown',
  DateTime? observedAt,
  bool evidenceTimeKnown = false,
  String factState = 'unknown',
  String status = 'active',
  String supersessionReason = '',
}) {
  final time = observedAt ?? DateTime.utc(2026, 8, 31, 2);
  return MemoryItem(
    id: 'memory-1',
    kind: kind,
    content: content,
    importance: 0.8,
    createdAt: time,
    updatedAt: time,
    lastEvidenceAt: time,
    evidenceTimeKnown: evidenceTimeKnown,
    semanticType: semanticType,
    factState: factState,
    status: status,
    supersessionReason: supersessionReason,
    subjectKey: subjectKey,
    actorKey: actorKey,
    relationKey: relationKey,
    objectKey: objectKey,
    ownerKey: ownerKey,
    temporalScope: temporalScope,
  );
}

void main() {
  test('R29.7.15 inferred self-expression stays contextual', () {
    final observation = _memory(kind: 'ai_self', subjectKey: 'self.expression.tone',
        content: '上次说得很简短', semanticType: 'inference', factState: 'stable');
    final line = MemoryGroundingPolicy.formatForPrompt(observation);
    expect(line, contains('fact_state=unconfirmed'));
    expect(line, contains('不要求本轮重演'));
    expect(MemoryGroundingPolicy.recalledThoughtText(observation), contains('不要求本轮采用'));
  });

  test('R29.7.15 evidence dates do not confirm a guessed preference', () {
    final now = DateTime(2026, 12, 31, 15);
    final source = DateTime(2026, 12, 30, 14);
    for (final scope in ['unknown', 'stable', 'ongoing']) {
      final guess = _memory(content: '用户可能喜欢香菜', kind: 'preference',
        semanticType: 'inference', temporalScope: scope, factState: 'stable',
        observedAt: source, evidenceTimeKnown: true);
      final text = MemoryGroundingPolicy.formatForPrompt(guess, now: now);
      expect(text, contains('fact_state=unconfirmed'));
      expect(text, contains('temporal=inference; last_evidence=2026-12-30 14:00'));
      expect(text, isNot(contains('stable_fact')));
      expect(text, isNot(contains('last_confirmed')));
      expect(MemoryGroundingPolicy.recalledThoughtText(guess), contains('未证实的推断'));
    }
    final fact = _memory(content: '用户喜欢香菜', kind: 'preference',
        observedAt: source, evidenceTimeKnown: true);
    expect(MemoryGroundingPolicy.formatForPrompt(fact, now: now),
        contains('stable_fact; last_confirmed=2026-12-30 14:00'));
    final old = _memory(content: '用户以前喜欢香菜', kind: 'preference',
        status: 'superseded', supersessionReason: 'change', observedAt: source,
        evidenceTimeKnown: true);
    final history = MemoryGroundingPolicy.formatForPrompt(old, now: now);
    expect(history, contains('superseded=change'));
    expect(history, isNot(contains('stable_fact')));
    expect(history, isNot(contains('last_confirmed')));
  });

  test('legacy ongoing memory becomes last-known state instead of now', () {
    final rendered = MemoryGroundingPolicy.formatForPrompt(
      _memory(),
      now: DateTime.utc(2026, 9, 4, 17),
    );

    expect(rendered, contains('actor=user'));
    expect(rendered, contains('owner=ai'));
    expect(rendered, contains('temporal=last_known_ongoing'));
    expect(rendered, contains('source_time_unknown'));
    expect(rendered, isNot(contains('age_days=4')));
    expect(rendered, contains('current_status=unknown'));
    expect(rendered, contains('禁止改写成“现在/刚才仍在做”'));
    expect(rendered, contains('AI 的 Live2D 模型的呆毛'));
  });

  test('structured entity binding keeps actor object and owner together', () {
    final rendered = MemoryGroundingPolicy.formatForPrompt(
      _memory(
        actorKey: 'user',
        relationKey: 'develops',
        objectKey: 'ai.live2d_model.ahoge',
        ownerKey: 'ai',
        temporalScope: 'ongoing',
      ),
      now: DateTime.utc(2026, 9, 4, 17),
    );

    expect(rendered, contains('actor=user'));
    expect(rendered, contains('relation=develops'));
    expect(rendered, contains('object=ai.live2d_model.ahoge'));
    expect(rendered, contains('owner=ai'));
  });

  test('recalled thought preserves original evidence time', () {
    final rendered = MemoryGroundingPolicy.recalledThoughtText(
      _memory(temporalScope: 'ongoing', evidenceTimeKnown: true),
      now: DateTime.utc(2026, 9, 4, 17),
    );

    expect(rendered, contains('2026-08-31'));
    expect(rendered, contains('当前是否仍在继续未知'));
    expect(rendered, isNot(contains('刚才')));
  });

  test('verified event time retains age without claiming current activity', () {
    final rendered = MemoryGroundingPolicy.formatForPrompt(
      _memory(evidenceTimeKnown: true), now: DateTime.utc(2026, 9, 4, 17));
    expect(rendered, contains('age_days=4'));
    expect(rendered, contains('current_status=unknown'));
  });

  test('unresolved thread does not prove that old progress is current', () {
    final note = MemoryGroundingPolicy.threadTemporalNote(
      DateTime.utc(2026, 8, 31, 2),
      now: DateTime.utc(2026, 9, 4, 17),
    );

    expect(note, contains('unresolved_only=true'));
    expect(note, contains('age_days=4'));
    expect(note, contains('不证明'));
  });
}
