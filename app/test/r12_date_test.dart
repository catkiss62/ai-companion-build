import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../lib/core/database/app_database.dart';
import '../lib/core/history/conversation_history_reader.dart';
import '../lib/core/memory/local_semantic_index.dart';
import '../lib/core/memory/original_policy.dart';
import '../lib/core/memory/original_recall.dart';
import '../lib/core/memory/recall_provider.dart';
import '../lib/core/memory/turn_recall_trace.dart';
import '../lib/core/models/chat_message.dart';
import '../lib/core/models/message_attachment.dart';

class _DateClient extends QwenRecallClient {
  _DateClient() : super('invalid.example', 'mock');
  @override
  Future<Float32List> embedQuery(String text, Duration budget) async =>
      Float32List(1024)..[0] = 1;
  @override
  Future<List<Float32List>> embed(List<String> texts, Duration budget) async =>
      [for (final _ in texts) Float32List(1024)..[0] = 1];
  @override
  Future<List<double>> rank(String query, List<String> texts, Duration budget) async =>
      [for (final s in texts) s.contains('聚餐') ? .98 : .05];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  final today = DateTime(2026, 1, 1, 18);
  final yesterday = DateTime(2025, 12, 31);
  final morning = DateTime(2025, 12, 31, 9);
  final evening = DateTime(2025, 12, 31, 19);
  late AppDatabase db;
  late Directory dir;
  late String path;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('r12-day-');
    path = '${dir.path}/derived.db';
    db = await AppDatabase.simulation(databaseFactoryFfi,
        LocalSemanticIndex(enabled: true, encoder: (texts) async =>
            [for (final t in texts) Float32List(512)..[t.contains('聚餐') ? 0 : 1] = 1]));
  });
  tearDown(() async {
    await db.close();
    await dir.delete(recursive: true);
  });
  Future<void> say(String id, String text, DateTime at) => db.insertMessage(
      ChatMessage(id: id, role: 'user', content: text, createdAt: at));
  Future<String> recall(String q, {bool cloud = false, Set<String> exclude = const {}}) =>
      OriginalRecall(db, OriginalRequest.exam(qwen: cloud, cachePath: path,
          check: () {}, show: (_) {}), TurnRecallTrace(), connect: () async => _DateClient())
          .search(query: q, now: today, recent: const [], excluded: exclude,
              factSources: {}, alreadyQuoted: {});
  Future<String> byDay(String q, {Set<String> exclude = const {}}) =>
      ConversationHistoryReader(db).recallDay(yesterday,
          anchor: today, query: q, excludedMessageIds: exclude);

  test('R12 speech hour and event hour remain separate in both recall modes and day excerpts', () async {
    await say('early', '晚上聚餐的时间定在七点半，海湾餐厅', morning);
    await say('late', '快递到了', evening);
    await say('midnight', '晚上聚餐，换到林间餐厅', DateTime(2026, 1, 1));
    await say('future', '晚上聚餐，换到山顶餐厅', DateTime(2026, 1, 1, 20));
    for (final q in ['昨天说的晚上聚餐时间是几点', '昨天上午我说的晚上聚餐时间是几点？']) {
      final window = SpokenWindow.parse(q, today)!;
      expect(window.contains(morning), isTrue);
      expect(window.contains(evening), !q.contains('上午'));
      expect(window.topic, contains('晚上聚餐'));
      for (final result in [await recall(q), await recall(q, cloud: true), await byDay(q)]) {
        expect(result, contains('海湾餐厅'));
        expect(result, isNot(contains('林间餐厅')));
      }
    }
    const night = '昨天晚上说的聚餐时间是几点？';
    expect(SpokenWindow.parse(night, today)!.from, DateTime(2025, 12, 31, 18));
    for (final result in [await recall(night), await recall(night, cloud: true), await byDay(night)]) {
      expect(result, isNot(contains('海湾餐厅')));
    }
    const current = '今天说的晚上聚餐时间是几点？';
    for (final result in [await recall(current), await byDay(current)]) {
      expect(result, contains('林间餐厅'));
      expect(result, isNot(contains('山顶餐厅')));
    }
  });

  test('R12 an old false stop flag is rechecked, but an excluded refusal cannot act', () async {
    await say('due', '小夜灯快递明天到驿站', morning);
    expect(await recall('下班了'), contains('小夜灯'));
    await say('mute', '今天所有事都不要再提醒我', DateTime(2026, 1, 1, 8));
    expect(await recall('下班了'), isEmpty);
    final cache = await databaseFactoryFfi.openDatabase(path);
    try {
      expect(await cache.rawUpdate("UPDATE postings SET stop=0 WHERE kind='' AND stop=1"), 1);
    } finally {
      await cache.close();
    }
    expect(await recall('下班了'), isEmpty);
    expect(await recall('下班了', exclude: {'mute'}), contains('小夜灯'));
  });

  test('R12 a one-day refusal expires and a named opt-out leaves unrelated plans open', () async {
    for (final text in ['今天所有事都别提醒我', '今天所有事都不要提醒我', '今天都不要再提醒我']) {
      expect(MentionDate.closesPrior(text), isTrue);
      final records = [
        (text: '小夜灯快递明天到驿站', at: morning),
        (text: '蓝牙耳机快递后天到驿站', at: evening),
        (text: text, at: DateTime(2026, 1, 1, 8)),
      ];
      expect(MentionDate.openToday(records, today), isEmpty);
      expect(MentionDate.openToday(records, DateTime(2026, 1, 2)), [1]);
    }
    await say('lamp', '小夜灯快递明天到驿站', morning);
    await say('buds', '蓝牙耳机快递明天到驿站', evening);
    await say('mute', '小夜灯快递不要再提醒我', DateTime(2026, 1, 1, 9));
    final result = await recall('下班了');
    expect(result, isNot(contains('小夜灯')));
    expect(result, contains('蓝牙耳机'));
  });

  for (final caption in ['', '这是别人的票']) {
    test('R12 cropped screenshot keeps its source outside OCR, caption=$caption', () async {
      final image = MessageAttachment(
        id: 'photo', messageId: 'shot', kind: 'image',
        originalPath: 'o', thumbnailPath: 't', mimeType: 'image/png',
        byteSize: 4, width: 2, height: 2, source: 'gallery', createdAt: morning,
        visionStatus: 'completed', visionSummary: '${'水面' * 340}图内引文：“我的船票座位编号是M518”',
      );
      await db.insertMessageWithAttachments(ChatMessage(id: 'shot', role: 'user',
          content: caption, createdAt: morning, attachments: [image]), [image]);
      const q = '昨天说过的船票座位编号是什么？';
      final excerpt = (await byDay(q)).split('[消息 shot').last;
      expect(excerpt, contains('用户发送的附件'));
      expect(excerpt, contains('视觉模型观察'));
      expect(excerpt, contains('M518'));
      expect(excerpt.indexOf('视觉模型观察'), lessThan(excerpt.indexOf('M518')));
      expect(excerpt, isNot(contains('水面' * 150)));
      expect(excerpt.contains('REAL_USER_HISTORY'), caption.isNotEmpty);
      if (caption.isNotEmpty) expect(excerpt, contains(caption));
      expect(await byDay(q, exclude: {'shot'}), isNot(contains('M518')));
      expect(await recall(q), isNot(contains('M518')));
    });
  }
}
