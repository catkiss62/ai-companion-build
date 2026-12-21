import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/derived_source_store.dart';
import 'package:ai_companion_localfirst/core/database/turn_context_source.dart';
import 'package:ai_companion_localfirst/core/memory/memory_grounding_policy.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/desire_state.dart';
import 'package:ai_companion_localfirst/core/models/self_experience.dart';
import 'package:ai_companion_localfirst/core/relationship/relationship_presentation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late Database sql;
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    sql = await db.database;
  });
  tearDown(() => db.closeForTesting());

  final now = DateTime.now();
  final user = ChatMessage(id: 'u', role: 'user', content: '周六我要去看花', createdAt: now);
  final reply = ChatMessage(id: 'a', role: 'assistant', content: '我选红门',
      createdAt: now.add(const Duration(seconds: 1)));

  Future<String> complete() async {
    final pending = await db.createGenerationTurn(user: user, assistantMessageId: 'a',
        model: 'deepseek-v4-flash', reasoningEffort: 'high');
    final run = (await db.claimGenerationJob(pending.id))!;
    expect(await db.completeGenerationJobIfCurrent(jobId: run.id,
        runToken: run.runToken, assistant: reply), isTrue);
    return run.id;
  }

  Future<void> captureCard() async {
    final care = RelationshipPresentation.currentCares(
        await db.currentThoughtsForPresentation()).single;
    final stamp = now.millisecondsSinceEpoch;
    await sql.insert('daily_continuity', {
      'id': 'd', 'local_day': '2026-01-01',
      'window_start': stamp - 86400000, 'window_end': stamp,
      'created_at': stamp, 'updated_at': stamp, 'finalized_at': stamp,
      'cares_json': jsonEncode([{
        'id': care.id, 'label': care.label, 'topic_key': care.topicKey,
        'text': care.text, 'updated_at': care.updatedAt.millisecondsSinceEpoch,
      }]),
    });
    expect((await db.latestDailyContinuity()).single.cares, hasLength(1));
  }

  Future<bool> thought(TurnContextSource source) =>
      db.applyPostTurnThoughtEvidenceAtomic(
          sourceMessageId: 'a', evidenceKey: 'same topic', text: '我选红门',
          drive: DriveKey.curiosity, incomingStrength: .5, evidenceSource: source);

  test('replacement retires joint projections and user withdrawal retires user-only plans', () async {
    final jobId = await complete();
    await db.upsertThought(id:'legacy', drive:DriveKey.curiosity, kind:'flit',
        text:'已绑定旧回复的想法', source:'conversation_turn:a', strength:.3);
    expect((await db.activeThoughts()).single.id, 'legacy');
    await sql.update('thoughts', {'lifecycle_state':'residual'}, where:"id='legacy'");
    final joint = TurnContextSource(user, reply);
    final own = joint.forProposal({'user_evidence_quote': '周六我要去看花'}, user.content);
    expect(joint.forProposal({'user_evidence_quote': '我想看红门'}, user.content).assistant, reply);
    expect(own.assistant, isNull);
    for (final entry in {'共同决定': joint, '周六看花': own}.entries) {
      await db.upsertUnfinishedThread(title: entry.key, detail: '等出发',
          importance: .8, sourceMessageId: user.id, evidenceSource: entry.value);
      await db.addRelationshipEvent(kind: 'promise', summary: entry.key,
          sourceMessageId: user.id, evidenceSource: entry.value);
    }
    expect(await thought(joint), isTrue);
    await captureCard();
    expect(await db.restartLatestCompletedReply('a'), isNotNull);
    expect((await db.recentRelationshipEvents()).map((event) => event.summary),
        unorderedEquals(['共同决定', '周六看花']));
    expect((await db.activeUnfinishedThreads()).map((thread) => thread.title),
        unorderedEquals(['共同决定', '周六看花']));
    expect((await db.latestDailyContinuity()).single.cares, hasLength(1));
    final run = (await db.claimGenerationJob(jobId))!;
    expect(await db.completeGenerationJobIfCurrent(jobId: jobId, runToken: run.runToken,
        assistant: ChatMessage(id: reply.id, role: 'assistant', content: '我选蓝门',
            sourceRevision: 1, createdAt: DateTime.now().add(const Duration(seconds: 2)))), isTrue);
    expect((await db.recentRelationshipEvents()).single.summary, '周六看花');
    expect((await db.activeUnfinishedThreads()).single.title, '周六看花');
    expect(await db.postTurnThoughtCandidates(), isEmpty);
    expect((await db.latestDailyContinuity()).single.cares, isEmpty);
    expect(await thought(joint), isFalse);
    await sql.transaction((tx) => DerivedSourceStore.revoke(tx, user.id, 0, keepUserBasis: false));
    expect(await db.pendingRelationshipEvents(), isEmpty);
    expect(await db.activeUnfinishedThreads(), isEmpty);
    expect(await sql.query('relationship_events'), hasLength(2));
    expect((await db.dailyContinuityForDay('2026-01-01'))!.cares, hasLength(1));
  });

  test('reusing a reply id cannot resurrect its earlier thought or suppress a new one', () async {
    final id = await complete();
    expect(await thought(TurnContextSource(user, reply)), isTrue);
    final first = (await db.activeThoughts()).single.id;
    expect(await db.restartLatestCompletedReply('a'), isNotNull);
    expect((await db.activeThoughts()).single.id, first);
    final run = (await db.claimGenerationJob(id))!;
    expect(await db.completeGenerationJobIfCurrent(jobId: run.id,
        runToken: run.runToken, assistant: reply.copyWith(sourceRevision: 1)), isTrue);
    final revised = (await db.messageById('a'))!;
    expect(revised.sourceRevision, 1);
    expect(await db.activeThoughts(), isEmpty);
    expect(await thought(TurnContextSource(user, revised)), isTrue);
    expect((await db.activeThoughts()).single.id, isNot(first));
  });

  test('finalized care without a thread respects the current memory version', () async {
    await sql.insert('memory_items', {
      'id':'m', 'kind':'preference', 'content':'用户喜欢紫色珊瑚',
      'importance':.9, 'updated_at':now.millisecondsSinceEpoch,
      'created_at':now.millisecondsSinceEpoch, 'spontaneous_salience':.9,
      'attention_state':'closed','recall_policy':'identity',
    });
    final item = (await db.memoryById('m'))!;
    await db.upsertThought(id:'care', drive: DriveKey.reflection, kind:'flit',
        source:'self_drive/memory:m', strength:.8, lastFedAt:now,
        text:MemoryGroundingPolicy.recalledThoughtText(item, now:now));
    await db.upsertSelfReviewCandidate(sourceKind:'memory', sourceRef:'m',
        sourceHash:MemoryThoughtSource.fingerprint(item.id, item.factVersion, item.content),
        topicKey:'', driveKey:'reflection', importance:.9, now:now);
    final candidate = (await db.pendingSelfReviewCandidates(now:now)).single;
    expect(await db.claimSelfReviewCandidate(candidate.id, now:now), isTrue);
    await db.finishSelfReviewCandidate(candidate:candidate, status:'completed',
        appraisal:'memory_recalled', thoughtId:'care', now:now);
    await captureCard();
    await sql.update('memory_items', {'fact_version':item.factVersion+1}, where:"id='m'");
    expect((await db.latestDailyContinuity()).single.cares, isEmpty);
    expect((await db.dailyContinuityForDay('2026-01-01'))!.cares, hasLength(1));
  });

  test('legacy cancellation evidence hides only the actually stopped source', () async {
    final pending = await db.createGenerationTurn(user: user, assistantMessageId: 'a',
        model:'deepseek-v4-flash', reasoningEffort:'high');
    for (final id in ['u','legacy-independent']) {
      await db.addRelationshipEvent(kind:'support', summary:id, sourceMessageId:id);
      await db.upsertUnfinishedThread(title:id, detail:'仍在等回复', importance:.7, sourceMessageId:id);
    }
    expect(await db.cancelGenerationJobByUser(pending.id), isTrue);
    expect((await db.recentRelationshipEvents()).single.summary, 'legacy-independent');
    expect((await db.activeUnfinishedThreads()).single.title, 'legacy-independent');
  });
}
