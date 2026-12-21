import 'dart:io';
import 'dart:typed_data';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/memory/local_semantic_index.dart';
import 'package:ai_companion_localfirst/core/memory/original_recall.dart';
import 'package:ai_companion_localfirst/core/memory/recall_provider.dart';
import 'package:ai_companion_localfirst/core/memory/turn_recall_trace.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Ranking extends QwenRecallClient {
  _Ranking(this.score) : super('invalid.example', 'offline');
  final double Function(String) score;

  @override
  Future<Float32List> embedQuery(String text, Duration budget) async =>
      Float32List(1024)..[0] = 1;

  @override
  Future<List<Float32List>> embed(List<String> texts, Duration budget) async =>
      [for (final _ in texts) Float32List(1024)..[0] = 1];

  @override
  Future<List<double>> rank(String query, List<String> texts, Duration budget) async =>
      texts.map(score).toList();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  final now = DateTime(2026, 1, 1, 18);
  final start = DateTime(2025, 12, 30, 9);
  late AppDatabase db;
  late Directory dir;
  late TurnRecallTrace trace;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('r12-passages-');
    db = await AppDatabase.simulation(databaseFactoryFfi, LocalSemanticIndex(
      enabled: true,
      encoder: (texts) async => [
        for (final text in texts) Float32List(512)..[text.contains('船票') ? 0 : 1] = 1,
      ],
    ));
  });
  tearDown(() async {
    await db.close();
    await dir.delete(recursive: true);
  });

  Future<void> pair(int minute, String content, {String answer = '收到了'}) async {
    final at = start.add(Duration(minutes: minute));
    await db.insertMessage(ChatMessage(id: 'u$minute', role: 'user', content: content, createdAt: at));
    await db.insertMessage(ChatMessage(id: 'a$minute', role: 'assistant',
        content: answer, createdAt: at.add(const Duration(seconds: 1))));
  }

  Future<String> search(String query, {_Ranking? cloud, Set<String> skip = const {}}) async {
    trace = TurnRecallTrace();
    final options = OriginalRequest.exam(qwen: cloud != null,
        cachePath: '${dir.path}/${cloud == null ? "local" : "cloud"}.db',
        check: () {}, show: (_) {});
    return OriginalRecall(db, options, trace, connect: () async => cloud!)
        .search(query: query, now: now, recent: [], excluded: skip, factSources: {}, alreadyQuoted: {});
  }

  Map<String, Object?> candidate(int minute) => trace.originalCandidates.singleWhere(
      (row) => (row['source_turn'] as List).first['message_id'] == 'u$minute');

  test('R12 shared action words do not evict a strong rerank winner', () async {
    await pair(0, '小敏从我这拿了300，说下周归还');
    for (final person in ['小宇', '阿明', '小梦'].indexed) {
      await pair(person.$1 + 1, '${person.$2}的借款金额是500');
    }
    final result = await search('小敏的借款金额是多少？',
        cloud: _Ranking((text) => text.contains('小敏') ? .98 : .10));
    expect(result.split('[REAL_USER_HISTORY')[1], contains('小敏'));
    expect(candidate(0)['final_rank'], 1);
    expect(candidate(0)['retrieval_rank'], 1);
    final omitted = trace.originalCandidates.singleWhere((row) => row['final_rank'] == null);
    expect(omitted['excluded_reason'], 'excerpt_limit');
  });

  test('R12 an action can still break a near tie for the same person', () async {
    await pair(0, '小敏找我借了五百，说下周前还');
    await pair(1, '小敏答应请客吃饭，还没兑现');
    final result = await search('小敏的借款情况呢？',
        cloud: _Ranking((text) => text.contains('请客') ? .92 : .91));
    expect(result.split('[REAL_USER_HISTORY')[1], contains('五百'));
    expect(candidate(0)['retrieval_rank'], 2);
    expect(candidate(0)['final_rank'], 1);
    expect(candidate(1)['final_rank'], 2);
  });

  test('R12 local recall keeps an elliptical correction with the actual statement', () async {
    await pair(0, '船票座位编号是G471');
    await pair(1, '说错了，是 M582');
    final result = await search('船票座位编号是多少？');
    expect(result, contains('G471'));
    expect(result, contains('M582'));
    expect(candidate(1)['adjacent'], isTrue);
    expect(candidate(1)['final_rank'], 2);
    expect(await search('船票座位编号是多少？', skip: {'u1'}), isNot(contains('M582')));
    expect(await search('船票座位编号是多少？', skip: {'u0'}), isEmpty);
  });

  test('R12 the last excerpt has room for a correction even when two other hits lead', () async {
    await pair(0, '船票座位编号是S001${'甲' * 180}', answer: '长' * 100);
    await pair(10, '船票座位编号是S002${'乙' * 180}', answer: '长' * 100);
    await pair(20, '船票座位编号是G471');
    await pair(21, '说错了，是M582');
    final result = await search('船票座位编号是多少？', cloud: _Ranking((text) =>
        text.contains('M582') ? .01 : text.contains('G471') ? .8 : .98));
    expect(result, contains('G471'));
    expect(result, contains('M582'));
    expect(trace.originalStatus?['selected'], 3);
    expect(candidate(21)['adjacent'], isTrue);
  });

  for (final variant in ['gap', 'topic', 'excluded']) {
    test('R12 a shorthand replacement cannot cross a $variant boundary', () async {
      await pair(0, '船票座位编号是G471');
      if (variant == 'excluded') await pair(1, '换个话题');
      await pair(variant == 'gap' ? 10 : 2,
          variant == 'topic' ? '说错了，快递是M582' : '说错了，是M582');
      final result = await search('船票座位编号是多少？',
          skip: variant == 'excluded' ? {'u1'} : {});
      expect(result, contains('G471'));
      expect(result, isNot(contains('M582')));
    });
  }

  test('R12 equal wording on two days retains both dated source identities', () async {
    await pair(0, '今天去了星海公园');
    await pair(1440, '今天去了星海公园');
    final result = await search('12月30日到1月1日说过哪些星海公园的事？');
    expect(result, contains('[REAL_USER_HISTORY 2025-12-30 09:00]'));
    expect(result, contains('[REAL_USER_HISTORY 2025-12-31 09:00]'));
    expect(RegExp('今天去了星海公园').allMatches(result), hasLength(2));
    expect([candidate(0)['final_rank'], candidate(1440)['final_rank']], unorderedEquals([1, 2]));
  });
}
