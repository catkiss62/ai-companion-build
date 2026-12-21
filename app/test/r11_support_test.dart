import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/derived_source_store.dart';
import 'package:ai_companion_localfirst/core/memory/memory_revision.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/memory_item.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late Database sql;
  final clock = DateTime(2026, 12, 20, 14);
  const text = '用户周六去看展';
  const alias = '海蓝美术馆';
  const original = '周末展览';

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    sql = await db.database;
  });
  tearDown(() => db.closeForTesting());

  Future<MemoryItem> seed({String content = text}) async {
    await db.insertMessage(ChatMessage(id: 'u0', role: 'user', content: '周六去看展', createdAt: clock));
    expect(await db.insertMemory(kind: 'user_profile', content: content, importance: .7,
        confidence: .8, tags: [original], source: 'conversation_turn:a0@r0',
        sourceUserMessageId: 'u0', sourceObservedAt: clock,
        sourceContextJson: jsonEncode({'dependency': 'user_basis'})), isTrue);
    return (await db.listMemories()).single;
  }

  Future<String> turn(int n) async {
    final time = clock.add(Duration(minutes: n));
    final question = ChatMessage(id: 'u$n', role: 'user', content: '我周六去海蓝美术馆看展', createdAt: time);
    final reply = ChatMessage(id: 'a$n', role: 'assistant', content: '好呀',
        createdAt: time.add(const Duration(seconds: 1)));
    final job = await db.createGenerationTurn(user: question, assistantMessageId: reply.id,
        model: 'test', reasoningEffort: 'high');
    final run = (await db.claimGenerationJob(job.id))!;
    expect(await db.completeGenerationJobIfCurrent(jobId: job.id, runToken: run.runToken,
        assistant: reply), isTrue);
    return job.id;
  }

  Future<bool> support(int n, {String dependency = 'user_basis', MemoryItem? target,
      double confidence = .9, String semantic = 'current_fact'}) => db.insertMemory(
    kind: 'user_profile', content: text, importance: .8, confidence: confidence,
    semanticType: semantic, tags: [alias], subjectKey: 'user.plan.exhibition',
    topicKey: 'art_gallery', actorKey: 'user', ownerKey: 'user',
    relationKey: 'visit', objectKey: 'blue_gallery', temporalScope: 'scheduled',
    evidenceMode: target == null ? 'append' : 'reinforce', targetMemoryId: target?.id,
    expectedTarget: target == null ? null : MemoryRevisionSnapshot.capture(target),
    source: 'conversation_turn:a$n@r0', sourceAssistantMessageId: 'a$n', sourceUserMessageId: 'u$n',
    sourceObservedAt: clock.add(Duration(minutes: n)),
    sourceContextJson: jsonEncode({'dependency': dependency}),
  );

  Future<List<String>> search(String query) async => (await db.relevantMemories(
      query, now: clock.add(const Duration(hours: 1)), recordRecall: false))
      .map((v) => v.id).toList();

  test('R11 a low-confidence duplicate or explicit inference cannot confirm a fact', () async {
    final baseline = await seed();
    await turn(1);
    for (final target in <MemoryItem?>[null, baseline]) {
      expect(await support(1, target: target, confidence: .35), isFalse);
      expect(await support(1, target: target, semantic: 'inference'), isFalse);
    }
    final current = (await db.memoryById(baseline.id))!;
    expect(MemoryRevisionSnapshot.capture(baseline).matches(current), isTrue);
    expect(current.evidenceCount, 1);
    expect(await db.memoryEvidenceFor(current.id), hasLength(1));
    expect(await support(1), isTrue);
    expect(await support(1), isTrue);
    final stronger = (await db.memoryById(baseline.id))!;
    expect(stronger.evidenceCount, 2);
    expect(stronger.confidence, greaterThan(baseline.confidence));
    expect(stronger.lastEvidenceAt, clock.add(const Duration(minutes: 1)));
  });

  for (final basis in ['joint_basis', 'user_basis']) {
    test('R11 only the withdrawn $basis loses its searchable fields across export and reload', () async {
      final base = await seed();
      expect(await search(alias), isEmpty);
      final job = await turn(1);
      expect(await support(1, dependency: basis, target: base), isTrue);
      expect(await search(alias), [base.id]);
      final snapshot = jsonDecode(jsonEncode(await db.exportAll())) as Map<String, dynamic>;
      await db.importAll(snapshot);
      expect((await db.memoryById(base.id))!.objectKey, 'blue_gallery');
      expect(await db.restartLatestCompletedReply('a1'), isNotNull);
      expect(await search(alias), basis == 'joint_basis' ? isEmpty : [base.id]);
      expect(await db.cancelGenerationJobByUser(job), isTrue);
      final restored = (await db.memoryById(base.id))!;
      expect(restored.evidenceCount, 1);
      expect(restored.tags, base.tags);
      expect(restored.subjectKey, base.subjectKey);
      expect(restored.topicKey, base.topicKey);
      expect(restored.actorKey, base.actorKey);
      expect(restored.relationKey, base.relationKey);
      expect(restored.objectKey, base.objectKey);
      expect(restored.ownerKey, base.ownerKey);
      expect(restored.temporalScope, base.temporalScope);
      expect(await search(alias), isEmpty);
      expect(await search(original), [base.id]);
    });
  }

  test('R11 identical independent contributions remain until the last supporter withdraws', () async {
    final base = await seed();
    await turn(1);
    expect(await support(1), isTrue);
    final second = await turn(2);
    expect(await support(2), isTrue);
    Future<void> withdraw(String id) async {
      await sql.transaction((tx) => DerivedSourceStore.revoke(tx, id, 0, keepUserBasis: false));
    }
    await withdraw('u1');
    final kept = (await db.memoryById(base.id))!;
    expect(kept.objectKey, 'blue_gallery');
    expect(kept.evidenceCount, 2);
    expect(await search(alias), [base.id]);
    expect(await db.restartLatestCompletedReply('a2'), isNotNull);
    expect(await db.cancelGenerationJobByUser(second), isTrue);
    expect(await search(alias), isEmpty);
    expect((await db.memoryById(base.id))!.objectKey, isEmpty);
    await withdraw('u0');
    expect(await db.memoryById(base.id), isNull);
    expect(await search(original), isEmpty);
  });

  test('R11 retracting an automatic tag added after a manual edit preserves the manual baseline', () async {
    final base = await seed(content: '看展计划');
    await db.updateMemoryItem(id: base.id, content: text,
        importance: .9, confidence: .95, tags: ['手写标签']);
    final job = await turn(1);
    expect(await support(1), isTrue);
    expect(await search(alias), [base.id]);
    expect(await db.restartLatestCompletedReply('a1'), isNotNull);
    expect(await db.cancelGenerationJobByUser(job), isTrue);
    final kept = (await db.memoryById(base.id))!;
    expect(kept.tags, ['手写标签']);
    expect(kept.content, text);
    expect(kept.objectKey, isEmpty);
    expect(await search(alias), isEmpty);
  });

  test('R11 a manual edit and a pin are not rewritten from withdrawn automatic tags', () async {
    final base = await seed();
    final job = await turn(1);
    expect(await support(1), isTrue);
    await db.updateMemoryItem(id: base.id, content: '手动记录的看展计划',
        importance: .9, confidence: .95, tags: ['手写标签', alias], pinned: true);
    expect(await db.restartLatestCompletedReply('a1'), isNotNull);
    expect(await db.cancelGenerationJobByUser(job), isTrue);
    final kept = (await db.memoryById(base.id))!;
    expect(kept.tags, ['手写标签', alias]);
    expect(kept.pinned, isTrue);
    expect(kept.content, '手动记录的看展计划');
  });
}
