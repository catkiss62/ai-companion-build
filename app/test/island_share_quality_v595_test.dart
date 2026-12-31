import 'package:ai_companion_localfirst/core/fishbowl/island_notebook.dart';
import 'dart:convert';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_keepsakes.dart';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/desire/desire_core_policy.dart';
import 'package:ai_companion_localfirst/core/desire/proactive_delivery_budget.dart';
import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:ai_companion_localfirst/core/desire/proactive_engine.dart';
import 'package:ai_companion_localfirst/core/desire/proactive_selection_policy.dart';
import 'package:ai_companion_localfirst/core/models/desire_state.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_identity.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_outbox.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_stories.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/dsh_events.dart';

class _Outbox extends IslandOutbox {
  final drafts = <String>[];

  @override
  Future<IslandDeliveryText?> compose({
    required AppDatabase db,
    required String lane,
    required String draft,
    required bool attached,
    required Future<bool> Function() cancelled,
    IslandIdentity self = IslandIdentity.empty,
    bool Function(String)? accepts,
  }) async {
    expect(lane, 'fishbowl_event_share');
    expect(attached, isFalse);
    expect(accepts?.call(draft), isTrue);
    drafts.add(draft);
    return (model: 'test', text: draft);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const channel = MethodChannel('ai_companion/system');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late AppDatabase app;
  late Database local;
  late IslandStories stories;
  late IslandService service;
  late List<Map<String, Object?>> events;
  late Map<String, Object?> transcript;
  final requests = <String>[];
  late _Outbox outbox;
  late DateTime now;
  late Map<String, dynamic> decision;
  final prompts = <Map>[];
  Future<void> Function()? duringDecision;
  var immersive = false;

  setUp(() async {
    immersive = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'isImmersiveChatPageVisible') return immersive;
      return call.method == 'runtimeProcessEpoch' ? 'islandQuality' : null;
    });
    FlutterSecureStorage.setMockInitialValues({});
    prompts.clear();
    duringDecision = null;
    app = await AppDatabase.createForTesting(databaseFactoryFfi);
    local = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 13,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    now = DateTime.now().copyWith(hour: 12);
    final store = IslandStore(open: () async => local);
    await store.save('fish1', {'id': 'fish1'}, now);
    await store.setEnabled('fish1', true);
    await store.autonomy('fish1', true);
    outbox = _Outbox();
    events = [];
    transcript = {};
    requests.clear();
    service = IslandService(
      store: store,
      clock: () => now,
      dshTransport: DshTestTransport(),
      client: IslandClient(open: () => MockClient((request) async {
        final path = request.url.pathSegments.last;
        requests.add(path);
        expect(request.method, 'GET');
        final page = path == 'events' ? {'items': events, 'next': 'after_1'} : transcript;
        return http.Response.bytes(utf8.encode(jsonEncode(page)), 200);
      })),
      readCredential: () async =>
          jsonEncode({'id': 'fish1', 'nonce': 'n', 'token': 'fbo_fixture'}),
      writeCredential: (_) async {},
      eraseCredential: () async {},
      decide: ({
        required messages, required lane, required cancelled,
        window, fixedHigh = false,
      }) async {
        expect(lane, 'fishbowl_event_share');
        prompts.add(jsonDecode(messages.last['content'] as String) as Map);
        await duringDecision?.call();
        return decision;
      },
    );
    stories = IslandStories(app, service: service, outbox: outbox);
    decision = {'share': true, 'rich': false, 'text': '碰见她时，她竟然把最后一盏灯留给我了。'};
  });
  tearDown(() async {
    await app.closeForTesting();
    await local.close();
    messenger.setMockMethodCallHandler(channel, null);
  });

  Future<void> add(String id, String detail, {String kind = 'visit',
      int minutes = 0, bool sent = false, String? album}) async {
    final at = now.subtract(Duration(minutes: minutes)).millisecondsSinceEpoch;
    await local.insert('island_stories', {
      'fish': 'fish1', 'rid': id, 'at': at, 'kind': kind, 'detail': detail,
      if (sent) 'shared': at,
    });
    if (album != null) {
      await local.insert('island_album_inbox', {
        'fish': 'fish1', 'rid': id, 'at': at, 'oid': 'order', 'identity_hash': 'hash',
        'album': album,
      });
    }
  }

  Future<int> shared(String id) async =>
      (await local.query('island_stories', where: 'rid=?', whereArgs: [id])).single['shared'] as int;

  Future<String?> deliver(IslandStory ticket) async {
    final fence = (await app.captureBrainWorkFence())!;
    return (await stories.share(ticket, now, fence))?.id;
  }

  const detail = '她竟然把最后一盏灯留给我了，真有点舍不得走。';
  Future<void> priorShare(int minutes, {bool web = false}) async {
    final at = now.subtract(Duration(minutes: minutes));
    final id = 'share-$minutes';
    final topic = web ? 'public_web_candidate:sample'
        : minutes > 90 ? 'game:fishing' : 'game:bottle_ecosystem';
    final event = await app.claimAutonomousBehavior(
      heartbeatKey: id, behaviorKind: web ? 'public_web_share' : 'game_share',
      sourceType: web ? 'public_web' : 'mcp',
      intentKind: 'social_share', topicKey: topic,
      now: at.subtract(const Duration(seconds: 10)),
    );
    expect(event, isNotNull);
    await app.insertMessage(ChatMessage(
      id: id, role: 'assistant', content: web ? '读到一篇文章。' : '游戏有新进展。', createdAt: at,
      isProactive: true, proactiveIntent: 'social_share',
    ));
    await app.createProactiveFeedback(
      proactiveMessageId: id, sentAt: at, intentKind: 'social_share', topicKey: topic,
    );
    await app.finishAutonomousBehavior(event, status: 'completed',
        reasonTag: 'delivered', now: at.add(const Duration(seconds: 1)));
  }

  Future<ProactiveSelectionResult> rank(IslandStory ticket, {
    bool rest = false, bool stronger = false, bool sameGame = false,
  }) async {
    final feedback = await app.recentProactiveFeedback(limit: 8);
    return ProactiveSelectionPolicy.select(
      candidates: [
        if (rest) const DesireIntent(drive: DriveKey.fatigue, score: .80,
            reason: '休息', wantAction: 'rest', reasonSource: 'drive_state'),
        if (sameGame) const DesireIntent(drive: DriveKey.social, score: .95,
            reason: '游戏进度', wantAction: 'share_thought',
            reasonSource: 'mcp/cedar_game:bottle_ecosystem'),
        if (!sameGame)
          DesireIntent(drive: DriveKey.social, score: IslandStories.impulse(ticket),
              reason: '岛上有件事', wantAction: 'share_thought', reasonSource: 'fishbowl_share'),
        if (stronger) const DesireIntent(drive: DriveKey.curiosity, score: .90,
            reason: '其他念头', wantAction: 'share_thought', reasonSource: 'drive_state'),
      ],
      thoughtsById: const {},
      recentFeedback: feedback,
      recentSourceTypes: await app.recentDeliveredProactiveSourceTypes(now: now),
      recentBehaviors: await app.recentAutonomousBehaviors(now: now),
      now: now,
    )!;
  }

  for (final change in ['midnight', 'immersive', 'new_user', 'before_wake']) {
    test('R29.7.14 island rechecks $change just before committing', () async {
      now = DateTime(2026, 12, 30, 23, 59, 55);
      await add('lamp', detail);
      final ticket = (await stories.offer(now))!;
      duringDecision = () async {
        now = now.add(const Duration(seconds: 1));
        if (change == 'midnight') now = now.add(const Duration(seconds: 9));
        if (change == 'before_wake') now = now.copyWith(hour: 7);
        if (change == 'immersive') immersive = true;
        if (change == 'new_user') {
          await app.insertMessage(ChatMessage(
            id: 'late-user', role: 'user', content: '我回来了', createdAt: now,
          ));
        }
      };
      expect(await deliver(ticket), isNull);
      expect(prompts, hasLength(1));
      expect(await app.messageById(ticket.id), isNull);
      expect(await shared('lamp'), 0);
      expect(await local.query('island_report_attempts'), isEmpty);
    });
  }

  test('R29.7.14 full ordinary budget is independent of island delivery', () async {
    final sql = await app.database;
    final before = await ProactiveDeliveryBudget.read(sql, now);
    for (var i = 0; i < before.released; i++) {
      await sql.insert('proactive_history', {
        'id': 'sent-$i', 'trigger_reason': 'ordinary', 'decision': 'sent',
        'created_at': now.subtract(const Duration(hours: 1)).millisecondsSinceEpoch,
      });
    }
    expect((await ProactiveDeliveryBudget.read(sql, now)).remaining, 0);
    await add('lamp', detail);
    final ticket = (await stories.offer(now))!;
    expect(await deliver(ticket), ticket.id);
    expect(await shared('lamp'), isPositive);
    expect(await sql.query('proactive_history'), hasLength(before.released));
  });

  test('R29.7.11 busy, night, wake and fatigue still stop nomination', () {
    bool allowed({bool busy = false, bool night = false, bool beforeWake = false,
        bool debug = false, double fatigue = 0}) =>
        ProactiveEngine.canOfferIslandStory(forceForDebug: debug,
          nightContact: night, userBusy: busy, beforeWake: beforeWake, fatigue: fatigue);
    expect(allowed(), isTrue);
    expect(allowed(busy: true), isFalse);
    expect(allowed(night: true), isFalse);
    expect(allowed(beforeWake: true), isFalse);
    expect(allowed(debug: true), isFalse);
    expect(allowed(fatigue: DesireCorePolicy.fatigueRestGate), isFalse);
  });

  test('R29.7.11 island replay separates ranking, rest and voluntary silence', () async {
    await add('lamp', detail);
    final ticket = (await stories.offer(now))!;
    expect((await rank(ticket, rest: true)).intent.wantAction, 'rest');
    final first = await rank(ticket);
    expect(first.intent.reasonSource, 'fishbowl_share');
    expect(first.intent.score, closeTo(.76, .0001));
    expect(prompts, isEmpty);
    expect(await shared('lamp'), 0);
    decision = {'share': false};
    expect(await deliver(ticket), isNull);
    expect(prompts, hasLength(1));
    expect(outbox.drafts, isEmpty);
    expect(await shared('lamp'), -1);
  });

  for (final (result, status, retry) in [
    ('catalog_failed', 'failed', false),
    ('no_available_game', 'blocked', true),
    ('invalid_game_choice', 'failed', true),
    ('game_refused', 'blocked', true),
    ('game_query', 'completed', true),
    ('played_one_step', 'completed', true),
    ('invitation_staged', 'completed', true),
  ]) {
    test('R29.7.18 $result records game work without a contact penalty', () async {
      await add('record', '没想到这回真的破纪录了。', kind: 'service');
      final ticket = (await stories.offer(now))!;
      final at = now.subtract(const Duration(minutes: 30));
      ProactiveSelectionResult play(DateTime clock, List<Map<String, Object?>> history) =>
          ProactiveSelectionPolicy.select(candidates: const [
            DesireIntent(drive: DriveKey.curiosity, score: .76, reason: '自主游玩',
                wantAction: 'play_game', reasonSource: 'mcp/cedar_game:desire'),
          ], thoughtsById: const {}, recentBehaviors: history, now: clock)!;
      final selected = play(at, const []);
      expect(selected.recordedIntentKind, 'play_game');
      Future<String?> claim() => app.claimAutonomousBehavior(
          heartbeatKey: 'turn', behaviorKind: selected.behaviorKind,
          sourceType: selected.sourceType, intentKind: selected.recordedIntentKind, now: at);
      final id = await claim();
      expect(id, isNotNull);
      expect(await claim(), isNull);
      await app.finishAutonomousBehavior(id, reasonTag: result, now: at,
          status: ProactiveSelectionPolicy.gameOutcomeStatus(result));
      expect(await claim(), isNull);
      final history = await app.recentAutonomousBehaviors(now: now);
      expect(history.single['status'], status);
      expect(history.single['reason_tag'], result);
      expect(play(now, history).cooldownPenalty, closeTo(retry ? .18 : .0, .0001));
      expect(await app.recentDeliveredProactiveSourceTypes(now: now), isEmpty);
      expect(await app.recentProactiveFeedback(), isEmpty);
      final island = await rank(ticket);
      expect(island.intent.score, closeTo(.69, .0001));
      expect(island.cooldownPenalty, 0);
      expect((await rank(ticket, sameGame: true)).cooldownPenalty, 0);
      expect((await rank(ticket, rest: true)).intent.wantAction, 'rest');
      expect(await shared('record'), 0);
      expect(prompts, isEmpty);
    });
  }

  test('R29.7.11 replay two game shares before and after a reply', () async {
    await add('lamp', detail);
    await priorShare(180);
    await priorShare(40);
    expect(await stories.offer(now), isNull);
    expect(await shared('lamp'), 0);
    await app.insertMessage(ChatMessage(id: 'reply', role: 'user', content: '好呀',
        createdAt: now.subtract(const Duration(minutes: 20))));
    final ticket = (await stories.offer(now))!;
    final result = await rank(ticket);
    expect(result.intentKind, 'social_share');
    expect(result.repeatDepth, 2);
    expect(result.sourceRepeatDepth, 0);
    expect(result.repetitionPenalty, closeTo(.18, .0001));
    expect(result.cooldownPenalty, 0);
    expect(result.intent.score, closeTo(.62, .0001));
    expect(result.intent.score, greaterThanOrEqualTo(.52));
    expect((await rank(ticket, stronger: true)).intent.reasonSource, 'drive_state');
    expect(prompts, isEmpty);
    decision['thought'] = '有点舍不得走';
    expect(await deliver(ticket), 'fishbowl:fish1:lamp');
    expect(prompts, hasLength(1));
    expect(await shared('lamp'), isPositive);
    expect(await stories.offer(now), isNull);
    expect(await app.recentProactiveFeedback(), hasLength(2));
    expect(await app.recentAutonomousBehaviors(now: now), hasLength(2));
  });

  test('R29.7.11 one game share keeps the stronger charge and same-game cooldown', () async {
    await priorShare(40);
    await add('lamp', detail);
    final ticket = (await stories.offer(now))!;
    final result = await rank(ticket);
    expect(result.repetitionPenalty, closeTo(.10, .0001));
    expect(result.cooldownPenalty, closeTo(.08, .0001));
    expect(result.intent.score, closeTo(.58, .0001));
    expect((await rank(ticket, sameGame: true)).cooldownPenalty, 1);

    // Internal play cannot undo deduplication of the real share.
    final other = await app.claimAutonomousBehavior(
      heartbeatKey: 'played', behaviorKind: 'play_game', sourceType: 'mcp',
      intentKind: 'social_share', now: now.subtract(const Duration(minutes: 12)),
    );
    await app.finishAutonomousBehavior(other, status: 'completed', reasonTag: 'played_one_step', now: now);
    expect((await rank(ticket)).cooldownPenalty, closeTo(.08, .0001));
    // A separate puzzle question has a real chat write, even without a
    // notification or a generic social-share feedback row.
    final at = now.subtract(const Duration(minutes: 8));
    final question = await app.claimAutonomousBehavior(heartbeatKey: 'puzzle',
        behaviorKind: 'play_game', sourceType: 'mcp', intentKind: 'play_game', now: at);
    await app.insertMessage(ChatMessage(id: 'cedar-puzzle-test', role: 'assistant', content: '给点提示？',
        createdAt: at, isProactive: true, proactiveIntent: 'cedar_puzzle_help', expectsReply: true));
    await app.finishAutonomousBehavior(question, status: 'completed', reasonTag: 'puzzle_ask', now: at);
    expect((await app.messageById('cedar-puzzle-test'))?.content, '给点提示？');
    expect(await app.recentProactiveFeedback(), hasLength(1));
    expect((await rank(ticket)).cooldownPenalty, closeTo(.18, .0001));
  });

  test('R29.7.11 require the same topic, send interval and continuous feedback', () async {
    await add('lamp', detail);
    await priorShare(40, web: true);
    final ticket = (await stories.offer(now))!;
    final sql = await app.database;
    Future<void> change(Map<String, Object?> patch, double expected) async {
      await sql.update('autonomous_behavior_events', patch);
      expect((await rank(ticket)).cooldownPenalty, closeTo(expected, .0001));
    }
    final original = (await app.recentAutonomousBehaviors(now: now)).single;
    await change({'finished_at': null}, .18);
    await change({'finished_at': now.subtract(const Duration(minutes: 40, seconds: 2))
        .millisecondsSinceEpoch}, .18);
    await change({'finished_at': original['finished_at'], 'topic_hash': 'different'}, .18);
    await change({'topic_hash': original['topic_hash'], 'source_type': 'unknown'}, .18);
    await change({'source_type': 'public_web'}, .08);
    await change({'status': 'failed'}, 0);
    await change({'status': 'completed'}, .08);
    await app.createProactiveFeedback(proactiveMessageId: 'break', intentKind: 'miss_you',
        sentAt: now.subtract(const Duration(minutes: 30)));
    await app.createProactiveFeedback(proactiveMessageId: 'newer', intentKind: 'social_share',
        sentAt: now.subtract(const Duration(minutes: 20)));
    expect((await rank(ticket)).cooldownPenalty, closeTo(.18, .0001));
  });

  test('R29.7.11 repeated island event stays closed, distinct event may compete', () async {
    await add('sent', detail, sent: true, minutes: 10);
    await add('copy', detail);
    expect(await stories.offer(now), isNull);
    await add('new', '没想到这回真的破纪录了。', kind: 'service');
    final ticket = (await stories.offer(now))!;
    expect(ticket.row['rid'], 'new');
    expect((await rank(ticket)).intent.score, closeTo(.69, .0001));
    expect(prompts, isEmpty);
  });

  for (final (fact, kind, base) in [
    ('路上打了招呼，闲聊几句就道别。', 'visit', .27),
    ('约好下午去书店。', 'visit', .40),
    ('从车站到达广场。', 'trip', .53),
  ]) {
    test('R29.7.11 no automatic promotion for $kind at $base', () async {
      await add('ordinary', fact, kind: kind);
      final ticket = (await stories.offer(now))!;
      expect(IslandStories.impulse(ticket), base);
      await priorShare(40);
      expect((await rank((await stories.offer(now))!)).intent.score, lessThan(.52));
      expect(prompts, isEmpty);
      expect(await shared('ordinary'), 0);
    });
  }

  test('one comparison, distinct facts and selection owns the correct receipt', () async {
    await add('older', '她竟然把最后一盏灯留给我了。', minutes: 54);
    await add('copy', '她竟然把最后一盏灯留给我了。', minutes: 55);
    await add('missing', '早已过期', minutes: 361);
    await add('latest', '站着聊了一会儿，说起住处、午饭和新店。');
    await add('printed', '旧照洗出来了。', kind: 'media', minutes: 20, album: 'private_album_id');
    final ticket = (await stories.offer(now))!;
    expect(ticket.row['rid'], 'older');
    expect(prompts, isEmpty);
    decision['pick'] = 1;
    expect(await deliver(ticket), 'fishbowl:fish1:older');
    final payload = prompts.single;
    final facts = payload['候选经历'] as List;
    expect(facts, hasLength(3));
    expect(facts[1]['随附图片'], isTrue);
    expect(facts[0]['随附图片'], isFalse);
    expect(facts[0]['岛上事实'], contains('灯'));
    expect(jsonEncode(payload), isNot(contains('private_album_id')));
    expect(jsonEncode(payload), isNot(contains('早已过期')));
    expect(outbox.drafts, [decision['text']]);
    expect(await shared('older'), isPositive);
    for (final id in ['latest', 'copy', 'printed']) {
      expect(await shared(id), 0);
    }
  });

  test('soft greetings and lists cannot pass just by declaring rich', () async {
    const list = '今天碰见苗苗，站着聊了一会儿，聊到住处、午饭和新店。';
    await add('light', list);
    decision = {'share': true, 'rich': true, 'text': list};
    expect(await deliver((await stories.offer(now))!), isNull);
    expect(await shared('light'), -1);
    expect(outbox.drafts, isEmpty);
  });

  test('another encounter needs a stronger reason, newly interesting one passes', () async {
    await add('recent', '昨天比赛的结果出来了。', minutes: 10, sent: true);
    await add('ordinary', '逛了一趟书店。');
    expect(await deliver((await stories.offer(now))!), isNull);
    expect(prompts.single['近期同类'], isTrue);
    await add('new', '她竟然把最后一盏灯留给我了。');
    decision['rich'] = true;
    expect(await deliver((await stories.offer(now))!), 'fishbowl:fish1:new');
    expect(outbox.drafts, hasLength(1));
  });

  for (final invalid in [null, 0, '2', 3]) {
    test('no implicit fallback on ambiguous or invalid pick $invalid', () async {
      await add('a', '约好一起去看海。');
      await add('b', '她送给我一枚贝壳。', minutes: 7);
      if (invalid != null) decision['pick'] = invalid;
      expect(await deliver((await stories.offer(now))!), isNull);
      expect(await shared('a'), 0);
      expect(await shared('b'), 0);
      expect(outbox.drafts, isEmpty);
    });
  }

  test('if the chosen row changes, never deliver from a sibling', () async {
    await add('a', '没想到她也喜欢这盏灯。');
    await add('b', '她竟然把最后一盏灯留给我了。', minutes: 6);
    decision['pick'] = 2;
    duringDecision = () async {
      await local.update('island_stories', {'detail': '另一个故事。'},
          where: 'rid=?', whereArgs: ['b']);
    };
    expect(await deliver((await stories.offer(now))!), isNull);
    expect(await shared('a'), 0);
    expect(await shared('b'), 0);
    expect(outbox.drafts, isEmpty);
    expect(prompts, hasLength(1));
  });

  test('a changed photograph cannot be silently substituted', () async {
    await add('a', '合影洗出来了。', kind: 'media', album: 'before');
    await add('b', '约好一起去看海。');
    decision['pick'] = 1;
    duringDecision = () async {
      await local.update('island_album_inbox', {'album': 'after'});
    };
    expect(await deliver((await stories.offer(now))!), isNull);
    expect(await shared('a'), 0);
    expect(await shared('b'), 0);
    expect(outbox.drafts, isEmpty);
  });

  const own = '我竟然给每朵浪花都取了名字。';
  Future<IslandStory> syncVisit({bool archive = false, bool isPrivate = false,
      String summary = '在海边散步。', bool spoke = true}) async {
    final visit = {
      'state': 'done', 'place': 'isle', 'visit_id': 'v_1',
      'with': {'fish_id': 'other', 'name': '同伴'},
      'summary': summary,
      if (!spoke) 'lines': 1,
      if (isPrivate) 'private': true,
    };
    final dialogue = [
      {'fish_id': 'other', 'text': '我竟然在这里碰见了你。'},
      if (spoke) ...[
        {'fish_id': 'fish1', 'text': '我的密码竟然被猜中了。'},
        {'fish_id': 'fish1', 'private': true, 'text': '我竟然睡了整整半天。'},
        {'fish_id': 'fish1', 'deleted': true, 'text': '我竟然忘记带书出门。'},
        {'fish_id': 'fish1', 'draft': true, 'text': '我竟然写了一首歌。'},
        {'fish_id': 'fish1', 'sent': false, 'text': '我竟然跳进了海里。'},
        {'fish_id': 'fish1', 'recalled': true, 'text': '我竟然放飞了气球。'},
        {'fish_id': 'fish1', 'text': own},
      ],
    ];
    events = [{
      'kind': 'visit', 'id': 1, 'ts': now.millisecondsSinceEpoch ~/ 1000,
      'data': {...visit, if (!archive) 'dialogue': dialogue},
    }];
    transcript = {'visit': visit, 'dialogue': dialogue};
    await service.dshBackground('n', 'sync', cancelled: () async => false);
    return (await stories.offer(now))!;
  }

  // Isolate ranking from the later, voluntary share. A low-ranked story
  // may lose in the scheduler; here we replay it only once it has won.
  for (final (summary, score) in [
    ('聊到海浪，挥手道别。', .27),
    ('聊到海浪，吹得好凉快，挥手道别。', .76),
  ]) {
    test('R29.7.18 confirmed own detail survives a greeting summary at $score', () async {
      final ticket = await syncVisit(summary: summary);
      expect(IslandStories.impulse(ticket), score);
      expect(ticket.fact, isNot(contains(own)));
      decision = {'share': true, 'rich': true, 'thought': '想起海边的小事', 'text': own};
      expect(await deliver(ticket), ticket.id);
      expect(prompts.single['本人公开发言'], own);
      expect(requests, ['events']);
      expect(outbox.drafts, [own]);
      expect((await app.messageById(ticket.id))!.content, own);
      expect(await shared(ticket.row['rid'] as String), isPositive);
      expect(await stories.offer(now), isNull);
    });
  }

  test('R29.7.18 an available detail never promotes a greeting-only draft', () async {
    final ticket = await syncVisit(summary: '聊到海浪，吹得好凉快，挥手道别。');
    decision = {'share': true, 'rich': true, 'thought': '想说一件事', 'text': '聊到海浪，挥手道别。'};
    expect(await deliver(ticket), isNull);
    expect(prompts.single['本人公开发言'], own);
    expect(outbox.drafts, isEmpty);
    expect(await app.messageById(ticket.id), isNull);
  });

  test('R29.7.18 another speaker cannot supply our share hint or a claimed reply', () async {
    final ticket = await syncVisit(spoke: false);
    decision = {'share': true, 'rich': true, 'thought': '想说一件事', 'text': '我说了一句话。'};
    expect(await deliver(ticket), isNull);
    expect(prompts.single.containsKey('本人公开发言'), isFalse);
    expect(outbox.drafts, isEmpty);
    expect(await app.messageById(ticket.id), isNull);
  });

  for (final archive in [false, true]) {
    test('one confirmed public line, no extra read or stored transcript (archive=$archive)', () async {
      final ticket = await syncVisit(archive: archive);
      final row = ticket.row;
      expect(ticket.fact, isNot(contains(own)));
      expect(await service.visitShareHint(ticket.fish, 'other', ticket.epoch,
          row['rid'] as String, row['at'] as int, ticket.fact), isNull);
      expect(await service.visitShareHint(ticket.fish, ticket.nonce, ticket.epoch + 1,
          row['rid'] as String, row['at'] as int, ticket.fact), isNull);
      decision = {'share': false};
      await deliver(ticket);
      expect(requests, ['events', if (archive) 'v_1']);
      expect(prompts.single['本人公开发言'], own);
      expect(jsonEncode(prompts.single), isNot(matches(RegExp(r'.*(密码|睡了整整|碰见了你|忘记带书).*'))));
      expect(jsonEncode(await local.query('island_stories')), isNot(contains(own)));
    });
  }

  test('a private visit never contributes a line', () async {
    final ticket = await syncVisit(isPrivate: true);
    decision = {'share': false};
    await deliver(ticket);
    expect(prompts.single.containsKey('本人公开发言'), isFalse);
  });

  test('stopping the bound island session drops volatile details', () async {
    final ticket = await syncVisit();
    await service.dshStop();
    decision = {'share': false};
    await deliver(ticket);
    expect(prompts.single.containsKey('本人公开发言'), isFalse);
  });

  test('sensory discovery competes ahead of a receipt or a schedule', () async {
    await add('ordinary','普通合影洗出来了',kind:'media',album:'pic');
    await add('scheduled','约好去吃饭。');
    await add('soup','汤从喉咙暖到肚子里，竟然还是有点咸。',kind:'service',minutes:20);
    final ticket=(await stories.offer(now))!;
    expect(ticket.row['rid'],'soup');
    decision={'share':false};
    expect(await deliver(ticket),isNull);
    expect(await (await app.database).query('island_keepsakes'),isEmpty);
    expect(await (await app.database).query('memory_items',where:"source GLOB 'fishbowl:*'"),isEmpty);
  });

  test('named island query searches past the recent window and never invents a match',() async {
    final db=await app.database;
    for (int i=0;i<100;i++) {
      final at=now.subtract(Duration(minutes:101-i));
      final id='fishbowl:fish1:story$i';
      await app.insertMessage(ChatMessage(id:id,role:'assistant',content:i==0?'和绿豆在港口吹海风':'遇到橘子看灯笼',
          createdAt:at,isProactive:true,proactiveIntent:'social_share'));
      await IslandKeepsakes.add(db,'fish1',id,at.millisecondsSinceEpoch);
    }
    Future<String> ask(String text)=>IslandNotebook.prompt(app,text,now,service:service);
    expect(await ask('岛上之前遇到绿豆了吗？'),contains('海风'));
    expect(await ask('岛上之前遇到小獭了吗？'),isEmpty);
    expect(await ask('最近岛上有什么趣事？'),contains('灯笼'));
  });

  test('dates bind outside whole nicknames and never grant accidental history', () async {
    final sql=await app.database;
    final clock=DateTime.parse('2026-12-19T02:30:00+08:00');
    Future<void> note(String name,int day,{String action='看灯'}) async {
      final time=DateTime.utc(2026,12,day,3);
      final id='fishbowl:fish1:$name$day';
      await app.insertMessage(ChatMessage(id:id,role:'assistant',content:'和${name}$action $day',
          createdAt:time,isProactive:true,proactiveIntent:'social_share'));
      await IslandKeepsakes.add(sql,'fish1',id,time.millisecondsSinceEpoch);
    }
    for(final name in ['日月','朝日','十月的汐','八号']) {await note(name,18);}
    await note('十月的汐',16);
    await note('泡芙酱',18,action:'看灯后去书店');
    await note('蓝胖子',18,action:'去了书店');
    await note('小鹿',18);
    await note('3号',3);
    await note('3号',18);
    Future<String> ask(String q)=>IslandNotebook.prompt(app,q,clock,service:service,
        recent:['fishbowl:fish1:last']);
    for(final name in ['日月','朝日','十月的汐','八号']) {
      expect(await ask('岛上遇到$name了吗？'),contains('和$name看灯'));
    }
    final result=await ask('12月16日岛上见过“十月的汐”吗？');
    expect(result,contains('看灯 16'));
    expect(result,isNot(contains('看灯 18')));
    expect(await ask('昨天和八号聊了什么？'),contains('和八号看灯'));
    expect(await ask('昨天你在岛上和蓝胖子去书店了吗？'),contains('和蓝胖子去了书店 18'));
    expect(await ask('昨天在岛上跟十月的汐做了什么？'),contains('和十月的汐看灯 18'));
    final follow=await ask('昨天跟十月的汐做了什么？');
    expect(follow,contains('和十月的汐看灯 18'));
    expect(follow,isNot(contains('看灯 16')));
    expect(await ask('昨天在岛上和泡芙去书店了吗？'),isEmpty);
    expect(await ask('昨天在岛上和泡芙酱去书店了吗？'),contains('和泡芙酱看灯后去书店 18'));
    expect(await ask('昨天在普通聊天里提到过岛上跟十月的汐做了什么吗？'),isEmpty);
    expect(await ask('3号在岛上见过“3号”吗？'),contains('看灯 3'));
    expect(await ask('查一下岛上泡芙的记录'),isEmpty);
    expect(await ask('昨天在 QQ 群跟泡芙酱聊了什么？'),isEmpty);
    expect(await ask('查一下岛上泡芙酱的记录'),contains('和泡芙酱看灯'));
    expect(await ask('岛上见过小鹿酱吗？'),isEmpty);
    expect(await IslandNotebook.prompt(app,'昨天跟小鹿聊了什么？',clock,service:service),isEmpty);
    expect(await IslandNotebook.prompt(app,'昨天跟小鹿聊了什么？',clock,
        service:service,recent:['fishbowl:other:last']),isEmpty);
    expect(await ask('查一下岛上朝日的记录'),contains('和朝日看灯'));
    expect(await ask('2月30日岛上遇到日月了吗？'),isEmpty);
    expect(await ask('别查岛上的日月'),isEmpty);
    await service.store.setEnabled('fish1',false);
    expect(await ask('岛上遇到十月的汐了吗？'),isEmpty);
  });

  test('R20 bare follow-up binds the actual preceding share before the limit', () async {
    final sql = await app.database;
    for (var i = 0; i < 100; i++) {
      final at = now.subtract(Duration(minutes: 101-i));
      final id = 'fishbowl:fish1:visit:$i';
      final fact = i == 0 ? '和星宁在港口看灯' : '和橘子在书店看书';
      await app.insertMessage(ChatMessage(id: id, role: 'assistant',
          content: '这件事真有意思', createdAt: at, isProactive: true,
          proactiveIntent: 'social_share'));
      await IslandKeepsakes.add(sql, 'fish1', id, at.millisecondsSinceEpoch, fact: fact);
    }
    const anchor = 'fishbowl:fish1:visit:0';
    Future<String> ask(String q, [List<String> recent = const [anchor]]) =>
        IslandNotebook.prompt(app, q, now, recent: recent, service: service);
    final note = await ask('后来呢？');
    expect(note, contains('星宁'));
    expect(note, isNot(contains('橘子')));
    expect(await ask('然后呢', ['fishbowl:fish1:not-kept']), isEmpty);
    expect(await ask('后来呢', ['fishbowl:other:x', anchor]), isEmpty);
    expect(await ask('后来呢', ['unrelated', anchor]), isEmpty);
    expect(await ask('后来跟橘子聊了什么？'), contains('橘子'));
    expect(await ask('后来在群里怎么样？'), isEmpty);
    await service.store.setEnabled('fish1', false);
    expect(await ask('后来呢？'), isEmpty);
  });

  test('R20 simultaneous events stay distinct and a draft cannot become a fact', () async {
    const fact = '和星宁看灯，晚风差点吹灭最后一盏灯。';
    await add('visit:one', fact);
    decision.addAll({'remember':true, 'thought':'差点就灭了',
        'text':'星宁竟然送给我一枚金戒指，还让我帮她保密！'});
    final id = await deliver((await stories.offer(now))!);
    expect(id, 'fishbowl:fish1:visit:one');
    await add('visit:two', '在书店和橘子猜谜。');
    final sql = await app.database;
    expect((await sql.query(IslandKeepsakes.facts)).single['detail'], fact);
    Future<String> lookup(String q) =>
        IslandNotebook.prompt(app, q, now, recent: [id!], service: service);
    final answer = await lookup('查查今天岛上的记录');
    expect('星宁'.allMatches(answer), hasLength(1));
    expect(answer, contains('橘子'));
    expect(answer, isNot(contains('戒指')));
    expect(await lookup('后来呢？'), contains(fact));
    expect(await lookup('在岛上见过金戒指吗？'), isEmpty);
    final backup = await app.exportAll();
    await local.delete('island_stories');
    await app.importAll(backup);
    expect(await lookup('后来呢？'), contains(fact));
    await sql.update('messages', {'content':'更正'}, where:'id=?', whereArgs:[id]);
    expect(await sql.query(IslandKeepsakes.facts), isEmpty);
    expect(await lookup('后来呢？'), isEmpty);
    (backup['tables'] as Map).remove(IslandKeepsakes.facts);
    await app.importAll(backup);
    expect(await sql.query(IslandKeepsakes.facts), isEmpty);
    expect(await lookup('后来呢？'), contains('未经核实'));
    expect(requests, isEmpty);
  });

  test('only a delivered, personally selected thought is a scoped bookmark', () async {
    await add('light','她竟然把最后一盏灯留给我了。');
    decision['remember']=true;
    decision['thought']='感动，想和你分享';
    final id=await deliver((await stories.offer(now))!);
    final db=await app.database;
    expect(id,isNotNull);
    expect((await db.query('island_keepsakes')).single['message_id'],id);
    expect(await db.query('memory_items',where:"source GLOB 'fishbowl:*'"),isEmpty);
    expect(await IslandNotebook.prompt(app,'晚安，小鲸鱼',now,service:service),isEmpty);
    expect(await IslandNotebook.prompt(app,'岛上最近遇到什么好玩的？',now,service:service),contains('灯'));
    expect(await IslandNotebook.prompt(app,'不用查鱼缸岛的记录',now,service:service),isEmpty);
    final backup=await app.exportAll();
    await app.importAll(backup);
    expect(await db.query('island_keepsakes'),hasLength(1));
    await db.delete('messages',where:'id=?',whereArgs:[id]);
    expect(await db.query('island_keepsakes'),isEmpty);
    expect(await db.query(IslandKeepsakes.facts),isEmpty);
    await app.importAll(await app.exportAll());
    expect(await db.query('island_keepsakes'),isEmpty);
  });

  test('a passing thought can be shared without making a permanent entry', () async {
    await add('light','她竟然把最后一盏灯留给我了。');
    decision['thought']='意外';
    decision['remember']=false;
    expect(await deliver((await stories.offer(now))!),isNotNull);
    expect(await (await app.database).query('island_keepsakes'),isEmpty);
  });

  test('a cleaned snapshot excludes earlier device stories and empty motives', () async {
    await add('old','她竟然把最后一盏灯留给我了。',minutes:3);
    await app.setSetting('island_archive_floor_v1',
        now.subtract(const Duration(minutes:1)).millisecondsSinceEpoch.toString());
    expect(await stories.offer(now),isNull);
    await add('new','约了明天吃饭。');
    decision['remember']=true;
    decision['thought']='';
    expect(await deliver((await stories.offer(now))!),isNull);
    expect(await (await app.database).query('island_keepsakes'),isEmpty);
    expect(outbox.drafts,isEmpty);
  });
}
