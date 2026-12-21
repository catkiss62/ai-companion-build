import 'dart:convert';

import 'package:ai_companion_localfirst/core/creative/creative_autonomy_policy.dart';
import 'package:ai_companion_localfirst/core/creative/creative_contract.dart';
import 'package:ai_companion_localfirst/core/creative/creative_inspiration_engine.dart';
import 'package:ai_companion_localfirst/core/creative/creative_store.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late CreativeStore store;
  final now = DateTime(2026, 10, 12, 12);
  final later = now.add(const Duration(hours: 7));
  const day = '2026-10-13';
  const flowers = '我生日是10月13日，那时候我会去看山樱花。';
  const clouds = '今天窗边的云像个小灯笼。';
  final reply = ChatMessage(id: 'a', role: 'assistant', content: '我很喜欢清晨山里的香气。',
      createdAt: now.subtract(const Duration(minutes: 30)));

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key': 'fixture'});
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    store = CreativeStore(db);
    await store.setAutonomyEnabled(true);
  });
  tearDown(() async {
    await db.closeForTesting();
    FlutterSecureStorage.setMockInitialValues({});
  });

  Future<void> pair() async {
    final job = await db.createGenerationTurn(
      user: ChatMessage(id: 'u', role: 'user', content: flowers,
          createdAt: now.subtract(const Duration(hours: 1))),
      assistantMessageId: 'a', model: 'test', reasoningEffort: 'high');
    final running = (await db.claimGenerationJob(job.id))!;
    expect(await db.completeGenerationJobIfCurrent(
        jobId: job.id, runToken: running.runToken, assistant: reply), isTrue);
  }

  Future<void> withdraw() async {
    final pending = (await db.restartLatestCompletedReply('a'))!;
    expect(await db.cancelGenerationJobByUser(pending.id), isTrue);
    expect(await db.messageById('u'), isNull);
    expect(await db.messageById('a'), isNull);
  }

  Future<void> insert(String id, DateTime at) => db.insertMessage(
      ChatMessage(id: id, role: 'user', content: clouds, createdAt: at));

  Map<String, dynamic> decision(Map<String, String> quotes, {
    String ideaId = '', bool hold = false, bool gift = false,
  }) => {
    'action': hold ? 'hold' : 'start', 'idea_id': ideaId,
    'brief': gift ? '山樱花的请柬' : '云朵小灯', 'motive': '想留下这幅风景。',
    if (gift) ...{'target_day': day, 'occasion': '生日', 'gift_for_partner': true},
    'classification': [for (final id in quotes.keys) {'id': id, 'kind': 'experience'}],
    'evidence': [for (final e in quotes.entries) {'id': e.key, 'quote': e.value}],
  };

  Future<Map> held() async {
    final state = CreativeContract.decode(await db.getSetting(CreativeAutonomyPolicy.stateKey));
    return (state['ideas'] as List).single as Map;
  }

  Future<String> hold({bool mixed = false}) async {
    if (mixed) await insert('prior', now.subtract(const Duration(hours: 2)));
    await pair();
    final engine = CreativeInspirationEngine(db, reviewer: (_) async =>
        decision({'chat:u': flowers, if (mixed) 'chat:prior': clouds}, hold: true, gift: true));
    expect(await engine.maybeThink(now: now, manual: true), isTrue);
    final saved = await held();
    expect(saved['target_day'], day);
    return saved['id'] as String;
  }

  test('R11 reroll alone keeps independent user evidence and the inherited date', () async {
    final ideaId = await hold();
    final pending = (await db.restartLatestCompletedReply('a'))!;
    final redo = (await db.claimGenerationJob(pending.id))!;
    expect(await db.completeGenerationJobIfCurrent(
        jobId: pending.id, runToken: redo.runToken, assistant: reply.copyWith(content: '记下了。')), isTrue);
    await insert('fresh', later.subtract(const Duration(minutes: 1)));
    final engine = CreativeInspirationEngine(db, reviewer: (_) async =>
        decision({'chat:fresh': clouds}, ideaId: ideaId));
    expect(await engine.maybeThink(now: later, manual: true), isTrue);
    expect((await store.list(includePrivate: true)).single['target_day'], day);
  });

  test('R11 stale idea cannot be started by citing a new source after reroll and Stop', () async {
    final ideaId = await hold();
    await withdraw();
    await insert('fresh', later.subtract(const Duration(minutes: 1)));
    Map<String, Object?>? seen;
    final engine = CreativeInspirationEngine(db, reviewer: (input) async {
      seen = input;
      return decision({'chat:fresh': clouds}, ideaId: ideaId);
    });
    expect(await engine.maybeThink(now: later, manual: true), isFalse);
    expect(seen, isNotNull);
    expect(seen!['ideas'], isEmpty);
    expect(jsonEncode(seen!['sources']), isNot(contains('山樱花')));
    expect(await store.list(includePrivate: true), isEmpty);
  });

  test('R11 independent evidence from a mixed brief can still inspire a new undated work', () async {
    await hold(mixed: true);
    await withdraw();
    Map<String, Object?>? seen;
    final engine = CreativeInspirationEngine(db, reviewer: (input) async {
      seen = input;
      return decision({'chat:prior': clouds});
    });
    expect(await engine.maybeThink(now: later, manual: true), isTrue);
    expect(seen!['ideas'], isEmpty);
    final work = (await store.list(includePrivate: true)).single;
    expect(work.containsKey('target_day'), isFalse);
    expect(jsonEncode(work), isNot(contains('山樱花')));
  });

  test('R11 a held edit cannot detach the gift date from its first source', () async {
    final id = await hold(mixed: true);
    final update = CreativeInspirationEngine(db, reviewer: (_) async =>
        decision({'chat:prior': clouds}, ideaId: id, hold: true));
    expect(await update.maybeThink(now: now, manual: true), isTrue);
    expect((await held())['target_day'], day);
    await withdraw();
    Map<String, Object?>? seen;
    final engine = CreativeInspirationEngine(db, reviewer: (input) async {
      seen = input;
      return decision({'chat:prior': clouds}, ideaId: id);
    });
    expect(await engine.maybeThink(now: later, manual: true), isFalse);
    expect(seen!['ideas'], isEmpty);
    expect(await store.list(includePrivate: true), isEmpty);
  });

  test('R11 changes outside the 16 selected sources still fence a late review', () async {
    final id = await hold();
    for (var i = 0; i < 17; i++) {
      await insert('fresh$i', now.add(Duration(minutes: i)));
    }
    Map<String, Object?>? seen;
    final engine = CreativeInspirationEngine(db, reviewer: (input) async {
      seen = input;
      // Keep the tail, row count, text, ID, ingestion order and timestamp.
      await (await db.database).update('messages', {'source_revision': 1},
          where: 'id = ?', whereArgs: ['u']);
      return decision({'chat:fresh16': clouds}, ideaId: id);
    });
    expect(await engine.maybeThink(now: later, manual: true), isFalse);
    expect((seen!['ideas'] as List).single['id'], id);
    final ids = (seen!['sources'] as List).map((s) => s['id']);
    expect(ids, contains('chat:fresh16'));
    expect(ids, isNot(contains('chat:u')));
    expect(await store.list(includePrivate: true), isEmpty);
    expect((await held())['status'], 'held');
  });

  test('R11 imported held idea is rechecked both at listing and confirmation', () async {
    final id = await hold();
    await db.importAll(Map<String, dynamic>.from(jsonDecode(jsonEncode(await db.exportAll()))));
    final choice = (await store.restoreChoices()).single;
    expect(choice.id, id);
    await withdraw();
    expect(await store.restoreChoices(), isEmpty);
    expect(await store.resumeImported(choice), isFalse);
    expect((await held())['restore_frozen'], isTrue);
  });
}
