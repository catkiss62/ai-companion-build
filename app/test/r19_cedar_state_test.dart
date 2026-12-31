import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_game_protocol.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_play_outcome_bookkeeper.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_solo_episode_policy.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_timed_play_task.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_toy_activity.dart';
import 'package:ai_companion_localfirst/core/mcp/mcp_protocol.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

McpToolOutcome _reply(Object data) => McpToolOutcome(
    content: const [], isError: false, structuredContent: data);

McpToolOutcome _text(String value) => McpToolOutcome(
    content: [McpContentBlock(kind: McpContentKind.text, text: value)], isError: false);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late CedarToyActivityStore store;
  late CedarTimedPlayTaskStore tasks;

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    store = CedarToyActivityStore(db);
    tasks = CedarTimedPlayTaskStore(db);
    await store.recordGuide(gameId: 'bar', guide: '单人游戏。action="status" 查询，action="serve" 操作。');
  });
  tearDown(() => db.closeForTesting());

  Future<CedarGameSession> play(String action, McpToolOutcome outcome,
      {Map<String, Object?> params = const {}, String execution = ''}) =>
      store.recordPlay(
        gameId: 'bar', action: action, submittedParams: params, outcome: outcome,
        mode: CedarParticipationMode.solo, nextActor: 'companion',
        shareLevel: 'quiet', invitationApproved: false,
        executionId: execution, keepExecution: execution.isNotEmpty,
      );

  Future<Map<String, dynamic>> startTask({String game = 'bar'}) async {
    final task = <String, dynamic>{
      'id': 'cedar-task:r19', 'gameId': game, 'sessionId': (await store.loadSession(game))!.id,
      'startedAt': DateTime.now().millisecondsSinceEpoch, 'progressCount': 0,
      'minutes': 1, 'usedMs': 0, 'turnId': 'r19',
    };
    await db.setSetting(CedarTimedPlayTaskStore.activeKey, jsonEncode(task));
    return task;
  }

  test('24-1 mismatched recovery never replaces the prior event or continuation', () async {
    await play('serve', _text('原先的进度'));
    final write = await store.beginExecution(gameId: 'bar', action: 'serve');
    expect(await store.admitRemoteDispatch(gameId: 'bar', action: 'serve',
        params: {'save_slot': 1}, executionId: write), isTrue);
    await store.markWriteOutcomeUncertain(gameId: 'bar', action: 'serve',
        params: {'save_slot': 1}, executionId: write);
    final query = await store.beginExecution(gameId: 'bar', action: 'status');
    final before = (await store.loadSession('bar'))!;
    expect(jsonDecode(before.continuationParamsJson)['save_slot'], 1);
    const target = {'slot': 1};
    for (final bad in [<String, int>{}, {'slot': 2}, {'slot': 1, 'slot_id': 2}]) {
      expect(await store.admitRemoteDispatch(gameId: 'bar', action: 'status',
          params: bad, executionId: query), isFalse);
      await expectLater(play('status', _reply({'coins': 22}), params: bad, execution: query),
          throwsStateError);
    }
    expect(await store.admitRemoteDispatch(gameId: 'bar', action: 'status',
        params: target, executionId: query), isTrue);
    for (final action in ['get_result', 'inventory', 'rooms']) {
      final prior = _reply({'slot': 1, 'score': 8});
      expect(await store.admitRemoteDispatch(gameId: 'bar', action: action,
          params: target, executionId: query), action == 'rooms');
      await expectLater(play(action, prior, params: target, execution: query), throwsStateError);
      await store.resolveRemoteDispatch(gameId: 'bar', action: action, executionId: query,
          authoritative: true, params: target, outcome: prior);
      expect((await store.loadSession('bar'))!.toJson(), before.toJson());
      expect(await store.unresolvedWrite('bar'), isNotNull);
    }
    for (final bad in [
      _reply({'data': {'slot_id': 2, 'coins': 22}, 'viewer_url': 'https://example.invalid/other'}),
      _reply({'state': {'saveSlot': 2, 'inventory': []}}),
      _text(jsonEncode({'snapshot': {'game_id': 'duel', 'board': ['X']}})),
      _reply({'slot': 1, 'state': {'turn': 4, 'hint': '继续'}}),
    ]) {
      await expectLater(play('status', bad, params: target, execution: query), throwsStateError);
      await store.resolveRemoteDispatch(gameId: 'bar', action: 'status', executionId: query,
          authoritative: true, params: target, outcome: bad);
      expect((await store.loadSession('bar'))!.toJson(), before.toJson());
      expect(await store.unresolvedWrite('bar'), isNotNull);
      expect(await store.admitRemoteDispatch(gameId: 'bar', action: 'serve',
          params: target, executionId: query), isFalse);
    }
    final valid = _reply({'slot_id': '1', 'state': {'balance': 0}});
    final after = await play('status', valid, params: target, execution: query);
    expect(after.lastOutcome, contains('balance'));
    expect(after.events.length, before.events.length + 1);
    await store.resolveRemoteDispatch(gameId: 'bar', action: 'status', executionId: query,
        authoritative: true, params: target, outcome: valid);
    expect(await store.unresolvedWrite('bar'), isNull);
    await store.finishExecution(executionId: query);
  });

  test('24-7 no confirmation from hints, turn fields, prompt text or scalar payloads', () {
    const target = {'room_id': 'R'};
    for (final payload in <Object>[
      {'ok': true, 'status': 'playing', 'your_turn': true, 'next_actor': 'companion'},
      {'turn_hint': '到你了', 'round': 4, 'prompt': '选择动作'},
      {'text': '提示：请查看背包：请先选择'}, {'state': {'turn': 3}},
      {'result': jsonEncode({'data': {'turn_number': 3, 'notice': '稍候'}})},
      {'state': {'description': '已收到'}}, {'unknown': true},
      '第3轮，轮到你了', '结果未知', '目前无法确认真实状态', '位置：未知', 42,
    ]) {
      expect(CedarStateSnapshotPolicy.accepts(_reply(payload), target), isFalse, reason: '$payload');
    }
    expect(CedarStateSnapshotPolicy.accepts(_text('请稍后重试'), target), isFalse);
    expect(CedarStateSnapshotPolicy.accepts(_reply({'room_id': 'X', 'board': ['X']}), target), isFalse);
    for (final outcome in [
      _reply({'room_id': 'R', 'turn': 4, 'board': ['X']}),
      _reply({'data': {'inventory': []}}), _reply({'state': {'位置': '入口'}}),
      _reply({'text': '真实结果：status'}), _text('同一槽的真实状态'),
      _text('提示：请先查看背包\n余额：0'),
    ]) {
      expect(CedarStateSnapshotPolicy.accepts(outcome, target), isTrue, reason: outcome.text);
    }
  });

  test('24-3 result reads cost no move or remote write slot, including prefixed actions', () async {
    final book = CedarPlayOutcomeBookkeeper(db);
    await startTask();
    for (final action in ['get_result', 'sins_virtues_get_result', 'serve']) {
      final read = action != 'serve';
      final reply = _text(read ? '旧局已结束' : '送出了第一杯');
      final execution = await store.beginExecution(gameId: 'bar', action: action);
      expect(await store.admitRemoteDispatch(gameId: 'bar', action: action, params: {},
          executionId: execution), isTrue);
      expect(await store.unresolvedWrite('bar'), read ? isNull : isNotNull);
      final session = await play(action, reply, execution: execution);
      expect(session.events.last.isReadOnly, read);
      expect(CedarSoloEpisodePolicy.isStateChangingAction(action), !read);
      await book.record(now: DateTime.now(), session: session, action: action,
          outcome: reply, origin: CedarPlayBookkeepingOrigin.autonomous);
      await store.resolveRemoteDispatch(gameId: 'bar', executionId: execution,
          action: action, authoritative: true, outcome: reply);
      await store.finishExecution(executionId: execution);
      final count = read ? 0 : 1;
      expect((await book.loadSoloEpisode())!.stateChangeCount, count);
      expect((await tasks.active())!['progressCount'], count);
      expect((await store.loadState()).completedPlayRounds, count);
    }
    expect(CedarPlatformActionPolicy.isReadOnlyCall('cmd', {'command': 'get_result'}), isTrue);
    expect(CedarPlatformActionPolicy.isReadOnlyCall('cmd', {'command': 'get_result; serve'}), isFalse);
    expect(CedarPlatformActionPolicy.isReadOnlyCall('get_result', {'message': '你好'}), isFalse);
  });

  for (final purchased in [false, true]) {
    test('R29.7.18 prize receipts agree across live and recovered progress, bought=$purchased', () async {
      const game = 'arcade';
      const short = '🎩 礼帽 要 100 winnings——你只赢到 20。';
      const owned = '🎩 礼帽？你已经有了。prize mine 看看。';
      const paid = '🎲 幸运骰\n拿到骰子。\n（图鉴已记录）\n💰 筹码 900 ｜ 🏆 winnings 75';
      await store.recordGuide(gameId: game, guide: '单人游戏，每游戏5槽，slot=1-5，cmd chips / prize buy');
      final task = await startTask(game: game);
      final book = CedarPlayOutcomeBookkeeper(db);
      for (final step in [
        (command:'prize buy hat', response:short, refused:true, query:false),
        (command:'prize buy hat', response:owned, refused:true, query:false),
        (command:'prize mine', response:'【我的兑奖券】', refused:false, query:true),
        if (purchased) (command:'prize buy dice', response:paid, refused:false, query:false),
      ]) {
        final params = {'command':step.command, 'slot':1};
        final outcome = CedarPlatformActionPolicy.normalizeOutcome(_text(step.response));
        expect(outcome.isError, isFalse); // Successful MCP transport, no model verdict.
        final session = await store.recordPlay(gameId:game, action:'cmd', submittedParams:params,
            mode:CedarParticipationMode.solo, nextActor:'companion', receiptAccount:'fixture',
            outcome:outcome, shareLevel:'quiet', invitationApproved:false);
        final event = session.events.last;
        expect(event.kind, 'outcome');
        expect(event.isQueryFor(game), step.query);
        expect(event.declinedPurchase(game), step.refused);
        expect(event.declinedPurchase('other'), isFalse);
        if (step.refused) {
          expect(event.isReadOnly, isFalse);
          expect(CedarGameEvent.fromJson({...event.toJson(), 'target_identity': {'slot':2}})
              .declinedPurchase(game), isFalse);
          expect(session.receiptNotes.values.single.issue(step.command, DateTime.now()), isNotEmpty);
        }
        await book.record(now:DateTime.now(), session:session, action:'cmd',
            outcome:outcome, origin:CedarPlayBookkeepingOrigin.autonomous);
        final count = step.response == paid ? 1 : 0;
        expect((await book.loadSoloEpisode())!.stateChangeCount, count);
        expect((await store.loadState()).completedPlayRounds, count);
        expect((await tasks.active())!['progressCount'], count);
      }
      // Simulate interruption between storing the last event and updating the task.
      await db.setSetting(CedarTimedPlayTaskStore.activeKey, jsonEncode(task));
      expect(await tasks.finish(task, usedMs:60000, reason:'budget_complete'), isTrue);
      final report = (await tasks.pendingReports()).single;
      expect(report['reason'], purchased ? 'budget_complete' : 'no_progress');
      expect(report['progressCount'], purchased ? 1 : 0);
      expect((report['outcomes'] as List).map((e) => e['text']), purchased ? [paid] : <String>[]);
    });
  }

  for (final advanced in [false, true]) {
    test('24-2 live and recovered counts exclude refusals and repeated reads ($advanced)', () async {
      final task = await startTask();
      for (final text in ['答错了', '库存不足，客人尚未购买，库存与资金都没有变化', '局面没有变化']) {
        final session = await play('serve', _text(text));
        expect(session.events.last.kind, 'outcome');
        await tasks.recordProgress(session);
      }
      await tasks.recordProgress(await play('get_result', _text('上局结果')));
      expect((await tasks.active())!['progressCount'], 0);
      if (advanced) {
        final step = await play('serve', _text('送出了第一杯'));
        await tasks.recordProgress(step);
        await tasks.recordProgress(step);
        expect((await tasks.active())!['progressCount'], 1);
        await play('serve', _text('送出了第二杯')); // Interrupted before bookkeeping.
      }
      await play('serve', _text('动作未执行'));
      expect(await tasks.finish(task, usedMs: 60000, reason: 'budget_complete'), isTrue);
      final report = (await tasks.pendingReports()).single;
      expect(report['reason'], advanced ? 'budget_complete' : 'no_progress');
      expect(report['progressCount'], advanced ? 2 : 0);
      expect((report['outcomes'] as List).map((e) => e['text']),
          advanced ? ['送出了第一杯', '送出了第二杯'] : <String>[]);
    });
  }
}
