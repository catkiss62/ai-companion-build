import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/features/video/video_records.dart';
import 'package:ai_companion_localfirst/features/video/video_review_time.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test('spoken and typed anchors preserve order, units and corrections', () {
    for (final text in ['4分14', '4分14秒', '四分十四', '四分十四秒',
      '第四分十四秒', '4分十四', '四分一四', '4:14', '时间：4：14', '254秒']) {
      expect(videoPositionMs(text), 254000, reason: text);
    }
    expect(videoPositionMs('十四秒'), 14000);
    expect(videoReviewTimes('看4分14').reviewAt, 254000);
    expect(videoReviewTimes('你看十四秒').reviewAt, 14000);
    expect(videoPositionMs('第二分钟半'), 150000);
    expect(videoPositionMs('1分05.25秒'), 65250);
    expect(videoPositionsMs('37秒和4:14，还有四分十四'), [37000, 254000]);
    expect(videoPositionsMs('不是37秒，是四分十四'), [254000]);
    final focused = videoReviewTimes('37秒是开场，你再看看4分14秒的聊天框');
    expect(focused.positionsMs, [37000, 254000]);
    expect(focused.reviewAt, 254000);
    expect(videoPositionsMs('不是4:14，我说的是第三十七秒'), [37000]);
    for (final text in ['14', '在14那里', '我给它打4分', '四分之一', '4分60秒',
      '4分14元', '等14秒看看', '14秒后提醒我', '明天 08:30 看日出',
      '看一个4分14秒的视频', '倒计时14秒', '时长4分14', '这两条视频第14秒']) {
      expect(videoPositionMs(text), isNull, reason: text);
    }
    expect(videoShareFocusPoints('37秒、40秒、四分十四、5:45', 400000),
        [37000, 254000]);
    expect(videoShareFocusPoints('四分十四、37秒', 254000), [37000]);
    expect(videoShareFocusPoints('看结尾', 90000), [87500]);
    expect(videoShareFocusPoints('分别对比两个视频第26秒的结尾', 90000), isEmpty);
  });

  group('saved story lookup', () {
    late AppDatabase db;
    late VideoRecords records;
    final now = DateTime.now();
    const id = 'story1';
    setUp(() async {
      db = await AppDatabase.createForTesting(databaseFactoryFfi);
      records = VideoRecords(db);
      expect(await records.complete('', {
        'id': id, 'at': now.millisecondsSinceEpoch - 5000,
        'source': 'local', 'title': '故事海岸', 'filename': 'view.mp4',
        'durationMs': 281426, 'seconds': 281, 'reply': '已读完', 'followup': false,
      }, [
        '开场请求', '无关的礼物', '无关的过场', '街上混乱', '末尾的同一句请求',
      ], [
        '[0:37 起] 请记住我\n画面采样（毫秒）：14080',
        '普通画面\n画面采样（毫秒）：114080',
        '[2:14 起] 转场\n画面采样（毫秒）：141580',
        '广告牌上的数字是14',
        '[4:14 起] 请记住我',
      ]), isTrue);
    });
    tearDown(() async => db.closeForTesting());

    test('minute lookup and one fresh frame request have independent gates', () async {
      final visual = <int>[];
      Future<String> ask(String q) => records.chatContext(q, now,
          onReviewTarget: (_, ms, _) => visual.add(ms));
      for (final t in ['4分14秒', '四分十四', '4:14']) {
        final answer = await ask('刚才视频${t}的字幕写了什么？');
        expect(answer, contains('末尾的同一句请求'));
        expect(answer, isNot(contains('开场请求')));
      }
      expect(await ask('刚才视频4分14发生了什么？'), contains('末尾的同一句请求'));
      final pair = await ask('刚才视频37秒和四分十四这两段是同一句话');
      expect(pair, contains('开场请求'));
      expect(pair, contains('末尾的同一句请求'));
      expect(pair, isNot(contains('无关的礼物')));
      expect(visual, isEmpty);
      final reread = await ask('再看《故事海岸》37秒和4分14的屏幕');
      expect(reread, contains('末尾的同一句请求'));
      expect(visual, [37000]);
      expect(await ask('再看《故事海岸》4分41.426秒'), contains('该时间点没有已保存的资料'));
      expect(visual, [37000]);
    });

    test('a timestamp modifying 那段 is not an unknown video title', () async {
      await VideoRecords.linkTurn(await db.database, id, 'prior',
          now.millisecondsSinceEpoch - 100);
      Future<String> ask(String q) => records.chatContext(q, now, previousMessageId: 'prior');
      for (final q in [
        '你再看看4分14秒那段', '四分十四那段发生了什么', '37秒和4分14那段是呼应',
        '刚才视频37秒和四分十四这两个地方', '再看37秒和4:14',
      ]) {
        expect(await ask(q), contains('末尾的同一句请求'), reason: q);
      }
      expect(await ask('回看没找到的海边四分十四'), isNot(contains('末尾的同一句请求')));
    });

    test('sampling metadata never counts as a topical match', () async {
      final context = await records.chatContext('14', now, handle: id);
      expect(context, contains('广告牌上的数字是14'));
      expect(context, isNot(contains('无关的礼物')));
      expect(context, isNot(contains('无关的过场')));
      expect(context, isNot(contains('开场请求')));
    });

    test('two user timestamps remain one source-bound correction after retries', () async {
      const quote = '37秒是甲请求乙，四分十四是乙请求甲，正好互换';
      final user = ChatMessage(id: 'u', role: 'user', createdAt: now, content: quote);
      final reply = ChatMessage(id: 'r', role: 'assistant',
          createdAt: now.add(const Duration(seconds: 1)), content: '原来是这样。');
      final created = await db.createGenerationTurn(user: user,
          assistantMessageId: reply.id, model: 'test', reasoningEffort: 'high');
      final job = (await db.claimGenerationJob(created.id))!;
      expect(await db.completeGenerationJobIfCurrent(jobId: job.id, runToken: job.runToken,
          assistant: reply, commitVideoTurn: (txn) => VideoRecords.linkTurn(
              txn, id, reply.id, reply.createdAt.millisecondsSinceEpoch)), isTrue);
      final capture = await records.captureDiscussion(user.id, reply.id);
      expect(capture, isNotNull);
      for (var i = 0; i < 2; i++) {
        await records.saveDiscussion({
          'video_id': id, 'kind': 'correction', 'text': '模型擅自猜测的内容',
          'user_quote': quote, 'time_quote': '假造的15秒',
        }, capture);
      }
      final header = jsonDecode((await db.getSetting('${VideoRecords.headers}$id'))!) as Map;
      final note = (header['dialogue_notes'] as List).single as Map;
      expect(note['time_ms'], 37000);
      expect(note['times_ms'], [37000, 254000]);
      expect(note['origin'], 'user');
      expect(await records.dialogueNotes(id), ['用户补充 · 0:37、4:14 · $quote']);
    });
  for (final q in [
    '刚才视频37秒已经懂了，你再看看4分14秒的聊天框',
    '刚才视频37秒已经懂了，4分14秒的聊天框你再看看',
    '刚才视频37秒是开场，帮我看4分14的聊天框',
  ]) {
    test('review target $q', () async {
      final visual = <int>[];
      final text = await records.chatContext(q, now,
        onReviewTarget: (h, ms, scope) => visual.add(ms));
      expect(text, contains('开场请求'));
      expect(text, contains('末尾的同一句请求'));
      print('AUD612 target=$q visual=$visual');
    });
  }
  for (final quote in [
    '37秒是甲请求乙，四分十四是乙请求甲，正好互换',
    '37秒是甲请求乙。四分十四是乙请求甲，正好互换',
    '37秒她说别忘了我，4分14他也说了同一句',
    '37秒群友说别忘了我，4分14是这样吗？',
  ]) {
    test('bind both parts $quote', () async {
      final user = ChatMessage(id: 'u', role: 'user', createdAt: now, content: quote);
      final reply = ChatMessage(id: 'r', role: 'assistant',
          createdAt: now.add(const Duration(seconds: 1)), content: '原来是这样。');
      final created = await db.createGenerationTurn(user: user,
          assistantMessageId: reply.id, model: 'test', reasoningEffort: 'high');
      final job = (await db.claimGenerationJob(created.id))!;
      expect(await db.completeGenerationJobIfCurrent(jobId: job.id, runToken: job.runToken,
          assistant: reply, commitVideoTurn: (txn) => VideoRecords.linkTurn(
              txn, id, reply.id, reply.createdAt.millisecondsSinceEpoch)), isTrue);
      final capture = await records.captureDiscussion(user.id, reply.id);
      expect(capture, isNotNull);
      await records.saveDiscussion({
        'video_id':id,'kind':'correction','user_quote':quote,'text':'不得覆盖用户原话',
      }, capture);
      print('AUD612 said=$quote kept=${(await records.dialogueNotes(id)).length}');
    });
  }
  for (final minute in [null,4]) {
    test('proof accepts quoted evidence from minute=$minute', () async {
      final material = await records.chatContext('4分14的字幕', now, handle:id, minute:minute);
      expect(material, contains('请记住我'));
      final accepted=VideoRecords.discussed(
        '又念起了同一句话。<video_discussed>{"id":"story1","quote":"请记住我","reply_quote":"又念起了同一句话"}</video_discussed>',
        material,
      ); print('AUD612 evidence minute=$minute usable=$accepted');
    });
  }
  });
}
