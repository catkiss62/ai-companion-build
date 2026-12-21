import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/derived_source_store.dart';
import 'package:ai_companion_localfirst/core/memory/memory_revision.dart';
import 'package:ai_companion_localfirst/core/memory/memory_successor_recall.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/memory_item.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late Database sql;
  final at = DateTime(2026, 12, 12);
  const subject = 'user.plan.visit';
  const oldText = '用户周六去看展';
  const newText = '用户周日去看展';

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    sql = await db.database;
  });
  tearDown(() => db.closeForTesting());

  Future<MemoryItem> seed({bool inference = false}) async {
    await db.insertMessage(ChatMessage(id: 'seed', role: 'user',
        content: '周六去看展', createdAt: at));
    expect(await db.insertMemory(kind: 'user_profile', content: oldText,
        subjectKey: subject, importance: .8, sourceObservedAt: at,
        temporalScope: 'scheduled', sourceUserMessageId: 'seed',
        semanticType: inference ? 'inference' : 'current_fact',
        sourceContextJson: jsonEncode({'dependency': 'user_basis'})), isTrue);
    return (await db.listMemories()).single;
  }

  Future<({String job, MemoryItem item})> replace(MemoryItem old, {
    int round = 1, bool wrong = false, String dependency = 'user_basis',
    String text = newText,
  }) async {
    final instant = at.add(Duration(hours: round));
    final user = ChatMessage(id: 'u$round', role: 'user', content: text, createdAt: instant);
    final bot = ChatMessage(id: 'a$round', role: 'assistant', content: '知道了',
        createdAt: instant.add(const Duration(seconds: 1)));
    final job = await db.createGenerationTurn(user: user, assistantMessageId: bot.id,
        model: 'deepseek-v4-flash', reasoningEffort: 'high');
    final run = (await db.claimGenerationJob(job.id))!;
    expect(await db.completeGenerationJobIfCurrent(jobId: run.id,
        runToken: run.runToken, assistant: bot), isTrue);
    expect(await db.insertMemory(kind: old.kind, content: text,
        subjectKey: subject, importance: .85, sourceObservedAt: instant,
        source: 'conversation_turn:${bot.id}@r0',
        evidenceMode: wrong ? 'correct' : 'replace',
        revisionKind: wrong ? 'correction' : 'change',
        targetMemoryId: old.id, expectedTarget: MemoryRevisionSnapshot.capture(old),
        userEvidenceQuote: text, sourceUserMessageId: user.id,
        sourceAssistantMessageId: bot.id,
        sourceContextJson: jsonEncode({'dependency': dependency})), isTrue);
    return (job: job.id, item: (await db.listMemories()).single);
  }

  Future<void> stopThenWithdrawSource(String job, {bool interrupted = false}) async {
    expect(await db.restartLatestCompletedReply('a1'), isNotNull);
    expect((await db.listMemories()).single.content, newText);
    if (interrupted) {
      final running = (await db.claimGenerationJob(job))!;
      expect(await db.interruptGenerationJob(job, runToken: running.runToken,
          reason: 'offline'), isTrue);
    } else {
      expect(await db.cancelGenerationJobByUser(job), isTrue);
    }
    // Cancelling a replacement no longer withdraws the user's source.
    expect(await db.messageById('a1'), isNotNull);
    expect((await db.listMemories()).single.content, newText);
    await sql.transaction((tx) => DerivedSourceStore.revoke(tx, 'u1', 0, keepUserBasis:false));
  }

  for (final interrupted in [false, true]) {
    test('withdraw latest change after regeneration, transport=$interrupted', () async {
      final prior = await seed();
      final changed = await replace(prior);
      expect((await MemorySuccessorRecall.find(sql, '周六去看展')).single.id, changed.item.id);
      await stopThenWithdrawSource(changed.job, interrupted: interrupted);
      final live = (await db.listMemories()).single;
      expect(live.id, prior.id);
      expect(live.content, oldText);
      expect(live.supersededBy, isNull);
      expect(live.lastEvidenceAt, prior.lastEvidenceAt);
      expect(live.evidenceCount, 1);
      expect(live.attentionState, prior.attentionState);
      expect(live.recallPolicy, prior.recallPolicy);
      expect(await db.listMemories(status:'superseded'), isEmpty);
      expect(await sql.query('memory_items'), hasLength(2));
    });
  }

  test('a withdrawn confirmation may restore only the original inference', () async {
    final changed = await replace(await seed(inference:true));
    await stopThenWithdrawSource(changed.job);
    expect((await db.listMemories()).single.isInference, isTrue);
  });

  test('a withdrawn correction is not proof that a known error was true', () async {
    final prior = await seed();
    final changed = await replace(prior, wrong: true);
    await stopThenWithdrawSource(changed.job);
    expect(await db.listMemories(), isEmpty);
    expect((await db.listMemories(status: 'superseded')).single.supersessionReason, 'correction');
  });

  for (final mode in ['manual', 'locked', 'other', 'external']) {
    test('protected or independently supported successor survives: $mode', () async {
      final changed = await replace(await seed(),
          dependency: mode=='external' ? 'external_outcome' : 'user_basis');
      if (mode == 'manual' || mode == 'locked') {
        await db.updateMemoryItem(id: changed.item.id,
            content: mode == 'manual' ? '手工改为下周' : newText,
            importance: .8, confidence: .9, tags: [], pinned: mode == 'locked');
      } else if (mode == 'other') {
        expect(await db.insertMemory(kind: 'user_profile', content: newText,
            importance: .8, subjectKey: subject, source: 'another-turn',
            sourceObservedAt: at.add(const Duration(hours: 2))), isTrue);
      }
      expect(await db.restartLatestCompletedReply('a1'), isNotNull);
      expect(await db.cancelGenerationJobByUser(changed.job), isTrue);
      await sql.transaction((tx) => DerivedSourceStore.revoke(tx, 'u1', 0, keepUserBasis:false));
      expect((await db.listMemories()).single.id, changed.item.id);
    });
  }

  test('a manual edit to the retired record prevents automatic resurrection', () async {
    final prior = await seed();
    final changed = await replace(prior);
    await db.updateMemoryItem(id: prior.id, content:'用户已手工改过此旧版',
        importance: .8, confidence: .9, tags: []);
    await stopThenWithdrawSource(changed.job);
    expect(await db.listMemories(), isEmpty);
  });

  test('withdrawing an intermediate change never displaces a later version', () async {
    final second = await replace(await seed());
    final third = await replace(second.item, round: 2, text: '下周再去看展');
    await sql.transaction((tx) => DerivedSourceStore.revoke(tx, 'u1', 0, keepUserBasis:false));
    expect((await db.listMemories()).single.id, third.item.id);
  });
}
