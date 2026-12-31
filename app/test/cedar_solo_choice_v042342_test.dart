import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_live_share_policy.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_play_outcome_bookkeeper.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_play_session_policy.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_solo_choice.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_solo_episode_policy.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_timed_play_task.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_toy_activity.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_toy_autonomy_engine.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_toy_client.dart';
import 'package:ai_companion_localfirst/core/mcp/mcp_protocol.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _table = 'arcade';
const _catalog = 'arcade·街机厅·test\ngarden·花园·test';
const _finished = '筹码收走了。💰 575 币 ｜ 第 394 手';
const _inHand =
    '庄家 [6♠] [??] 你的牌 = 14 下注 10 币 → hit / stand / double / surrender';
const _guide = '单人游戏。action="cmd"，command 填指南里的完整指令，slot=1。';
McpToolOutcome _outcome(String text) => McpToolOutcome(
  isError: false,
  content: [McpContentBlock(kind: McpContentKind.text, text: text)],
);

class _Game extends CedarToyClient {
  _Game() : super(token: 'ctai_v1_synthetic');
  int moves = 0;
  final guides = <String>[];
  @override
  Future<McpToolOutcome> listGames({
    GenerationCancellationToken? cancellationToken,
  }) async => _outcome(_catalog);
  @override
  Future<McpToolOutcome> getGuide(
    String game, {
    GenerationCancellationToken? cancellationToken,
  }) async {
    guides.add(game);
    return _outcome('单人游戏，动作 grow。');
  }

  @override
  Future<McpToolOutcome> play(
    String game,
    String action,
    Map<String, Object?> params, {
    GenerationCancellationToken? cancellationToken,
  }) async {
    moves++;
    throw StateError('a local choice never sends play');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const channel = MethodChannel('ai_companion/system');
  late AppDatabase db;
  late CedarToyActivityStore store;
  late _Game game;
  late CedarToyAutonomyEngine engine;
  late DeepSeekClient ai;
  late DateTime clock;
  late String choice;
  late String selected;
  final plans = <Map>[];
  final menus = <String>[];
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (call) async =>
              call.method == 'runtimeProcessEpoch' ? 'synthetic-586' : null,
        );
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    store = CedarToyActivityStore(db);
    game = _Game();
    choice = 'browse';
    selected = 'garden';
    plans.clear();
    menus.clear();
    final now = DateTime.now();
    clock = DateTime(now.year, now.month, now.day, 15);
    if (clock.isBefore(now)) clock = clock.add(const Duration(days: 1));
    await store.saveCatalog(_catalog);
    ai = DeepSeekClient(
      streamClientFactory: () => MockClient((request) async {
        final payload = jsonDecode(utf8.decode(request.bodyBytes)) as Map;
        plans.add(payload);
        final frame = jsonEncode({
          'choices': [
            {
              'delta': {
                'tool_calls': [
                  {
                    'id': 'pick',
                    'index': 0,
                    'type': 'function',
                    'function': {
                      'name': 'cedar_solo_break',
                      'arguments': jsonEncode({'choice': choice}),
                    },
                  },
                ],
              },
              'finish_reason': 'tool_calls',
            },
          ],
        });
        return http.Response(
          'data: $frame\n\ndata: [DONE]\n\n',
          200,
          headers: {'content-type': 'text/event-stream'},
        );
      }),
      jsonClientFactory: () => MockClient((request) async {
        menus.add(utf8.decode(request.bodyBytes));
        final content = jsonEncode({'game': selected, 'title': '合成游戏'});
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {'content': content},
                'finish_reason': 'stop',
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );
    engine = CedarToyAutonomyEngine(
      db: db,
      ai: ai,
      secureConfig: SecureConfig.instance,
      tokenReader: () async => 'ctai_v1_synthetic',
      apiKeyReader: () async => 'synthetic',
      endpointReader: () async => DeepSeekClient.defaultEndpoint,
      clientFactory: (_) => game,
    );
  });
  tearDown(() async {
    ai.close();
    await db.closeForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  for (final reverse in [false, true]) {
    test('R29.7.18 the chooser sees ordered references without changing the available games, reversed=$reverse', () async {
      const suggest = '去玩街机厅吧';
      const withdraw = '别玩街机厅了';
      final messages = reverse ? [withdraw, suggest] : [suggest, withdraw];
      for (var i = 0; i < messages.length; i++) {
        await db.insertMessage(ChatMessage(id:'choice-$i', role:'user', content:messages[i],
            createdAt:clock.subtract(Duration(minutes:2-i))));
      }
      // A dropped recommendation is not a permanent ban on her own choice.
      selected = _table;
      expect((await engine.progress(now:clock)).state, 'guide_ready');
      final menu = menus.single;
      expect(menu.indexOf(messages.first), greaterThanOrEqualTo(0));
      expect(menu.indexOf(messages.last), greaterThan(menu.indexOf(messages.first)));
      expect(menu, contains('arcade·街机厅·目录'));
      expect(menu, contains('garden·花园·目录'));
      expect(menu, isNot(contains('近期建议候选')));
      expect(game.guides, [_table]);
      expect(game.moves, 0);
    });
  }

  Future<CedarGameSession> table({String last = _finished}) async {
    await store.recordGuide(gameId: _table, guide: _guide);
    for (final command in ['bj deal 10', 'bj hit', 'bj stand']) {
      await store.recordPlay(
        gameId: _table,
        action: 'cmd',
        submittedParams: {'command': command, 'slot': 1},
        outcome: _outcome(command.endsWith('stand') ? last : _inHand),
        mode: CedarParticipationMode.solo,
        nextActor: 'companion',
        shareLevel: 'quiet',
        invitationApproved: false,
      );
    }
    await store.deferContinuation(
      gameId: _table,
      delay: Duration.zero,
      now: clock,
    );
    await db.setSetting(
      CedarToyAutonomyEngine.soloEpisodeKey,
      jsonEncode(
        CedarSoloEpisodeState(
          gameId: _table,
          startedAt: clock.subtract(const Duration(minutes: 15)),
          stateChangeCount: 3,
          checkpointPending: true,
          checkpointReason: 'state_change_limit',
        ).toJson(),
      ),
    );
    return (await store.load())!;
  }

  test(
    'settled session can request another game in the ordinary single planner call',
    () async {
      final original = await table();
      final progress = await engine.resumeCheckpoint(
        now: clock,
        selfReset: false,
      );
      expect(progress.state, CedarSoloChoice.nextCatalog);
      final plan = plans.single;
      expect(jsonEncode(plan['tools']), contains('cedar_solo_break'));
      expect(jsonEncode(plan['messages']), contains('近期游玩'));
      expect(game.moves, 0);
      final after = await store.loadState();
      expect(after.activeSession, isNull);
      final previous = after.sessions[_table]!;
      expect(previous.id, original.id);
      expect(previous.lastOutcome, original.lastOutcome);
      expect(previous.canRevisitAfterBudget, isTrue);
      expect(await db.getSetting(CedarToyAutonomyEngine.soloEpisodeKey), '');
      expect(await db.getSetting(CedarPlaySessionStore.key), '');
      expect(
        (await engine.progress(
          now: clock.add(const Duration(minutes: 25)),
        )).state,
        'guide_ready',
      );
      expect(menus.single, contains('garden·花园'));
      expect(menus.single, contains('arcade·街机厅·目录'));
      expect(menus.single, contains('暂离了 arcade'));
      expect(game.guides, ['garden']);
      expect(game.moves, 0);
      expect((await store.loadSession(_table))!.id, original.id);
    },
  );

  test(
    'browsing does not ban reselecting the same game or restart its progress',
    () async {
      selected = _table;
      final original = await table();
      expect(
        (await engine.resumeCheckpoint(now: clock, selfReset: false)).state,
        CedarSoloChoice.nextCatalog,
      );
      expect(await store.load(), isNull);
      expect(
        (await engine.progress(
          now: clock.add(const Duration(minutes: 25)),
        )).state,
        'guide_ready',
      );
      final active = (await store.load())!;
      expect(active.id, original.id);
      expect(active.lastOutcome, original.lastOutcome);
      expect(active.companionCanContinue, isTrue);
      expect(game.guides, [_table]);
      expect(game.moves, 0);
    },
  );

  test('rest is local and respects ordinary cooldown', () async {
    choice = 'pause';
    await table();
    final progress = await engine.beginPlaySession(now: clock, resume: true);
    expect(progress.state, CedarSoloChoice.localRest);
    expect(await store.load(), isNull);
    expect(
      (await engine.availability(
        now: clock.add(const Duration(minutes: 1)),
      )).reason,
      'cooldown',
    );
    expect(
      (await engine.availability(
        now: clock.add(const Duration(minutes: 21)),
      )).available,
      isTrue,
    );
    expect((await store.loadSession(_table))!.canRevisitAfterBudget, isTrue);
    expect(game.moves, 0);
    expect(menus, isEmpty);
  });

  test(
    'an open hand, unresolved, shared, puzzle or non-game state has no local choice',
    () async {
      final original = await table();
      final state = await store.loadState();
      expect(CedarSoloChoice.atBreak(state), isTrue);
      for (final changed in [
        original.copyWith(lastOutcome: _inHand),
        original.copyWith(lastOutcome: '$_finished，下一局已开始 → hit / stand'),
        original.copyWith(lastOutcome: '$_finished，待结算'),
        original.copyWith(nextActor: 'user'),
        original.copyWith(nextActor: 'wait'),
        original.copyWith(phase: CedarActivityPhase.waitingRemote),
        original.copyWith(phase: CedarActivityPhase.paused),
        original.copyWith(mode: CedarParticipationMode.puzzle),
        original.copyWith(mode: CedarParticipationMode.multiplayer),
        original.copyWith(mode: CedarParticipationMode.hybrid),
        original.copyWith(pendingRoomMessage: 'other'),
        original.copyWith(continuationAction: 'poll'),
        original.copyWith(continuationWaitScope: 'write_reconcile_once'),
        original.copyWith(
          pendingTerminalKey: 'owed',
          pendingTerminalSummary: 'result',
        ),
        original.copyWith(
          events: original.events
              .where((event) => event.kind == 'outcome')
              .skip(1)
              .toList(),
        ),
      ]) {
        expect(
          CedarSoloChoice.atBreak(state.copyWith(sessions: {_table: changed})),
          isFalse,
        );
      }
      await table(last: _inHand);
      expect(CedarSoloChoice.atBreak(await store.loadState()), isFalse);
      await store.rememberUserAdvice('换个游戏');
      expect(await store.releaseDeferredSoloGame(clock), isFalse);
      expect((await store.load())!.gameId, _table);
    },
  );

  test(
    'same session local choice is fenced against timed grants, pause and unknown writes',
    () async {
      await table(last: '本轮结束，可以回大厅');
      final exec = await store.beginExecution(gameId: _table, action: '规划下一步');
      final shown = await store.loadState();
      final fence = (await CedarSoloChoice.offer(store, shown, exec))!;
      Future<bool> commit() => CedarSoloChoice.commit(
        store: store,
        shown: shown,
        executionId: exec,
        fence: fence,
        now: clock,
        choice: 'browse',
        lastProgressKey: CedarToyAutonomyEngine.lastProgressKey,
      );
      for (final key in [
        CedarTimedPlayTaskStore.activeKey,
        CedarTimedPlayTaskStore.pendingKey,
        '${CedarToyActivityStore.uncertainWritePrefix}$_table',
      ]) {
        await db.setSetting(key, '{"id":"pending"}');
        expect(await CedarSoloChoice.offer(store, shown, exec), isNull);
        expect(await commit(), isFalse);
        await db.setSetting(key, '');
      }
      final episode = await db.getSetting(
        CedarToyAutonomyEngine.soloEpisodeKey,
      );
      await db.setSetting(
        CedarToyAutonomyEngine.soloEpisodeKey,
        jsonEncode(
          CedarSoloEpisodeState(
            gameId: _table,
            startedAt: clock,
            antiAddictionLevel: CedarAntiAddictionLevel.locked,
          ).toJson(),
        ),
      );
      expect(await CedarSoloChoice.offer(store, shown, exec), isNull);
      expect(await commit(), isFalse);
      await db.setSetting(CedarToyAutonomyEngine.soloEpisodeKey, episode!);
      await store.pause();
      expect(await commit(), isFalse);
      expect((await store.load())!.phase, CedarActivityPhase.paused);
      expect(game.moves, 0);
    },
  );

  test(
    'recent summary counts actions only, not personal instructions and raw payloads',
    () async {
      final original = await table();
      final state = await store.loadState();
      final recent = CedarSoloChoice.recentPlay(
        state.copyWith(
          sessions: {
            _table: original.copyWith(
              adviceNotes: const ['PRIVATE_NOTE'],
              events: [
                ...original.events,
                CedarGameEvent(
                  id: 'x',
                  kind: 'outcome',
                  action: 'cmd',
                  readOnly: false,
                  createdAt: DateTime.now(),
                  inputJson: '{"command":"bonus PRIVATE_PARAM"}',
                  summary: 'PRIVATE_SUMMARY',
                ),
                CedarGameEvent(
                  id: 'y',
                  kind: 'failure',
                  action: 'cmd',
                  readOnly: false,
                  createdAt: DateTime.now(),
                  summary: 'failure',
                ),
              ],
            ),
          },
        ),
        DateTime.now(),
      );
      expect(recent, contains('bj×3'));
      expect(recent, contains('4次操作'));
      expect(recent, isNot(contains('PRIVATE')));
    },
  );

  test('legacy arcade receipts separate queries from play without changing transport safety', () async {
    final original = await table();
    final state = await store.loadState();
    final now = DateTime.now();
    var seq = 0;
    CedarGameEvent event(String command, {String kind = 'outcome', int slot = 1}) =>
        CedarGameEvent.fromJson({
          'id': 'evt-${seq++}', 'kind': kind, 'action': 'cmd',
          'read_only': false, 'created_at': now.millisecondsSinceEpoch,
          'input_json': jsonEncode({'command': command, 'slot': slot}),
          'target_identity': {'slot': slot},
          'summary': _finished,
        });
    final query = event('prize browse');
    expect(query.isQueryFor(_table), isTrue);
    expect(query.isQueryFor('garden'), isFalse);
    expect(query.isReadOnly, isFalse);
    expect(query.toJson()['read_only'], isFalse);
    final events = [
      for (var i = 0; i < 8; i++) event('bj deal 1'),
      for (var i = 0; i < 4; i++) event('slots spin 1'),
      for (var i = 0; i < 3; i++) event('chips'),
      for (var i = 0; i < 3; i++) event('prize browse'),
      for (var i = 0; i < 2; i++) event('prize mine'),
      event('prize buy test', kind: 'failure'),
    ];
    final session = original.copyWith(events: events, guide: 'slot=1-5');
    final recent = CedarSoloChoice.recentPlay(
        state.copyWith(sessions: {_table: session}), now);
    expect(recent, contains('12次操作'));
    expect(recent, contains('bj×8'));
    expect(recent, contains('slots×4'));
    expect(CedarLiveSharePolicy.evidence(session, now), hasLength(12));
    expect(session.repeatsUnchangedRead('cmd', {'command': 'prize browse', 'slot': 1}), isTrue);
    expect(session.repeatsUnchangedRead('cmd', {'command': ' CHIPS '}), isTrue);
    expect(session.repeatsUnchangedRead('cmd', {'command': 'chips'},
        now: now.add(const Duration(hours: 1))), isFalse);
    expect(session.repeatsUnchangedRead('cmd', {'command': 'chips', 'slot': 2}), isFalse);
    expect(session.copyWith(events: [...events, event('slots spin 5')])
        .repeatsUnchangedRead('cmd', {'command': 'chips', 'slot': 1}), isFalse);
    for (final changed in [false, true]) {
      final refreshed = session.copyWith(events: [...events, CedarGameEvent(
        id: 'guide', kind: 'guide', summary: '', createdAt: now,
        action: changed ? 'guide_changed' : '',
      )]);
      expect(refreshed.repeatsUnchangedRead('cmd', {'command': 'chips', 'slot': 1}), !changed);
    }
  });

  test('arcade queries leave three actual solo steps available', () async {
    await store.recordGuide(gameId: _table, guide: _guide);
    final book = CedarPlayOutcomeBookkeeper(db);
    Future<void> submit(String command) async {
      final result = _outcome(_finished);
      final session = await store.recordPlay(
        gameId: _table, action: 'cmd', submittedParams: {'command': command, 'slot': 1},
        outcome: result, mode: CedarParticipationMode.solo, nextActor: 'companion',
        shareLevel: 'quiet', invitationApproved: false,
      );
      await book.record(now: DateTime.now(), session: session, action: 'cmd',
          outcome: result, origin: CedarPlayBookkeepingOrigin.autonomous);
    }
    for (final command in ['prize mine', 'rl spin red 10', 'chips', 'slots spin 20']) {
      await submit(command);
    }
    final before = (await book.loadSoloEpisode())!;
    expect(before.stateChangeCount, 2);
    expect(before.checkpointPending, isFalse);
    expect((await store.loadState()).completedPlayRounds, 2);
    expect(CedarSoloChoice.atBreak(await store.loadState()), isFalse);
    await submit('prize browse');
    await submit('prize buy test');
    final after = (await book.loadSoloEpisode())!;
    expect(after.stateChangeCount, 3);
    expect(after.checkpointPending, isTrue);
    expect((await store.loadState()).completedPlayRounds, 3);
  });

  test(
    'ninth game keeps eight unfinished activities and reclaims a terminal entry first',
    () async {
      for (var i = 0; i < 9; i++) {
        await store.recordGuide(gameId: 'item$i', guide: '单人游戏。cast。');
        await store.recordPlay(
          gameId: 'item$i',
          action: 'cast',
          outcome: _outcome('钓到一条鱼，已入库'),
          mode: CedarParticipationMode.solo,
          nextActor: 'companion',
          shareLevel: 'quiet',
          invitationApproved: false,
        );
      }
      final state = await store.loadState();
      expect(state.sessions, hasLength(9));
      expect(state.sessions['item0']!.lastOutcome, contains('已入库'));
      final map = {
        ...state.sessions,
        'item3': state.sessions['item3']!.copyWith(
          phase: CedarActivityPhase.completed,
        ),
        'item4': state.sessions['item4']!.copyWith(
          phase: CedarActivityPhase.completed,
          pendingTerminalKey: 'owed',
          pendingTerminalSummary: 'later',
        ),
      };
      await db.setSettingsAtomically(
        CedarToyActivityStore.stateSettingValues(state.copyWith(sessions: map)),
      );
      await store.recordGuide(gameId: 'item9', guide: '单人游戏。cast。');
      final updated = await store.loadState();
      expect(updated.sessions.containsKey('item3'), isFalse);
      expect(updated.sessions.containsKey('item4'), isTrue);
      expect(updated.sessions.containsKey('item0'), isTrue);
      expect(updated.sessions.containsKey('item9'), isTrue);
    },
  );

  test(
    'a full bank of unfinished games blocks only new autonomous slots',
    () async {
      final active = await table();
      final state = await store.loadState();
      final sessions = {
        for (var i = 0; i < CedarToyActivityStore.maxAutonomousSessions; i++)
          'item$i': CedarGameSession.fromJson({
            ...active.toJson(),
            'game_id': 'item$i',
            'id': 'session$i',
          }),
      };
      final full = state.copyWith(activeGameId: 'item0', sessions: sessions);
      expect(full.hasAutonomousSlotFor('other'), isFalse);
      expect(full.hasAutonomousSlotFor('item0'), isTrue);
      expect(full.hasAutonomousSlotFor('item9'), isTrue);
      final terminal = full.copyWith(
        sessions: {
          ...sessions,
          'item5': sessions['item5']!.copyWith(
            phase: CedarActivityPhase.completed,
          ),
        },
      );
      expect(terminal.hasAutonomousSlotFor('other'), isTrue);
      await db.setSettingsAtomically(
        CedarToyActivityStore.stateSettingValues(terminal),
      );
      const key = '${CedarToyActivityStore.uncertainWritePrefix}item5';
      await db.setSetting(key, '{"state":"dispatching"}');
      final exec = await store.beginExecution(
        gameId: 'catalog',
        action: '选择游戏',
      );
      await expectLater(
        store.recordGuide(gameId: 'other', guide: _guide, executionId: exec),
        throwsA(isA<CedarExecutionPreemptedException>()),
      );
      await store.finishExecution(executionId: exec);
      final after = await store.loadState();
      expect(
        after.sessions.length,
        CedarToyActivityStore.maxAutonomousSessions,
      );
      expect(after.sessions['item5']!.id, 'session5');
      expect(after.activeGameId, 'item0');
      expect(await db.getSetting(key), isNotEmpty);
    },
  );

  test(
    'legacy and new advice filter non-game fragments without dropping game instructions',
    () async {
      final game = await table();
      final old = game.copyWith(
        adviceNotes: const ['下班下班', '先去吃饭，让gpt跑代码，下午弄好了喊你', '我授权之后你就可以买车啦'],
      );
      await db.setSettingsAtomically(
        CedarToyActivityStore.stateSettingValues(
          (await store.loadState()).copyWith(sessions: {_table: old}),
        ),
      );
      expect((await store.load())!.adviceNotes, isEmpty);
      for (final line in [
        '下班下班',
        '先去吃饭，之后修改代码',
        '鱼缸岛先开车然后去港口',
        '新版本我先开通买车功能',
        '然后下楼上班',
      ]) {
        await store.rememberUserAdvice(line);
      }
      expect((await store.load())!.adviceNotes, isEmpty);
      await store.rememberUserAdvice('鱼缸岛可以买车，街机厅建议试试轮盘。', gameId: _table);
      expect((await store.load())!.adviceNotes, ['街机厅建议试试轮盘']);
    },
  );
}
