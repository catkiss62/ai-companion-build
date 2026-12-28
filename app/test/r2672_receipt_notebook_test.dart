import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_game_arrangements.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_state_merge.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_toy_activity.dart';
import 'package:ai_companion_localfirst/core/mcp/mcp_protocol.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late CedarToyActivityStore activity;
  late CedarGameArrangementStore store;
  late String account;

  CedarGameArrangementStore openNotebook() => CedarGameArrangementStore(
    db,
    receiptAccountReader: () async => account,
  );

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    account = 'fixture-A';
    activity = CedarToyActivityStore(db);
    store = openNotebook();
    await activity.recordGuide(
      gameId: 'arcade',
      gameTitle: '街机厅',
      guide: '单人游戏，每游戏5槽，slot=1-5，cmd chips / prize buy',
    );
  });
  tearDown(() => db.closeForTesting());

  const balance = '💰 筹码 900 ｜ 🏆 winnings 75';
  const dice = '🎲 幸运骰\n拿到骰子。\n（图鉴已记录）\n$balance';
  const bulb = '💡 灯泡\n装好灯泡。\n（图鉴已记录）\n$balance';

  Future<void> play(
    String command,
    String result, {
    int slot = 1,
    bool failed = false,
  }) async {
    final newSave = command == 'new';
    await activity.recordPlay(
      gameId: 'arcade',
      receiptAccount: account,
      action: newSave ? 'new' : 'cmd',
      submittedParams: {
        'slot': slot,
        if (newSave) 'confirm': true else 'command': command,
      },
      outcome: McpToolOutcome(
        content: [McpContentBlock(kind: McpContentKind.text, text: result)],
        isError: failed,
      ),
      mode: CedarParticipationMode.solo,
      nextActor: 'companion',
      shareLevel: 'none',
      invitationApproved: false,
    );
  }

  Future<String> review() async {
    final session = (await activity.load())!;
    return (await store.captureReview(session, receiptAccount: account)).prompt;
  }

  Future<List<CedarGameNote>> receipts() async => (await store.notes())
      .where((note) => note.metadata['kind'] == 'receipt')
      .toList();

  test('receipt review and notebook follow the current account', () async {
    await play('prize buy dice', dice);
    store = openNotebook();
    expect(await review(), allOf(contains('局内记录'), contains('幸运骰')));
    final first = (await receipts()).single;
    expect(first.content, contains('幸运骰'));

    account = 'fixture-B';
    expect(await review(), isNot(contains('幸运骰')));
    expect(await receipts(), isEmpty);
    expect(await store.deleteSnapshot(first), isFalse);
    await play('prize buy bulb', bulb);
    expect(await review(), allOf(contains('灯泡'), isNot(contains('幸运骰'))));
  });

  test('restore epoch invalidates receipts and stale screens', () async {
    await play('prize buy dice', dice);
    final before = (await receipts()).single;
    await db.setSetting('runtime_state_epoch_v1', 'restored-fixture');
    expect(await review(), isNot(contains('幸运骰')));
    expect(await receipts(), isEmpty);
    expect(await store.deleteSnapshot(before), isFalse);
  });

  test('review follows the slot of the most recent actual result', () async {
    await play('prize buy dice', dice);
    await play('prize buy bulb', bulb, slot: 2);
    final session = (await activity.load())!;
    final view = await store.captureReview(session, receiptAccount: account);
    final current = session.planningEvidence(view.receiptOwner);
    expect(current.events.any((e) => e.summary.contains('幸运骰')), isFalse);
    final other = session.planningEvidence(view.receiptOwner, target: {'slot': 1});
    expect(other.events.any((e) => e.summary.contains('灯泡')), isFalse);
    expect(other.lastOutcome, isEmpty);
    expect(await review(), allOf(contains('灯泡'), isNot(contains('幸运骰'))));
    await play('chips', '💰 筹码 900（赌资）\n🏆 winnings 75（兑奖凭证）');
    expect(await review(), allOf(contains('幸运骰'), isNot(contains('灯泡'))));
  });

  test('only a successful new save retires the old slot receipt', () async {
    await play('prize buy dice', dice);
    await play('new', '存档已存在', failed: true);
    expect(await review(), contains('幸运骰'));
    await play('new', '新存档已建立');
    expect(await review(), isNot(contains('幸运骰')));
    expect(await receipts(), isEmpty);
    await play('prize buy bulb', bulb);
    expect(await review(), allOf(contains('灯泡'), isNot(contains('幸运骰'))));
  });

  test('a rejection follows its own slot and never blocks buying in another', () async {
    await play('prize buy bulb', bulb);
    await play('prize buy dice', '🎲 幸运骰 要 120 winnings——你只赢到 75。',
        slot: 2, failed: true);
    final session = (await activity.load())!;
    final view = await store.captureReview(session, receiptAccount: account);
    expect(view.prompt, allOf(contains('120'), isNot(contains('灯泡'))));
    String check(int slot) => view.purchaseIssue(session, 'cmd',
        {'command': 'prize buy dice', 'slot': slot});
    expect(check(1), isEmpty);
    expect(check(2), contains('winnings'));
    expect(view.purchaseIssue(session.copyWith(continuationAction: 'poll'), 'cmd',
        {'command': 'prize buy dice', 'slot': 2}), isEmpty);
    await play('chips', '💰 筹码 400\n🏆 winnings 150', slot: 2);
    expect(await review(), isNot(contains('额度不足')));
  });

  test('a guide change or a restore permits a fresh query without stale feedback', () async {
    await play('chips', '💰 筹码 400\n🏆 winnings 150');
    const params = {'slot': 1, 'command': 'chips'};
    Future<CedarGameSession> currentEvidence() async {
      final session = (await activity.load())!;
      final view = await store.captureReview(session, receiptAccount: account);
      return session.planningEvidence(view.receiptOwner);
    }
    expect((await currentEvidence()).repeatsUnchangedRead('cmd', params), isTrue);
    account = 'fixture-B';
    expect((await currentEvidence()).repeatsUnchangedRead('cmd', params), isFalse);
    expect((await currentEvidence()).lastOutcome, isEmpty);
    account = 'fixture-A';
    await activity.recordGuide(gameId: 'arcade', guide: '新版单人游戏，slot=1-5，cmd chips');
    expect((await currentEvidence()).repeatsUnchangedRead('cmd', params), isFalse);
    expect(await receipts(), isEmpty);
    await play('chips', '💰 筹码 400\n🏆 winnings 150');
    await db.setSetting('runtime_state_epoch_v1', 'restored-fixture');
    expect((await currentEvidence()).repeatsUnchangedRead('cmd', params), isFalse);
  });

  for (final otherSlot in [false, true]) {
    test('deleting a note during commit preserves the move, other slot=$otherSlot', () async {
      if (otherSlot) await play('prize buy bulb', bulb, slot: 2);
      await play('prize buy dice', dice);
      final note = (await receipts()).singleWhere((n) => n.content.contains('幸运骰'));
      final before = (await activity.load())!;
      final plan = await store.captureReview(before, receiptAccount: account);
      final execution = await activity.beginExecution(gameId: 'arcade', action: 'cmd');
      const params = {'slot': 1, 'command': 'chips'};
      const text = '💰 筹码 300\n🏆 winnings 260';
      const outcome = McpToolOutcome(
        content: [McpContentBlock(kind: McpContentKind.text, text: text)],
        isError: false,
      );
      expect(await activity.admitRemoteDispatch(gameId: 'arcade', action: 'cmd',
          params: params, executionId: execution, planningFence: plan.fence), isTrue);
      final delayed = CedarToyActivityStore(db, beforeStateCommit: () async {
        expect(await store.deleteSnapshot(note), isTrue);
      });
      await delayed.recordPlay(gameId: 'arcade', action: 'cmd', receiptAccount: account,
          submittedParams: params, outcome: outcome, mode: CedarParticipationMode.solo,
          nextActor: 'companion', shareLevel: 'quiet', invitationApproved: false,
          executionId: execution, keepExecution: true);
      final after = (await activity.load())!;
      expect(after.events.last.summary, text);
      expect(after.lastOutcome, text);
      expect(after.receiptNotes.containsKey('1'), isFalse);
      expect(after.receiptNotes['2']?.version, before.receiptNotes['2']?.version);
      expect(await receipts(), hasLength(otherSlot ? 1 : 0));
      await activity.resolveRemoteDispatch(gameId: 'arcade', executionId: execution,
          action: 'cmd', authoritative: true, params: params, outcome: outcome);
      expect(await activity.unresolvedWrite('arcade'), isNull);
      expect(await activity.admitRemoteDispatch(gameId: 'arcade', action: 'cmd',
          params: params, executionId: execution, planningFence: plan.fence), isFalse);
      await activity.finishExecution(executionId: execution);
    });
  }

  test('independent writes to the same receipt still conflict', () {
    Map<String, Object?> state(String version) => {
      'sessions': [
        {'id': 'solo', 'game_id': 'arcade', 'receipt_notes': {'1': {'version': version}}},
      ],
    };
    expect(CedarStateMerge.merge(state('base'), state('move'), state('other')), isNull);
  });

  test('stale deletion fails and review never rebuilds deleted notes', () async {
    await play('prize buy dice', dice);
    final old = (await receipts()).single;
    await play('prize buy bulb', bulb);
    expect(await store.deleteSnapshot(old), isFalse);
    final current = (await receipts()).single;
    expect(current.content, contains('灯泡'));
    final beforeDelete = (await activity.load())!;
    expect(await store.deleteSnapshot(current), isTrue);
    final fresh = await store.captureReview(beforeDelete, receiptAccount: account);
    expect(fresh.purchaseIssue(beforeDelete, 'cmd',
        {'command': 'prize buy bulb', 'slot': 1}), isEmpty);
    store = openNotebook();
    expect(await review(), isNot(contains('局内记录')));
    expect(await receipts(), isEmpty);
  });
}
