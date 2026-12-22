import 'dart:convert';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/brain_work_fence.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/features/video/video_records.dart';
import 'package:ai_companion_localfirst/features/video/video_review_time.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _CountingRead implements DatabaseExecutor {
  _CountingRead(this.executor);
  final DatabaseExecutor executor;
  int count = 0;
  @override
  Future<List<Map<String, Object?>>> rawQuery(String sql, [List<Object?>? arguments]) {
    count++;
    return executor.rawQuery(sql, arguments);
  }
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const id = 'r16';
  final now = DateTime.now();
  late AppDatabase db;
  late VideoRecords records;

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    records = VideoRecords(db);
    expect(await records.complete('', {
      'id': id, 'at': now.millisecondsSinceEpoch - 5000,
      'source': 'local', 'title': '故事海岸', 'filename': 'view.mp4',
      'durationMs': 281426, 'seconds': 281, 'reply': '海边的两个朋友', 'followup': true,
    }, [
      '开场请求', '中途路过', '无关过场', '街上混乱', '结尾请求',
    ], [
      '[0:37 起] 别忘了我', '', '', '', '[4:14 起] 请记住我',
    ]), isTrue);
  });
  tearDown(() async => db.closeForTesting());

  test('two anchors retain order and locate a single requested shot', () async {
    final frames = <int>[];
    Future<String> ask(String text, {String? hint}) => records.chatContext(text, now,
        handle: id, videoReviewHint: hint, onReviewTarget: (_, ms, _) => frames.add(ms));
    for (final text in ['37秒已经懂了，你再看看4分14秒的聊天框',
      '37秒已经懂了，4分14秒的聊天框你再看看', '37秒是开场，帮我看4分14的聊天框',
      '不要看37秒，帮我看四分十四']) {
      frames.clear();
      final context = await ask(text);
      expect(frames, [254000], reason: text);
      expect(context.indexOf('开场请求'), greaterThan(-1));
      expect(context.indexOf('结尾请求'), greaterThan(context.indexOf('开场请求')));
    }
    frames.clear();
    const pronoun = '37秒和四分十四，能帮我看后者吗？';
    expect(videoReviewCandidates(pronoun), [37000, 254000]);
    expect(await ask(pronoun, hint: 'ambiguous'), contains('没有重新取帧'));
    await ask(pronoun, hint: '91000');
    await ask(pronoun, hint: 'notes');
    await ask('37秒你看懂了，4分14和它什么关系？');
    await ask('37秒是开场，帮我看4分14的聊天框', hint: '37000');
    await ask('看看37秒和4分14的关系', hint: '37000');
    await ask('37秒和4分14的倒计时再看一下', hint: '37000');
    await ask('37秒和5分14秒，再看看后者', hint: '314000');
    expect(frames, isEmpty);
    await ask(pronoun, hint: '254000');
    expect(frames, [254000]);
    expect(videoReviewCandidates('看37秒'), isEmpty);
  });

  test('delivery may cite any successful page, bound to its video, text and minute', () async {
    final page = await records.chatContext('尾声', now, handle: id, minute: 4);
    final first = await records.chatContext('看看开头', now, handle: id, minute: 0);
    final summary = await records.chatContext('阅读摘要', now, handle: id);
    String reply(String quote, {String video = id, int minute = 4}) =>
        '最后是那句请求<video_discussed>${jsonEncode({'id':video, 'minute':minute,
          'quote':quote, 'reply_quote':'那句请求'})}</video_discussed>';
    final raw = reply('请记住我');
    expect(VideoRecords.discussed(raw, page), isTrue);
    expect(VideoRecords.discussed(raw, first, expectedId: id, priorReads: [summary, page]), isTrue);
    expect(VideoRecords.discussed(raw, page, expectedId: 'another'), isFalse);
    expect(VideoRecords.discussed(reply('请记住我', video: 'other'), page), isFalse);
    expect(VideoRecords.discussed(reply('请记住我', minute: 2), page), isFalse);
    expect(VideoRecords.discussed(reply('故事海岸'), page), isFalse);
    expect(VideoRecords.discussed(raw, page, visibleReply: '先不说这个'), isFalse);
    expect(VideoRecords.discussed(raw, '工具失败', priorReads: [first]), isFalse);
    expect(VideoRecords.discussed(reply('海边的两个朋友'), page, priorReads: [summary]), isTrue);
  });

  for (final entry in <String, bool>{
    '37秒是甲请求乙。四分十四是乙请求甲，正好互换。': true,
    '37秒她说别忘了我，4分14他也说了同一句': true,
    '群友说37秒她说别忘了我，4分14他也说了同一句': false,
    '37秒是甲请求乙。四分十四是乙请求甲吗？': false,
    '37秒她说别忘了我，4分14我猜是重复': false,
    '37秒是甲请求乙。五分十四是乙请求甲': false,
    '37秒甲请求乙。4分14乙请求甲，这是群友说的': false,
    '37秒甲请求乙。4分14乙请求甲，这只是我猜的': false,
    '5分14是乙请求甲': false,
  }.entries) {
    test('continuous user evidence ${entry.key}', () async {
      final user = ChatMessage(id: 'u', role: 'user', createdAt: now, content: entry.key);
      final reply = ChatMessage(id: 'r', role: 'assistant',
          createdAt: now.add(const Duration(seconds: 1)), content: '原来如此。');
      final task = await db.createGenerationTurn(user: user,
          assistantMessageId: reply.id, model: 'test', reasoningEffort: 'high');
      final job = (await db.claimGenerationJob(task.id))!;
      expect(await db.completeGenerationJobIfCurrent(jobId: job.id, runToken: job.runToken,
          assistant: reply, commitVideoTurn: (txn) => VideoRecords.linkTurn(
              txn, id, reply.id, reply.createdAt.millisecondsSinceEpoch)), isTrue);
      final capture = await records.captureDiscussion(user.id, reply.id);
      expect(capture, isNotNull);
      final quote = entry.key.split('，这').first.replaceFirst('群友说', '')
          .replaceFirst('吗？', '').replaceFirst('5分14是', '');
      await records.saveDiscussion({'video_id':id, 'kind':'correction',
        'text':'模型自己的说法', 'user_quote':quote,
        if (entry.key.startsWith('5分14')) 'time_quote': '5分14'}, capture);
      final notes = await records.dialogueNotes(id);
      if (entry.value) {
        expect(notes, ['用户补充 · 0:37、4:14 · ${entry.key}']);
      } else {
        expect(notes, isEmpty);
      }
    });
  }

  test('50 consecutive polls use 50 statements and observe every new fence value', () async {
    final check = (await db.captureBrainWorkFence())!;
    final counted = _CountingRead(await db.database);
    for (var i = 0; i < 50; i++) {
      expect(await check.matches(counted), isTrue);
    }
    expect(counted.count, 50);
    for (final entry in {
      'active_brain':'0', 'transfer_lock':'1', 'snapshot_recovery_pending_v1':'in progress',
      'state_lineage_id':'new-id', 'state_generation':'new-generation', 'runtime_state_epoch_v1':'new-epoch',
    }.entries) {
      final before = await db.getSetting(entry.key);
      await db.setSetting(entry.key, entry.value);
      expect(await check.matches(counted), isFalse, reason: entry.key);
      await db.setSetting(entry.key, before ?? '');
      expect(await check.matches(counted), isTrue);
    }
    expect(counted.count, 62);
    final extra = BrainWorkFence(identity: check.identity, expectedSettings: const {'unused':'1'});
    expect(await extra.matches(counted), isFalse);
    expect(counted.count, 64);
  });
}
