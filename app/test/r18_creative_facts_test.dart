import 'dart:convert';

import 'package:ai_companion_localfirst/core/creative/creative_autonomy_policy.dart';
import 'package:ai_companion_localfirst/core/creative/creative_contract.dart';
import 'package:ai_companion_localfirst/core/creative/creative_facts.dart';
import 'package:ai_companion_localfirst/core/creative/creative_inspiration_engine.dart';
import 'package:ai_companion_localfirst/core/creative/creative_occasion.dart';
import 'package:ai_companion_localfirst/core/creative/creative_play.dart';
import 'package:ai_companion_localfirst/core/creative/creative_store.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/grounding/operational_claim_grounding_guard.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late CreativeStore store;
  final now = DateTime(2026, 12, 24, 12);
  const day = '2026-12-25';
  const birthday = '我的生日是12月25日';
  const gift = {'gift_for_partner': true, 'target_day': day, 'occasion': '生日'};

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key': 'fixture'});
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    store = CreativeStore(db);
  });
  tearDown(() async {
    await db.closeForTesting();
    FlutterSecureStorage.setMockInitialValues({});
  });

  test('19-2 personal dates need an affirmative, local relation to the partner', () {
    String? resolve(String text, [String occasion = '生日']) => CreativeOccasion.targetDay(
      now: now, festivalDates: const {}, decision: {...gift, 'occasion': occasion},
      chatEvidence: [(quote: text, at: now.millisecondsSinceEpoch)]);
    expect(resolve('今天不是很忙，$birthday。'), day);
    expect(resolve('12月25日是我生日'), day);
    expect(resolve('我们俩的纪念日是明天', '纪念日'), day);
    expect(resolve('那就约在明天', '约定'), day);
    for (final quote in [
      '明天是我朋友的生日', '我的生日不是12月25日', '我的生日是12月26日，同事生日是12月25日',
      '我朋友说，$birthday', '$birthday，记错了', '$birthday？', '假如$birthday',
      '明天是她生日，我生日在后天', '我的生日是大后天',
    ]) {
      expect(resolve(quote), isNull, reason: quote);
    }
    expect(resolve('他们的纪念日是明天', '纪念日'), isNull);
    expect(resolve('我和朋友约好在明天', '约定'), isNull);
    expect(resolve('明天去看电影', '约定'), isNull);
    expect(resolve('约好在明天，取消了', '约定'), isNull);
    expect(CreativeOccasion.quotedClauses('不是$birthday', birthday), isEmpty);
    expect(CreativeOccasion.quotedClauses('$birthday？', birthday), isEmpty);
  });

  Future<Map> hold(String id, String quote) async {
    await store.setAutonomyEnabled(true);
    final engine = CreativeInspirationEngine(db, reviewer: (_) async => {
      ...gift, 'action': 'hold', 'brief': '纸上的冬景', 'motive': '想留下这份暖意',
      'classification': [{'id': id, 'kind': 'experience'}],
      'evidence': [{'id': id, 'quote': quote}],
    });
    expect(await engine.maybeThink(now: now, manual: true), isTrue);
    final state = CreativeContract.decode(await db.getSetting(CreativeAutonomyPolicy.stateKey));
    return (state['ideas'] as List).single as Map;
  }

  Future<void> pair() async {
    final job = await db.createGenerationTurn(
      user: ChatMessage(id: 'u', role: 'user', content: birthday,
        createdAt: now.subtract(const Duration(hours: 1))),
      assistantMessageId: 'a', model: 'test', reasoningEffort: 'high');
    final running = (await db.claimGenerationJob(job.id))!;
    expect(await db.completeGenerationJobIfCurrent(jobId: job.id, runToken: running.runToken,
      assistant: ChatMessage(id: 'a', role: 'assistant', content: birthday,
        createdAt: now.subtract(const Duration(minutes: 30)))), isTrue);
  }

  test('19-2 a valid creative quote by the assistant cannot supply a partner birthday', () async {
    await pair();
    expect((await hold('chat:a', birthday)).containsKey('target_day'), isFalse);
  });

  test('19-2 a withdrawn user message cannot carry its date into a later review', () async {
    await pair();
    final idea = await hold('chat:u', birthday);
    expect(idea['target_day'], day);
    final pending = (await db.restartLatestCompletedReply('a'))!;
    expect(await db.cancelGenerationJobByUser(pending.id), isTrue);
    final later = now.add(const Duration(hours: 7));
    await db.insertMessage(ChatMessage(id: 'new', role: 'user', content: '下雪了。',
      createdAt: later.subtract(const Duration(minutes: 1))));
    Map<String, Object?>? review;
    final engine = CreativeInspirationEngine(db, reviewer: (input) async {
      review = input;
      return {'action': 'none', 'classification': [{'id': 'chat:new', 'kind': 'experience'}]};
    });
    await engine.maybeThink(now: later, manual: true);
    expect(review, isNotNull);
    expect(review!['ideas'], isEmpty);
    expect(jsonEncode(review!['sources']), isNot(contains(birthday)));
  });

  const title = '星光迷宫';
  Future<Map<String, dynamic>> publish() async {
    final before = await store.commission(deepThinking: true, requestId: title,
      messageId: 'a', userMessageId: 'u', brief: title, requestQuote: title, latestText: title);
    const html = '<p>Maze</p>';
    final version = CreativeContract.hash(html);
    final after = {...before, 'title': title, 'intro': '一起探索', 'status': 'ready',
      'current': version, 'versions': [version]};
    await store.write(before, after, extra: {'${CreativeContract.sourcePrefix}$version': html});
    return after;
  }

  Future<void> played(Map work, {String session = 'one', String? version,
      bool reveal = true, DateTime? at}) async {
    await db.setSetting('${CreativeContract.playPrefix}${work['id']}', jsonEncode({
      'schema': 1, 'version': version ?? work['current'], 'session_id': session,
      'public': {'score': 99}, 'reports': ['我赢了'],
      'turns': {'1': {'choice': 'R', 'at': now.millisecondsSinceEpoch - 3000,
        if (reveal) 'playerChoice': 'L',
        if (reveal && at != null) 'revealed_at': at.millisecondsSinceEpoch}},
    }));
  }

  bool allowed(CreativeFactRead read, String text) => OperationalClaimGroundingGuard.evaluate(
    text: text, creativePlayEvidence: read.playEvidence, now: now).allowed;

  test('19-5 local proof supports the played title and a single ordinary interaction only', () async {
    final w = await publish();
    await played(w, at: now.subtract(const Duration(minutes: 1)));
    final read = await CreativeFacts(db).read(query: title, relevantOnly: true);
    expect(allowed(read, '刚刚玩了一局游戏。'), isTrue);
    expect(allowed(read, '之前我玩过《星光迷宫》。'), isTrue);
    expect(allowed(read, '今天我玩了一局游戏。'), isTrue);
    expect(allowed(read, '今天，我玩了一局游戏。'), isTrue);
    expect(allowed(read, '《星光迷宫》，我玩过这个游戏。'), isTrue);
    expect(OperationalClaimGroundingGuard.removeUnsupportedSentences(
      text: '我玩了《星光迷宫》，赢了。晚安。', creativePlayEvidence: read.playEvidence,
      now: now), '晚安。');
    for (final text in [
      '我玩了《另一款游戏》。', '我玩了《别的迷宫》。', '我玩了另一款游戏。',
      '我玩了《星光迷宫续篇》。', '我玩了两局游戏。', '我又玩了一局游戏。',
      '这局我赢了。', '这个游戏我输了。', '这局我得分99。', '这局游戏我通关了。',
      '昨晚我玩了一局游戏。', '我在游戏厅玩了一局游戏。', '昨晚，我玩了一局游戏。',
      '《远方的灯塔》，我玩过这个游戏。', '我玩了《星光迷宫》，最后赢了。',
    ]) {
      expect(allowed(read, text), isFalse, reason: text);
    }
    final fuzzy = await CreativeFacts(db).read(query: '星光列车', relevantOnly: true);
    expect(allowed(fuzzy, '我玩了一局游戏。'), isFalse);
    final catalog = await CreativeFacts(db).read();
    expect(allowed(catalog, '我玩过星光迷宫这个游戏。'), isTrue);
    expect(allowed(catalog, '我玩了一局游戏。'), isFalse);
  });

  test('19-5 sealed, legacy, historical and page-supplied data have distinct authority', () async {
    final w = await publish();
    Future<CreativeFactRead> read() => CreativeFacts(db).read(query: title, relevantOnly: true);
    await played(w, reveal: false);
    expect(allowed(await read(), '我玩了一局游戏。'), isFalse);
    await played(w);
    final legacy = await read();
    expect(allowed(legacy, '我玩了一局游戏。'), isTrue);
    expect(allowed(legacy, '今天我玩了一局游戏。'), isFalse);
    expect(allowed(legacy, '刚刚玩了一局游戏。'), isFalse);
    await played(w, at: DateTime(2026, 12, 23, 21));
    expect(allowed(await read(), '昨晚我玩了一局游戏。'), isTrue);
    await played(w, version: 'older');
    final old = await read();
    expect(old.prompt, contains('earlier_version'));
    expect(allowed(old, '我玩了《星光迷宫》。'), isFalse);
  });

  test('19-5 a bound snapshot cannot borrow a new session or a later reveal', () async {
    final w = await publish();
    final at = now.subtract(const Duration(minutes: 5));
    await played(w, at: at);
    const key = '${CreativeContract.chatPrefix}msg';
    final snapshot = {
      'schema': 1, 'work_id': w['id'], 'version': w['current'], 'session_id': 'one',
      'captured_at': now.millisecondsSinceEpoch, 'revealed_total': 1,
      'latest_revealed': {'turn_id': '1', 'companion_choice': 'R',
        'player_choice': 'L', 'revealed_at': at.millisecondsSinceEpoch},
    };
    await db.setSetting(key, jsonEncode(snapshot));
    Future<CreativeFactRead> read() => CreativeFacts(db).read(
      userMessageId: 'msg', query: title, relevantOnly: true);
    expect(allowed(await read(), '我玩了一局游戏。'), isTrue);
    await played(w, at: now);
    expect(allowed(await read(), '我玩了一局游戏。'), isFalse);
    await CreativePlay(db, w['id'] as String).open(restart: true);
    expect(allowed(await read(), '我玩了一局游戏。'), isFalse);
    await played(w, session: 'two', at: at);
    expect(allowed(await read(), '我玩了《星光迷宫》。'), isFalse);
  });
}
