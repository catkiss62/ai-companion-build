import 'dart:convert';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/conversation_source_store.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_game_arrangements.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_toy_activity.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late CedarGameArrangementStore store;
  late ChatMessage user, assistant;
  late CedarArrangementExtraction context;
  late Map<String, Object?> sources;
  late CedarGameSession arcade, plaza;
  late int serial;

  CedarGameSession session(String id, String title) =>
      CedarGameSession.fromJson({
        'game_id': id,
        'game_title': title,
        'id': 'save-$id',
        'guide': '单人游戏，cmd move',
        'guide_complete': true,
        'mode': 'solo',
        'phase': 'active',
        'next_actor': 'companion',
        'updated_at': 500,
        'events': [
          CedarGameEvent(
            id: 'old-$id',
            kind: 'outcome',
            summary: '已进入$title',
            createdAt: DateTime.fromMillisecondsSinceEpoch(500),
            action: 'cmd',
            inputJson: '{"command":"enter"}',
          ).toJson(),
        ],
      });
  Future<void> select(String id) async {
    await db.setSetting(
      CedarToyActivityStore.stateSettingKey,
      jsonEncode(
        CedarToyActivityState(
          activeGameId: id,
          sessions: id.isEmpty ? {} : {'arcade': arcade, 'plaza': plaza},
          updatedAt: DateTime.now(),
        ).toJson(),
      ),
    );
  }

  Future<void> turn(String line, {String reply = '好，知道啦。'}) async {
    final n = ++serial;
    user = ChatMessage(
      id: 'u$n',
      role: 'user',
      content: line,
      createdAt: DateTime.fromMillisecondsSinceEpoch(n * 10000),
    );
    assistant = ChatMessage(
      id: 'a$n',
      role: 'assistant',
      content: reply,
      createdAt: DateTime.fromMillisecondsSinceEpoch(n * 10000 + 100),
    );
    final created = await db.createGenerationTurn(
      user: user,
      assistantMessageId: assistant.id,
      model: 'deepseek-flash',
      reasoningEffort: 'high',
    );
    final job = (await db.claimGenerationJob(created.id))!;
    expect(
      await db.completeGenerationJobIfCurrent(
        jobId: job.id,
        runToken: job.runToken,
        assistant: assistant,
      ),
      isTrue,
    );
    // Like the real post-turn extractor, use the committed representation.
    user = (await db.messageById(user.id))!;
    assistant = (await db.messageById(assistant.id))!;
    final f = (await db.captureBrainWorkFence())!;
    context = (await store.captureExtraction(f, assistant.createdAt))!;
    final sql = await db.database;
    sources = {
      'user': (await ConversationSourceStore.qualifyMessage(
        sql,
        user.id,
      ))!.toJson(),
      'assistant': (await ConversationSourceStore.qualifyMessage(
        sql,
        assistant.id,
      ))!.toJson(),
    };
  }

  Future<int> propose({
    bool hall = false,
    String? quote,
    String? text,
    String topic = 'example',
    String game = '',
    String action = 'remember',
    String target = '',
    String? scopeId,
    String completion = 'state',
  }) {
    return store.applyExtraction(
      [
        {
          'scope': hall ? 'hall' : 'save',
          'actor': 'user',
          'action': action,
          'executor': 'ai',
          'user_quote': quote ?? user.content,
          'topic_key': topic,
          'game': game,
          'text': text ?? user.content,
          'lifetime': 'persistent',
          'target_id': target,
          'scope_id': ?scopeId,
          'completion_basis': completion,
        },
      ],
      localContext: context.toJson(),
      localTimeSources: sources,
      user: user,
      assistant: assistant,
    );
  }

  setUp(() async {
    serial = 0;
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    store = CedarGameArrangementStore(db);
    arcade = session('arcade', '街机厅');
    plaza = session('plaza', '露营广场');
    await select('arcade');
  });
  tearDown(() async => db.closeForTesting());

  const preference = '以后可以多尝试不同的游戏，不用一直玩同一个。';
  test(
    'hall taste works before first play, persists across turns, is not an operation',
    () async {
      await select('');
      await turn(preference);
      expect(await propose(hall: true, text: '模型臆造的授权'), 1);
      final note = (await store.notes()).single;
      expect(note.isGlobal, isTrue);
      expect(note.content, preference);
      expect(note.metadata['executor'], 'unknown');
      await turn('喝水了吗？');
      expect(await store.globalPreferencePrompt(), contains(preference));
      await select('plaza');
      final review = await store.captureReview(plaza);
      expect(review.prompt, contains(preference));
      expect(review.items, isEmpty);
      expect(await store.deleteSnapshot(note), isTrue);
      expect(await store.globalPreferencePrompt(), isEmpty);
      expect((await store.captureReview(plaza)).prompt, isEmpty);
      expect((await store.notebookSnapshot()).isolatedCount, 0);
    },
  );

  test(
    'hall target update, cancellation and stale delete use the captured entry',
    () async {
      await turn(preference);
      expect(await propose(hall: true), 1);
      final note = (await store.notes()).single;
      await turn('以后游戏厅优先玩解谜类的游戏。');
      expect(context.referencePrompt(user.content), contains(note.id));
      expect(await propose(hall: true, action: 'update', target: note.id), 1);
      expect(await store.deleteSnapshot(note), isFalse);
      expect(await store.globalPreferencePrompt(), contains('解谜'));
      await turn('取消上次的游戏厅偏好。');
      expect(await propose(hall: true, action: 'cancel', target: note.id), 1);
      expect(await store.globalPreferencePrompt(), isEmpty);
      expect(
        (await store.notes(includeArchived: true)).single.factState,
        'cancelled',
      );
    },
  );

  test('displayed entry cannot delete its copy after a restore', () async {
    await turn(preference);
    expect(await propose(hall: true), 1);
    final note = (await store.notes()).single;
    await db.setSetting('runtime_state_epoch_v1', 'restored');
    expect(await store.deleteSnapshot(note), isFalse);
    expect(await store.deleteSnapshot((await store.notes()).single), isTrue);
    expect(await propose(hall: true), 0);
  });

  test(
    'unrelated messages, grants and snippets taken from negations fail closed',
    () async {
      for (final line in [
        '这次去游戏厅打牌。',
        '以后游戏厅可以替我充值。',
        '如果我说以后游戏厅多尝试新游戏呢？',
        '先去吃饭，休息下。',
        '以后鱼缸岛可以多晒游戏照片。',
      ]) {
        await turn(line);
        expect(await propose(hall: true), 0, reason: line);
      }
      await turn('我没说$preference');
      expect(await propose(hall: true, quote: preference), 0);
      await turn('下班了，我去吃饭。');
      expect(await propose(text: '明天记得先去吃饭'), 0);
    },
  );

  test(
    'scope chooses the mentioned game and rejects conflicting game or island writes',
    () async {
      await select('plaza');
      await turn('街机厅下次多试几种玩法。');
      final wrong = context.scopes.firstWhere((s) => s.game == 'plaza').id;
      expect(await propose(scopeId: wrong, topic: 'arcade.try'), 0);
      expect(await propose(topic: 'arcade.try'), 1);
      expect((await store.notes()).single.metadata['scope']['game'], 'arcade');
      await turn('鱼缸岛选车你自己决定。');
      expect(await propose(text: '选一辆车', quote: '你自己决定。'), 0);
      await turn('鱼缸岛先去港口。露营广场下次记得升级帐篷。');
      expect(
        await propose(game: '露营广场', quote: '露营广场下次记得升级帐篷。', text: '露营广场升级帐篷'),
        1,
      );
      expect(await propose(game: '露营广场', text: '鱼缸岛选车'), 0);
      expect(
        (await store.captureReview(plaza)).items.single.content,
        contains('帐篷'),
      );
    },
  );

  test(
    'next-play sequence cannot be promoted to a permanent request',
    () async {
      await turn('下次在街机厅多玩几次之后再查额度。');
      expect(await propose(completion: 'action'), 1);
      expect((await store.notes()).single.persistent, isFalse);
    },
  );

  test(
    'normal next commit preserves existing sources but regeneration invalidates them',
    () async {
      await turn('街机厅游戏币与兑换额度要区分。');
      final old = QualifiedConversationSource.fromJson(sources['assistant'])!;
      expect(await propose(), 1);
      await turn('今天下雨。');
      final latest = QualifiedConversationSource.fromJson(
        sources['assistant'],
      )!;
      final sql = await db.database;
      expect(await old.matches(sql), isTrue);
      expect((await store.captureReview(arcade)).items, hasLength(1));
      expect(await db.restartLatestCompletedReply(assistant.id), isNotNull);
      expect(await latest.matches(sql), isFalse);
      expect(await old.matches(sql), isTrue);
    },
  );

  Future<CedarGameNote> oldNote() async {
    await turn('街机厅游戏币与兑换额度要区分。');
    expect(await propose(), 1);
    final note = (await store.notes()).single;
    await turn('今天下雨。');
    // Replay the old requeue of a1, a2, u2 in sorted ID order.
    final sql = await db.database;
    final key = CedarGameArrangementStore.notePrefix + note.id;
    await db.setSetting(
      key,
      jsonEncode(Map.of(note.data)..remove('scope_review')),
    );
    var seq = 200;
    for (final id in ['a1', 'a2', 'u2']) {
      await sql.update(
        'messages',
        {'source_ingest_seq': seq++},
        where: 'id=?',
        whereArgs: [id],
      );
    }
    return note;
  }

  test(
    'upgrade repairs only the verified sequence-only mismatch, once',
    () async {
      final old = await oldNote();
      final view = await store.notebookSnapshot();
      expect(view.isolatedCount, 0);
      expect(view.notes.single.content, old.content);
      expect(view.notes.single.data['prior_sources'], isNotNull);
      expect((await store.notes()).single.snapshot, view.notes.single.snapshot);
      expect((await store.captureReview(arcade)).items, hasLength(1));
      expect(await store.deleteSnapshot(old), isFalse);
      expect(await store.deleteSnapshot(view.notes.single), isTrue);
      await store.migrateLegacy();
      expect(await store.notes(includeArchived: true), isEmpty);
      expect((await store.notebookSnapshot()).isolatedCount, 0);
    },
  );
  for (final violation in [
    'body',
    'token',
    'sequence',
    'slot',
    'island',
    'wrong_game',
    'once',
  ]) {
    test(
      'quarantine retains original data but never exposes $violation',
      () async {
        final old = await oldNote();
        final key = CedarGameArrangementStore.notePrefix + old.id;
        final data = jsonDecode((await db.getSetting(key))!) as Map;
        final sql = await db.database;
        switch (violation) {
          case 'body':
            await sql.update('messages', {'content': 'new'}, where: "id='a1'");
          case 'token':
            data['metadata']['assistant_source']['token'] = '0' * 64;
          case 'sequence':
            await sql.update('messages', {
              'source_ingest_seq': 999,
            }, where: "id='a1'");
          case 'slot':
            data['metadata']['scope']['slot'] = '2';
          case 'island':
            data['text'] = '鱼缸岛要买一辆车';
          case 'wrong_game':
            data['text'] = '露营广场要升级帐篷';
          case 'once':
            data['text'] = '下次多玩几次再查兑换额度';
            data['metadata']['completion_basis'] = 'action';
        }
        await db.setSetting(key, jsonEncode(data));
        final snap = await store.notebookSnapshot(includeArchived: true);
        expect(snap.notes, isEmpty);
        expect(snap.isolatedCount, 1);
        expect((await store.captureReview(arcade)).items, isEmpty);
        final record = jsonDecode((await db.getSetting(key))!) as Map;
        expect(record['state'], 'quarantined');
        expect(record['text'], data['text']);
        expect(record['metadata'], data['metadata']);
      },
    );
  }

  Future<void> addLegacy({
    String id = 'old-slot',
    String tags = 'before|${CedarGameArrangementStore.tag}|after',
    String status = 'active',
  }) async {
    final scope = context.scopes.singleWhere((s) => s.game == 'arcade');
    final sql = await db.database;
    await sql.insert('memory_items', {
      'id': id,
      'kind': 'shared_experience',
      'content': '街机厅下次查兑换额度。',
      'subject_key': 'game_plan.scope.exchange',
      'source': 'game_arrangement:legacy',
      'status': status,
      'tags': tags,
      'fact_state': 'ongoing',
      'created_at': assistant.createdAt.millisecondsSinceEpoch,
      'updated_at': assistant.createdAt.millisecondsSinceEpoch,
      'source_context_json': jsonEncode({
        CedarGameArrangementStore.metadataKey: {
          'version': 1,
          'scope_id': scope.id,
          'scope': scope.toJson(),
          'condition': '下次',
          'executor': 'ai',
          'completion_basis': 'state',
          'formed_at': assistant.createdAt.millisecondsSinceEpoch,
          'user_source': sources['user'],
          'assistant_source': sources['assistant'],
        },
      }),
    });
  }

  test('new legacy rows join a live notebook and its post-repair fence', () async {
    await turn('街机厅下次查兑换额度。');
    expect(await store.migrateLegacy(), 0);
    final prior = await store.captureReview(arcade);
    expect(prior.items, isEmpty);
    await addLegacy();
    final accepted = await store.captureReview(arcade);
    final sql = await db.database;
    expect(accepted.items.single.id, 'old-slot');
    expect(accepted.items.single.data['scope_review'], 1);
    expect(await prior.fence!.matches(sql), isFalse);
    expect(await accepted.fence!.matches(sql), isTrue);
    expect(await store.migrateLegacy(), 0);
    expect(await accepted.fence!.matches(sql), isTrue);
    expect(await store.deleteNote('old-slot'), isTrue);
    await sql.update('memory_items', {'status': 'active'},
        where: 'id=?', whereArgs: ['old-slot']);
    expect((await store.captureReview(arcade)).items, isEmpty);
    expect(await store.notes(includeArchived: true), isEmpty);
  });

  test('only exact tags join migration and restores can add old rows', () async {
    await turn('街机厅下次查兑换额度。');
    await addLegacy(tags: '${CedarGameArrangementStore.tag}_extra');
    await addLegacy(id: 'later', status: 'archived');
    expect(await store.migrateLegacy(), 0);
    final sql = await db.database;
    await sql.update('memory_items', {'tags': CedarGameArrangementStore.tag},
        where: 'id=?', whereArgs: ['old-slot']);
    await db.setSetting('transfer_lock','1');
    expect(await store.migrateLegacy(), 0);
    expect(await store.notes(), isEmpty);
    await db.setSetting('transfer_lock','0');
    expect(await store.migrateLegacy(), 1);
    expect((await store.notes()).single.id, 'old-slot');
    await sql.update('memory_items', {'status': 'active'},
        where: 'id=?', whereArgs: ['later']);
    await db.setSetting('runtime_state_epoch_v1', 'restored');
    expect(await store.globalPreferencePrompt(), isEmpty);
    expect((await store.notes()).map((item) => item.id),
        unorderedEquals(['later', 'old-slot']));
    expect(await store.migrateLegacy(), 0);
    final rows = await sql.query('memory_items', columns: ['status']);
    expect(rows.every((row) => row['status'] == 'archived'), isTrue);
  });

  test('active candidate index replaces ordinary memory scan', () async {
    await store.migrateLegacy();
    final sql = await db.database;
    final indexes = await sql.rawQuery("PRAGMA index_list('memory_items')");
    final names = indexes.map((row) => row['name']).toSet();
    expect(names, contains('idx_memory_spontaneous_recall'));
    expect(names, contains('idx_cedar_pending_legacy_v1'));
    final queryPlan = await sql.rawQuery(
      'EXPLAIN QUERY PLAN ${CedarGameArrangementStore.legacyCandidateQuery}',
    );
    expect(queryPlan.map((row) => row['detail']).join(' '),
        contains('idx_cedar_pending_legacy_v1'));
  });

  test('an unavailable optional index cannot prevent legacy recovery', () async {
    await turn('街机厅下次查兑换额度。');
    await addLegacy();
    final sql = await db.database;
    await sql.execute('DROP INDEX IF EXISTS idx_cedar_pending_legacy_v1');
    // An existing table name makes CREATE INDEX fail even with IF NOT EXISTS.
    await sql.execute('CREATE TABLE idx_cedar_pending_legacy_v1(id TEXT)');
    expect(await store.migrateLegacy(), 1);
    expect((await store.notes()).single.id, 'old-slot');
    expect(await store.migrateLegacy(), 0);
  });
}
