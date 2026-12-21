import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../lib/core/database/app_database.dart';
import '../lib/core/memory/local_semantic_index.dart';
import '../lib/core/memory/original_recall.dart';
import '../lib/core/memory/recall_provider.dart';
import '../lib/core/memory/turn_recall_trace.dart';
import '../lib/core/models/chat_message.dart';
import '../lib/core/models/world_book_turn_context.dart';

class _CapturedQuery extends QwenRecallClient {
  _CapturedQuery() : super('unused.invalid', 'mock');
  final embedded = <String>[];
  final ranked = <String>[];
  final passages = <String>[];
  Future<void> Function()? onQuery;

  @override
  Future<Float32List> embedQuery(String text, Duration budget) async {
    embedded.add(text);
    await onQuery?.call();
    return Float32List(1024)..[0] = 1;
  }

  @override
  Future<List<Float32List>> embed(List<String> texts, Duration budget) async {
    passages.addAll(texts);
    return [for (final _ in texts) Float32List(1024)..[0] = 1];
  }

  @override
  Future<List<double>> rank(String query, List<String> texts, Duration budget) async {
    ranked.add(query);
    passages.addAll(texts);
    return [for (final text in texts)
      query.contains('雾港') && text.contains('船长') ? .97 : .01];
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  final now = DateTime(2026, 5, 15, 12);
  late AppDatabase db;
  late Directory dir;
  late _CapturedQuery client;
  late List<String> local;
  late TurnRecallTrace trace;

  Future<ChatMessage> add(String id, String text, int seconds,
      {String role = 'user', bool fiction = false, bool proactive = false}) async {
    final m = ChatMessage(id: id, role: role, content: text, isProactive: proactive,
        createdAt: now.subtract(Duration(seconds: seconds)),
        worldBookContextJson: fiction
            ? const WorldBookTurnContext(roleplaySessionId: 'theatre').encode() : '');
    await db.insertMessage(m);
    return m;
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('r12-topic-');
    client = _CapturedQuery();
    trace = TurnRecallTrace();
    local = [];
    db = await AppDatabase.simulation(databaseFactoryFfi, LocalSemanticIndex(
        enabled: true, encoder: (texts) async {
      local.addAll(texts);
      return [for (final t in texts) Float32List(512)..[t.contains('雾港') ? 0 : 1] = 1];
    }));
    await add('old', '《雾港》结尾船长回家了', 90000);
    await add('old-reply', '收到', 89960, role: 'assistant');
  });
  tearDown(() async {
    await db.close();
    await dir.delete(recursive: true);
  });

  Future<String> find(List<ChatMessage> recent,
      {bool qwen = true, Set<String> blocked = const {}}) =>
      OriginalRecall(db, OriginalRequest.exam(qwen: qwen, cachePath: '${dir.path}/memo.db',
          check: () {}, show: (_) {}), trace, connect: () async => client)
          .search(query: recent.last.content, now: now, recent: recent,
              excluded: {'question', ...blocked}, factSources: {}, alreadyQuoted: {});

  for (final qwen in [true, false]) {
    test('R12 both encoders use only the unambiguous user title (qwen=$qwen)', () async {
      final recent = [
        await add('owner', '个人备注，聊聊《雾港》', 120),
        await add('answer', '上次说的故事啊。', 100, role: 'assistant'),
        await add('question', '后来呢', 0),
      ];
      expect(await find(recent, qwen: qwen), contains('船长回家'));
      const asked = '后来呢 雾港';
      if (qwen) {
        expect(client.embedded, [asked]);
        expect(client.ranked, [asked]);
        expect(client.passages.join(), isNot(contains('个人备注')));
        expect(local, isEmpty);
      } else {
        expect(local.first, asked);
        expect(client.embedded, isEmpty);
      }
      expect(trace.originalCandidates.single['lexical'], greaterThan(0));
    });
  }

  for (final reason in ['two titles', 'assistant only', 'untitled', 'new subject',
      'stale', 'blocked', 'withdrawn', 'edited', 'scene', 'proactive', 'reset', 'external']) {
    test('R12 follow-up keeps the original query on $reason', () async {
      final prior = await add('owner', switch (reason) {
        'two titles' => '《雾港》和《海边书店》',
        'assistant only' || 'untitled' => '只想谈这段私密故事',
        'external' => '转发：「我们说说《雾港》」',
        _ => '谈谈《雾港》',
      }, reason == 'stale' ? 7 * 3600 : 120);
      final reply = await add('answer', reason == 'assistant only' ? '是《雾港》吗？' : '嗯',
          100, role: 'assistant', proactive: reason == 'proactive');
      if (reason == 'scene') {
        // Prompt history already hides this row. It must still break continuity.
        await add('hidden', '临时场景', 75, fiction: true);
      }
      if (reason == 'reset') {
        await db.setSetting('conversation_context_reset_at',
            '${now.subtract(const Duration(seconds: 65)).millisecondsSinceEpoch}');
        await add('after', '另一个普通话题', 50);
      }
      final sql = await db.database;
      if (reason == 'withdrawn') {
        await sql.delete('messages', where: 'id=?', whereArgs: ['owner']);
      }
      if (reason == 'edited') {
        await sql.update('messages', {'source_revision': 1}, where: 'id=?', whereArgs: ['owner']);
      }
      final query = reason == 'new subject' ? '那台电脑后来怎么样了' : '后来呢';
      final last = await add('question', query, 0);
      await find([prior, reply, last], blocked: reason == 'blocked' ? {'owner'} : {});
      expect(client.embedded, [query]);
      expect(client.ranked, [query]);
    });
  }

  test('R12 withdrawing the source after embedding blocks re-ranking with its title', () async {
    final recent = [
      await add('owner', '聊聊《雾港》', 120),
      await add('question', '后来呢', 0),
    ];
    client.onQuery = () async {
      await (await db.database).delete('messages', where: 'id=?', whereArgs: ['owner']);
    };
    await expectLater(find(recent), throwsA(isA<RecallFailure>()));
    expect(client.embedded, ['后来呢 雾港']);
    expect(client.ranked, isEmpty);
    expect(trace.originalCandidates, isEmpty);
  });
}
