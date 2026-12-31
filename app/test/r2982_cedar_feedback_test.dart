import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_live_share_policy.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_timed_play_task.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_toy_activity.dart';
import 'package:ai_companion_localfirst/core/mcp/mcp_protocol.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/cedar_task_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late CedarLiveSharePolicy shares;
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    shares = CedarLiveSharePolicy(db);
  });
  tearDown(() => db.closeForTesting());

  const prefix = 'mcp/cedar_game:board:';
  Future<bool> check(String key) => shares.requestedFeedback('cedar-$key', '$prefix$key');
  Future<void> save({
    CedarParticipationMode mode = CedarParticipationMode.coPlay,
    CedarActivityPhase phase = CedarActivityPhase.waitingUser,
    bool approved = true,
    bool active = true,
    Duration age = Duration.zero,
    String terminal = '',
  }) async {
    final now = DateTime.now();
    final at = now.subtract(age);
    final session = CedarGameSession(
      id: 'room', gameId: 'board', guide: '落子', guideComplete: true,
      updatedAt: now, lastOutcomeAt: at, lastAction: 'move',
      nextActor: phase == CedarActivityPhase.completed ? 'finished' : 'user',
      mode: mode, phase: phase, invitationApproved: approved,
      pendingTerminalKey: terminal, pendingTerminalSummary: terminal.isEmpty ? '' : '已结束',
      events: [
        for (final id in ['old', 'move'])
          CedarGameEvent(id: id, kind: 'outcome', summary: '已落子',
              action: 'move', readOnly: false, createdAt: at),
      ],
    );
    final state = CedarToyActivityState(activeGameId: active ? 'board' : '',
        sessions: {'board': session}, updatedAt: now);
    await db.setSetting(CedarToyActivityStore.stateSettingKey, jsonEncode(state.toJson()));
  }

  test('ordinary and directly queued solo progress are both spontaneous', () async {
    for (final mode in [CedarParticipationMode.solo, CedarParticipationMode.puzzle,
        CedarParticipationMode.hybrid]) {
      await save(mode: mode);
      expect(await check('move'), isFalse);
      await CedarToyActivityStore(db).queueDirectShare('cedar-move');
      expect(await check('move'), isFalse);
    }
    await save(mode: CedarParticipationMode.solo, phase: CedarActivityPhase.completed,
        terminal: 'terminal:move');
    expect(await check('terminal:move'), isFalse);
    expect(CedarLiveSharePolicy.isResultReport('cedar-terminal:move', '${prefix}terminal:move'), isTrue);
  });

  test('only a matching current shared outcome qualifies as live feedback', () async {
    await save();
    expect(await check('move'), isTrue);
    expect(await check('old'), isFalse);
    expect(await check('invite'), isFalse);
    expect(await shares.requestedFeedback('cedar-move', 'mcp/cedar_game:other:move'), isFalse);
    expect(await shares.requestedFeedback('cedar-old', '${prefix}move'), isFalse);
    await save(mode: CedarParticipationMode.multiplayer);
    expect(await check('move'), isTrue);
    await save(approved: false);
    expect(await check('move'), isFalse);
    await save(active: false);
    expect(await check('move'), isFalse);
    await save(phase: CedarActivityPhase.paused);
    expect(await check('move'), isFalse);
    await save(age: const Duration(hours: 2));
    expect(await check('move'), isFalse);
    await save(phase: CedarActivityPhase.completed, terminal: 'terminal:move');
    expect(await check('terminal:move'), isTrue);
    expect(await check('move'), isFalse);
    await save(phase: CedarActivityPhase.completed);
    expect(await check('terminal:move'), isFalse);
  });

  test('timed reports require the pending user task and stop qualifying after receipt', () async {
    final store = CedarToyActivityStore(db);
    final tasks = CedarTimedPlayTaskStore(db);
    final session = await store.recordGuide(
        gameId: 'white_room', guide: '单人游戏。start 开始；explore 探索。');
    final staged = await stageCedarTask(db, turnId: 'user', assistantId: 'reply',
        session: session, minutes: 30);
    expect(await commitCedarTask(db, staged), isTrue);
    await tasks.activateCommitted(turnId: 'user');
    const id = 'cedar-report:cedar-task:user';
    const source = 'mcp/cedar_game:white_room:task:cedar-task:user';
    expect(await shares.requestedFeedback(id, source), isFalse);
    await store.recordPlay(
      gameId: 'white_room', action: 'explore', nextActor: 'finished',
      outcome: McpToolOutcome(isError: false,
          content: [McpContentBlock(kind: McpContentKind.text, text: '找到出口，游戏结束。')],
          structuredContent: {'next_actor': 'finished'}),
      mode: CedarParticipationMode.solo, shareLevel: 'quiet', invitationApproved: false,
    );
    await tasks.reconcile(DateTime.now());
    expect(await tasks.queueReport(), id);
    expect(await shares.requestedFeedback(id, source), isTrue);
    expect(await shares.requestedFeedback(id, source.replaceFirst('white_room', 'other')), isFalse);
    expect(await shares.requestedFeedback('cedar-report:stale', source), isFalse);
    final claim = CedarTimedPlayTaskStore.reportClaim((await tasks.pendingReports()).single);
    await commitCedarDelivery(db, claim, messageId: 'cedar-share:$id', content: '这一局结束了。');
    await tasks.queueReport();
    expect(await shares.requestedFeedback(id, source), isFalse);
  });
}
