import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/memory_extractor.dart';
import 'package:ai_companion_localfirst/core/continuity/daily_continuity_engine.dart';
import 'package:ai_companion_localfirst/core/continuity/daily_continuity_presentation.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/features/relationship/relationship_companion_state.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({
      'deepseek_api_key': 'test-only',
    });
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
  });
  tearDown(() async => db.closeForTesting());

  Future<void> add(String id, String topic, {String title = '待核实'}) =>
      db.upsertUnfinishedThread(
        id: id,
        title: title,
        detail: '等对方回复',
        importance: .7,
        topicKey: topic,
      );

  test(
    'closure prefers active id, falls back only to unique topic or title',
    () async {
      await add('first', 'schedule');
      await add('second', 'news');
      expect(
        (await db.threadForClosure(id: 'first', topicKey: 'news'))?.id,
        'first',
      );
      expect(
        (await db.threadForClosure(id: 'missing', topicKey: 'NEWS'))?.id,
        'second',
      );
      expect(await db.threadForClosure(title: '待核实'), isNull);
      await add('third', 'news', title: '新闻更新');
      expect(await db.threadForClosure(topicKey: 'news'), isNull);
      expect((await db.threadForClosure(title: '新闻更新'))?.id, 'third');
      await db.resolveUnfinishedThreadById('third');
      expect(await db.threadForClosure(id: 'third', topicKey: 'news'), isNull);
      await add('third', 'news');
      expect((await db.unfinishedThreadById('third'))?.status, 'resolved');
      expect(await db.activeUnfinishedThreads(), hasLength(2));
    },
  );

  test(
    'dated evidence outranks old topics, touching a followup is not progress',
    () async {
      final sql = await db.database;
      final day = DateTime(2026, 12, 10);
      final old = DateTime(2026, 11, 1).millisecondsSinceEpoch;
      await add('old', 'news');
      await sql.update('unfinished_threads', {
        'created_at': old,
        'updated_at': day.millisecondsSinceEpoch,
        'followup_seeded_at': day.millisecondsSinceEpoch,
      });
      await DailyContinuityEngine(db).maybeRefresh(now: day, force: true);
      final quiet = (await db.dailyContinuityForDay('2026-12-10'))!;
      expect(quiet.carriedThreads, isEmpty);
      expect(quiet.quietDay, isTrue);
      await db.insertMessage(
        ChatMessage(
          id: 'progress',
          role: 'user',
          content: '还有一集，下次看完。',
          createdAt: day,
        ),
      );
      await sql.update('unfinished_threads', {'source_message_id': 'progress'});
      await DailyContinuityEngine(db).maybeRefresh(now: day, force: true);
      final updated = (await db.dailyContinuityForDay('2026-12-10'))!;
      expect(updated.carriedThreads.single.id, 'old');
    },
  );

  test(
    'old daily cache is projected immediately without rewriting the archive',
    () async {
      await add('old', 'news', title: '旧传闻');
      await add('today', 'book', title: '下一章');
      final sql = await db.database;
      final at = DateTime(2026, 12, 10).millisecondsSinceEpoch;
      final raw = jsonEncode([
        {
          'id': 'old',
          'title': '旧传闻',
          'topic_key': 'news',
          'updated_on_day': false,
        },
        {
          'id': 'today',
          'title': '下一章',
          'topic_key': 'book',
          'updated_on_day': true,
          'diary_only': true,
        },
      ]);
      await sql.insert('daily_continuity', {
        'id': 'snapshot',
        'local_day': '2026-12-10',
        'window_start': at,
        'window_end': at + 86400000,
        'created_at': at,
        'updated_at': at,
        'source_fingerprint': 'test',
        'carried_threads_json': raw,
        'finalized_at': at + 86400000,
      });
      final live = (await db.latestDailyContinuity()).single;
      expect(DailyContinuityPresentation.compactSummary(live), contains('下一章'));
      expect(
        DailyContinuityPresentation.formatForPrompt([live]),
        isNot(contains('旧传闻')),
      );
      final entry = (await db.unfinishedThreadById('today'))!;
      expect(
        await RelationshipCompanionRepository(db).finishThread(entry),
        isTrue,
      );
      final after = (await db.latestDailyContinuity()).single;
      expect(
        DailyContinuityPresentation.formatForPrompt([after]),
        isNot(contains('下一章')),
      );
      expect(after.carriedThreads, isEmpty);
      expect(after.diaryThreads.single.id, 'today');
      expect((await db.unfinishedThreadById('old'))?.isActive, isTrue);
      expect(
        (await sql.query('daily_continuity')).single['carried_threads_json'],
        raw,
      );
    },
  );

  test(
    'manual finish is guarded and cancels only the selected follow-up',
    () async {
      await add('a', 'event');
      await add('b', 'other');
      final due = DateTime.now().add(const Duration(hours: 2));
      await db.scheduleUnfinishedThreadFollowup('a', dueAt: due);
      await db.scheduleUnfinishedThreadFollowup('b', dueAt: due);
      final thread = (await db.unfinishedThreadById('a'))!;
      expect(thread.followupScheduled, isTrue);
      await db.setSetting('transfer_lock', '1');
      expect(await db.finishReviewedThread(thread), isFalse);
      await db.setSetting('transfer_lock', '0');
      await db.setSetting('active_brain', '0');
      expect(await db.finishReviewedThread(thread), isFalse);
      await db.setSetting('active_brain', '1');
      await add('a', 'event', title: '时间变更');
      expect(await db.finishReviewedThread(thread), isFalse);
      await db.scheduleUnfinishedThreadFollowup('a', dueAt: due);
      final current = (await db.unfinishedThreadById('a'))!;
      expect(await db.finishReviewedThread(current), isTrue);
      expect(await db.finishReviewedThread(current), isFalse);
      expect((await db.unfinishedThreadById('a'))?.followupDueAt, isNull);
      expect((await db.unfinishedThreadById('b'))?.followupScheduled, isTrue);
    },
  );

  test(
    'ordinary post-turn accepts a titleless closure without a second call',
    () async {
      for (final key in [
        'daily_continuity_enabled',
        'memory_fading_enabled',
        'memory_consolidation_enabled',
        'relationship_continuity_enabled',
        'personality_learning_enabled',
        'post_turn_queue_enabled',
      ]) {
        await db.setSetting(key, '0');
      }
      await add('news', 'news.update');
      await add('book', 'book.progress');
      final origin = DateTime.now().subtract(const Duration(minutes: 2));
      final previous = ChatMessage(
        id: 'prior',
        role: 'assistant',
        content: '确实公布了，我刚才看漏了。',
        createdAt: origin,
      );
      final user = ChatMessage(
        id: 'current',
        role: 'user',
        content: '你现在信了吧哈哈。',
        createdAt: origin.add(const Duration(seconds: 1)),
      );
      final reply = ChatMessage(
        id: 'reply',
        role: 'assistant',
        content: '信啦，饶我一回。',
        createdAt: origin.add(const Duration(seconds: 2)),
      );
      for (final item in [previous, user, reply]) {
        await db.insertMessage(item);
      }
      var calls = 0;
      var sent = '';
      final client = DeepSeekClient(
        client: MockClient((request) async {
          calls++;
          sent = jsonEncode(jsonDecode(request.body)['messages']);
          final result = {
            'threads': [
              {'action': 'resolve', 'thread_id': 'news'},
              {
                'action': 'open',
                'topic_key': 'news.update',
                'title': '重复',
                'detail': '旧疑点',
              },
            ],
            'thoughts': [
              {
                'drive': 'curiosity',
                'topic_key': 'news.update',
                'text': '还想问这条消息是真的吗',
              },
            ],
            'memories': [],
            'relationship_events': [],
            'desire_pulses': {},
          };
          return http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {'content': jsonEncode(result)},
                  'finish_reason': 'stop',
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      try {
        await MemoryExtractor(
          db: db,
          client: client,
          desireEngine: DesireEngine(db),
        ).extractFromTurn(user: user, assistant: reply);
      } finally {
        client.close();
      }
      expect(calls, 1);
      expect(sent, contains(previous.content));
      expect(sent, contains('双方已经接受同一个结论'));
      expect((await db.unfinishedThreadById('news'))?.status, 'resolved');
      expect((await db.activeUnfinishedThreads()).single.id, 'book');
      expect(await db.thoughtsByTopic('news.update'), isEmpty);
    },
  );
}
