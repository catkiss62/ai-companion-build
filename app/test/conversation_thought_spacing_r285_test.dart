import 'package:flutter_test/flutter_test.dart';

import '../lib/core/desire/conversation_thought_spacing.dart';
import '../lib/core/memory/turn_recall_trace.dart';
import '../lib/core/models/chat_message.dart';
import '../lib/core/models/thought.dart';
import '../lib/core/models/world_book_turn_context.dart';

void main() {
  final now = DateTime(2026, 11, 15, 21);
  final woke = now.subtract(const Duration(hours: 1));
  final born = now.subtract(const Duration(days: 3));
  const text = '前几天说过的蓝色风筝还没拿到，想问问什么时候有空。';
  CompanionThought old({
    String id = 'old',
    String source = 'conversation_turn:a0',
    DateTime? fed,
    bool resurfaced = true,
  }) => CompanionThought(
    id: id, text: text, driveKey: 'attachment', kind: 'flit', strength: .3,
    source: source, bornAt: born, lastFedAt: fed ?? born, updatedAt: now,
    lastResurfacedAt: resurfaced ? woke : null,
    resurfacedCount: resurfaced ? 1 : 0, topicKey: 'gift.kite',
  );

  ChatMessage reply(String id, {int minutes = 5, int revision = 0,
      bool proactive = false, bool roleplay = false}) => ChatMessage(
    id: id, role: 'assistant', content: '到家再聊。',
    createdAt: now.subtract(Duration(minutes: minutes)),
    isProactive: proactive, sourceRevision: revision,
    worldBookContextJson: roleplay
        ? const WorldBookTurnContext(roleplaySessionId: 'test').encode() : '',
  );
  Map<String, Object?> trace({String id = 'old', bool submitted = true,
      String turn = 'u1', int minutes = 5}) {
    final log = TurnRecallTrace();
    log.section('selected_thought', text, {'thought_id': id});
    return {
      'turn': turn, 'reply': 'a1', 'revision': 0,
      'committed_at_ms': now.subtract(Duration(minutes: minutes)).millisecondsSinceEpoch,
      ...log.snapshot([{'role': 'system', 'content': submitted ? text : 'other'}], 'second'),
    };
  }
  Future<List<CompanionThought>> apply({
    List<CompanionThought>? thoughts,
    List<ChatMessage>? recent,
    List<dynamic>? records,
    Future<List<dynamic>> Function()? reader,
    String query = '下班啦',
  }) => ConversationThoughtSpacing.forTurn(
    thoughts: thoughts ?? [old()],
    recent: recent ?? [reply('a1')],
    user: ChatMessage(id: 'u2', role: 'user', content: query, createdAt: now),
    readTraces: reader ?? () async => records ?? [trace()],
  );

  test('an unspoken resurfaced suggestion rests for three ordinary replies', () async {
    final thoughts = [old(), old(id: 'separate')];
    final recent = [reply('a1')];
    for (var i = 0; i < 3; i++) {
      final kept = await apply(thoughts: thoughts, recent: recent);
      expect(kept.map((t) => t.id), ['separate']);
      recent.add(reply('next$i', minutes: 4 - i));
    }
    expect(await apply(thoughts: thoughts, recent: recent), same(thoughts));
    expect(thoughts.first.lifecycleState, 'active');
    expect(thoughts.first.actionCount, 0);
  });

  test('explicit user interest and separate evidence still allow selection', () async {
    expect(await apply(query: '蓝色风筝买了吗'), hasLength(1));
    expect(await apply(records: [trace(minutes: 66)]), hasLength(1));
    expect(await apply(recent: [reply('a1', minutes: 190)]), hasLength(1));
    var reads = 0;
    final safe = [
      old(fed: now), old(resurfaced: false), old(source: 'memory:item'),
      old(source: 'mcp/cedar_game:test'), old(source: 'public_web_candidate:page'),
    ];
    expect(await apply(thoughts: safe, reader: () async {
      reads++;
      return [trace()];
    }), same(safe));
    expect(reads, 0);
  });

  test('discarded, replaced, same-turn or missing material cannot suppress a thought', () async {
    expect(await apply(records: [trace(submitted: false)]), hasLength(1));
    expect(await apply(records: [trace(turn: 'u2')]), hasLength(1));
    expect(await apply(records: [trace(turn: '')]), hasLength(1));
    expect(await apply(recent: [reply('a2')]), hasLength(1));
    expect(await apply(recent: [reply('a1', revision: 1)]), hasLength(1));
    expect(await apply(recent: [reply('a1', roleplay: true)]), hasLength(1));
    expect(await apply(recent: [reply('a1', proactive: true)]), hasLength(1));
    expect(await apply(records: [null, {'request_sections': 'invalid'}]), hasLength(1));
    expect(await apply(reader: () async => throw StateError('missing')), hasLength(1));
  });
}
