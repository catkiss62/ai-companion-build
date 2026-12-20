import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/desire/proactive_topic_evidence.dart';
import 'package:ai_companion_localfirst/core/memory/memory_grounding_policy.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/memory_item.dart';
import 'package:ai_companion_localfirst/core/models/world_book_turn_context.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  final start = DateTime(2026, 11, 12, 23);
  final now = DateTime(2026, 11, 18, 18);
  final seed = MemoryItem(
    id: 'old-progress',
    kind: 'event',
    content: '用户看电视剧潮汐邮局到第十集',
    importance: .7,
    createdAt: start,
    updatedAt: now,
    lastEvidenceAt: start,
    evidenceTimeKnown: true,
    actorKey: 'user',
    factState: 'ongoing',
    sourceUserMessageId: 'progress',
  );

  setUp(
    () async => db = await AppDatabase.createForTesting(databaseFactoryFfi),
  );
  tearDown(() => db.closeForTesting());

  Future<void> say(
    String id,
    String text,
    int minutes, {
    String role = 'user',
    bool fiction = false,
  }) => db.insertMessage(
    ChatMessage(
      id: id,
      role: role,
      content: text,
      createdAt: start.add(Duration(minutes: minutes)),
      worldBookContextJson: fiction
          ? const WorldBookTurnContext(roleplaySessionId: 'fiction').encode()
          : '',
    ),
  );

  Future<({String prompt, bool completed})> recall({
    bool withSeed = true,
  }) async {
    final fence = (await db.captureBrainWorkFence(
      settingKeys: ['conversation_context_reset_at'],
    ))!;
    return ProactiveTopicEvidence(db).read(
      fence: fence,
      cue: '《潮汐邮局》看到第十集',
      now: now,
      seed: withSeed ? seed : null,
      namedQuestion: !withSeed,
    );
  }

  test(
    'old progress follows a bare completion using source time and ordinary chat',
    () async {
      await say('progress', '《潮汐邮局》现在在第十集', 0);
      await say('finish', '看完了，结尾挺意外', 93);
      final evidence = await recall();
      expect(evidence.completed, isTrue);
      expect(evidence.prompt, contains('看完了，结尾挺意外'));
      expect(evidence.prompt, contains('2026-11-13T00:33'));
      expect(evidence.prompt, contains('REAL_USER_HISTORY'));
      expect((await recall(withSeed: false)).completed, isTrue);
      expect(await (await db.database).query('memory_items'), isEmpty);
    },
  );

  test('quotes from another speaker cannot complete the owner’s ongoing topic', () async {
    await say('progress', '《潮汐邮局》现在在第十集', 0);
    const quoted = '群友小李说“我把《潮汐邮局》看完了”';
    expect(ProactiveTopicEvidence.progressIn(quoted, viewing: true), isNull);
    await say('quote', quoted, 5);
    await say('bare', '看完了', 6);
    await say('forward', '群友小李：我喜欢这部剧，我把《潮汐邮局》看完了', 7);
    final evidence = await recall();
    expect(evidence.completed, isFalse);
    expect(evidence.prompt, isNot(contains('看完了')));
    final fence = (await db.captureBrainWorkFence(
      settingKeys: ['conversation_context_reset_at'],
    ))!;
    final recent = await ProactiveTopicEvidence(db).recentUserQuotes(
      fence: fence, now: start.add(const Duration(minutes: 10)),
    );
    expect(recent.map((m) => m.id), ['progress', 'bare']);
    await say('mine', '群友小李说“我还没看到结局”，我把《潮汐邮局》看完了', 11);
    final done = await recall();
    expect(done.completed, isTrue);
    expect(done.prompt, contains('我把《潮汐邮局》看完了'));
    expect(done.prompt, isNot(contains('群友')));
  });

  test(
    'named draft finds a bare completion across episode updates and one aside',
    () async {
      await say('title', '接着看潮汐邮局咯', 0);
      await say('earlier-episode', '第八集了', 4);
      await say('aside', '新靠垫已经摆好了', 7);
      await say('later-episode', '一集还挺长的，现在在第十集，明天再打游戏', 101);
      await say('finish', '看完了，结尾很意外', 194);
      final evidence = await recall(withSeed: false);
      expect(evidence.completed, isTrue);
      expect(evidence.prompt, contains('现在在第十集'));
      expect(evidence.prompt, contains('看完了，结尾很意外'));
      expect(evidence.prompt, isNot(contains('新靠垫')));
    },
  );

  test('older events and multi-title summaries cannot reopen a finished series', () async {
    await say('progress', '《潮汐邮局》看到第十集', 0);
    await say('finish', '全剧看完了', 20);
    await say('recap', '上周《潮汐邮局》我才看到第十集', 1500);
    await say('multi', '《潮汐邮局》和《海边书店》都看到过第十集', 1510);
    await say('plain-recap', '看过的顺序是海边书店→潮汐邮局→冬日小屋，这几个都是二刷', 1511);
    expect((await recall()).completed, isTrue);
    await say('restart', '之前看完过《潮汐邮局》，现在二刷到第三集了', 1520);
    expect((await recall()).prompt, contains('"status":"ongoing"'));
  });

  test('only a user can supply progress after an assistant changes titles', () async {
    await say('progress', '《潮汐邮局》看到第十集', 0);
    await say('question', '那《海边书店》看完了吗？', 10, role: 'assistant');
    await say('answer', '看完了', 11);
    expect((await recall()).completed, isFalse);
    await say('explicit', '《潮汐邮局》全剧也看完了', 12);
    expect((await recall()).completed, isTrue);
  });

  test('a later report can date an earlier event without moving completion backwards', () async {
    await say('progress', '《潮汐邮局》看到第十集', 0);
    await say('finish', '全剧看完了', 75);
    await say('yesterday', '《潮汐邮局》昨天才看到第十集', 110);
    final result = await recall();
    expect(result.completed, isTrue);
    expect(result.prompt, contains('"event_day":"2026-11-12"'));
  });

  test('unfinished modifiers, reported speech and explicit corrections preserve progress', () async {
    TopicProgress? progress(String words) =>
        ProactiveTopicEvidence.progressIn(words, viewing: true);
    for (final words in ['我没时间看完', '我没有完全看完', '我还没来得及完整追完',
      '我未能看完', '我没空刷完', '室友说自己还没看完', '她说自己已经看完']) {
      expect(progress(words), isNot(TopicProgress.completed), reason: words);
    }
    expect(progress('室友说自己已经看完'), isNull);
    expect(progress('我没把《三体》看完'), TopicProgress.unfinished);
    expect(progress('我没时间把这部电影看完'), TopicProgress.unfinished);
    expect(progress('我还没彻底地看完'), TopicProgress.ongoing);
    expect(progress('室友没把《三体》看完'), isNull);
    expect(progress('室友把《三体》看完了'), isNull);
    expect(progress('我没把三体看完'), TopicProgress.unfinished);
    expect(progress('我把《三体》看完了'), TopicProgress.completed);
    expect(progress('我没看过电影，但《三体》我看完了'), TopicProgress.completed);
    expect(progress('我没把《三体》看完，不过今天终于看完了'), TopicProgress.completed);
    expect(progress('没想到我看完了'), TopicProgress.completed);
    expect(progress('我还没完全看完'), TopicProgress.ongoing);
    expect(progress('我原来没时间看完，不过今天终于看完了'), TopicProgress.completed);
    await say('progress', '《潮汐邮局》看到第十集', 0);
    await say('not-finished', '《潮汐邮局》我还没完全看完', 10);
    final result = await recall();
    expect(result.completed, isFalse);
    expect(result.prompt, contains('"status":"ongoing"'));
    expect(result.prompt, contains('我还没完全看完'));
    await say('incorrect', '《潮汐邮局》全剧看完了', 12);
    await say('correction', '《潮汐邮局》其实我没时间看完', 13);
    final corrected = await recall();
    expect(corrected.completed, isFalse);
    expect(corrected.prompt, contains('"status":"unfinished"'));
  });


  for(final line in ['第十集看完了','第10集看完了','刚看完两集','前十集看完了','刚看完10集','这季看完了',
    '大结局看完了','我明天看完','我明天再看完吧','我下周再看完','我看完了吗？','朋友小明把《潮汐邮局》看完了',
    '我还没看完','我本来打算看完','今天把它看完了']) {
    test('AUD4 delivery topic $line',()async {
      await say('progress','《潮汐邮局》看到第十集',0);
      await say('update',line,93);
      final out=await recall();
      final check=await recall(withSeed:false);
      final progress=ProactiveTopicEvidence.progressIn(line,viewing:true);
      print('AUD4 delivery topic=$line progress=${progress?.name} done=${out.completed} inPrompt=${out.prompt.contains(line)} named=${check.completed}');
    });
  }

  test('episode completion is independent of word order', () {
    for (final text in ['第十集看完了', '看完第十集了']) {
      expect(ProactiveTopicEvidence.progressIn(text, viewing: true), TopicProgress.ongoing);
    }
    expect(ProactiveTopicEvidence.progressIn('最后一集看完了', viewing: true), TopicProgress.completed);
  });

  test('a named different show breaks a viewing chain', () async {
    await say('progress', '《潮汐邮局》看到第十集', 0);
    await say('switch', '换一部，接着看《水下车站》', 20);
    await say('finish', '看完了，结尾很意外', 90);
    final evidence = await recall();
    expect(evidence.completed, isFalse);
    expect(evidence.prompt, isNot(contains('结尾很意外')));
  });

  test(
    'new viewing round supersedes completion and other works do not',
    () async {
      await say('progress', '《潮汐邮局》看到第十集', 0);
      await say('finish', '看完了', 30);
      await say('repeat', '重看《潮汐邮局》，到第三集了', 24 * 60);
      await say('sequel', '《潮汐邮局2》看完了', 25 * 60);
      final evidence = await recall();
      expect(evidence.completed, isFalse);
      expect(evidence.prompt, contains('"status":"ongoing"'));
      expect(evidence.prompt, contains('重看《潮汐邮局》'));
      expect(evidence.prompt, isNot(contains('潮汐邮局2')));
    },
  );

  test(
    'other speakers, fiction, changed subjects and reset cannot complete the record',
    () async {
      await say('progress', '《潮汐邮局》看到第十集', 0);
      await say('other', '我朋友看完了《潮汐邮局》', 15);
      await say('roleplay', '我看完了《潮汐邮局》', 21, fiction: true);
      await say('unrelated', '快递到了', 30);
      await say('unnamed', '看完了', 60);
      var evidence = await recall();
      expect(evidence.completed, isFalse);
      expect(evidence.prompt, contains('last_known_currently_unknown'));
      expect(evidence.prompt, isNot(contains('看完了')));
      await db.setSetting(
        'conversation_context_reset_at',
        start.add(const Duration(days: 1)).millisecondsSinceEpoch.toString(),
      );
      evidence = await recall();
      expect(evidence.completed, isFalse);
      expect(evidence.prompt, isNot(contains('看到第十集')));
    },
  );

  test(
    'question, completion of an episode and unknown evidence time stay distinct',
    () {
      expect(ProactiveTopicEvidence.namedStatusQuestion('《潮汐邮局》你看了没'), '潮汐邮局');
      expect(ProactiveTopicEvidence.namedStatusQuestion('我突然想起《潮汐邮局》'), isNull);
      expect(
        ProactiveTopicEvidence.progressIn('看完第十集了', viewing: true),
        TopicProgress.ongoing,
      );
      expect(
        ProactiveTopicEvidence.progressIn('你看完了吗？', viewing: true),
        isNull,
      );
      expect(
        MemoryGroundingPolicy.thoughtTemporalNote(
          provenance: 'memory',
          sourceTime: null,
          now: now,
        ),
        contains('last_evidence=unknown'),
      );
    },
  );
}
