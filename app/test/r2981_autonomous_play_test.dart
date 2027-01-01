import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/brain_work_fence.dart';
import 'package:ai_companion_localfirst/core/desire/autonomous_play.dart';
import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:ai_companion_localfirst/core/desire/desire_satisfaction_ledger.dart';
import 'package:ai_companion_localfirst/core/desire/fatigue_affect_controller.dart';
import 'package:ai_companion_localfirst/core/desire/fatigue_affect_policy.dart';
import 'package:ai_companion_localfirst/core/desire/proactive_selection_policy.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_toy_activity.dart';
import 'package:ai_companion_localfirst/core/models/desire_state.dart';
import 'package:ai_companion_localfirst/core/valley/valley_play.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'valley_fishing_test.dart' show Device;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final now = DateTime(2026, 12, 31, 14);
  const arcade = DesireIntent(drive: DriveKey.curiosity, score: .65, wantAction: 'play_game',
      reason: '游戏厅', reasonSource: 'mcp/cedar_game:desire');
  const resume = DesireIntent(drive: DriveKey.curiosity, score: .7, wantAction: 'resume_game',
      reason: '续玩');
  const reset = DesireIntent(drive: DriveKey.curiosity, score: .45, wantAction: 'self_reset_and_resume',
      reason: '允许重置');
  PlayOffer menu(List<DesireIntent> options, {bool available = true,
      bool busy = false, double arcadeLoad = 0, double valleyLoad = 0}) =>
      PlayOffer.combine(arcade: options, available: available, busy: busy, interest: .57,
        fatiguePenalty: 0, arcadeSaturation: arcadeLoad, valleySaturation: valleyLoad);

  test('R29.8.1 only one play candidate even with multiple destinations or a checkpoint', () {
    expect(menu([arcade], available: false).candidates.single, same(arcade));
    expect(menu([arcade], available: false).needsChoice, isFalse);
    expect(menu([], available: false).candidates, isEmpty);
    expect(menu([arcade], busy: true).candidates, isEmpty);
    final two = menu([arcade]);
    expect(two.candidates.single.score, closeTo(.65, 1e-8));
    expect(ProactiveSelectionPolicy.behaviorKindFor(two.candidates.single), 'play_game');
    expect(two.resolve({'choice':'rest'}), 'rest');
    expect(two.resolve({'choice':'valley'}), 'valley');
    expect(two.resolve({'choice':'arcade'}), 'play_game');
    expect(two.resolve({'choice':'arcade_reset'}), isNull);
    expect(two.resolve({'choice':'valley','days':3}), isNull);
    expect(two.resolve({'choice':'island'}), isNull);
    expect(menu([]).resolve({'choice':'arcade'}), isNull);
    expect(menu([resume, reset]).candidates.single.score, .7);
    expect(menu([resume, reset]).resolve({'choice':'arcade'}), 'resume_game');
    expect(menu([resume, reset]).resolve({'choice':'arcade_reset'}), 'self_reset_and_resume');
    expect(menu([arcade], arcadeLoad: .2).candidates.single.score, closeTo(.45, 1e-8));
    expect(menu([arcade], valleyLoad: .2).candidates.single.score, closeTo(.45, 1e-8));
    expect(menu([arcade], valleyLoad: .2, available: false).candidates.single.score, closeTo(.45, 1e-8));
  });

  test('R29.8.1 ordinary play respects wake, fatigue, shared commitments and actual solo checkpoints', () {
    final wake = DateTime(2026, 12, 31, 8, 15);
    expect(AutonomousPlay.awake(now, wake, .2, FatigueAffectSnapshot.neutral), isTrue);
    expect(AutonomousPlay.awake(now, wake, .85, FatigueAffectSnapshot.neutral), isFalse);
    expect(AutonomousPlay.awake(now, wake, .2, const FatigueAffectSnapshot(sleepDebt: .17)), isFalse);
    expect(AutonomousPlay.awake(wake.subtract(const Duration(minutes: 1)), wake,
        .2, FatigueAffectSnapshot.neutral), isFalse);
    CedarToyActivityState session({bool shared = false}) => CedarToyActivityState(
        activeGameId: 'lake', updatedAt: now, sessions: {
      'lake': CedarGameSession(id: 'match', gameId: 'lake', guide: 'guide', guideComplete: true,
          updatedAt: now, phase: CedarActivityPhase.active, invitationApproved: shared,
          mode: shared ? CedarParticipationMode.coPlay : CedarParticipationMode.solo),
    });
    expect(AutonomousPlay.mayLeaveArcade(session(), null), isFalse);
    expect(AutonomousPlay.mayLeaveArcade(session(), 'other'), isFalse);
    expect(AutonomousPlay.mayLeaveArcade(session(), 'match'), isTrue);
    expect(AutonomousPlay.mayLeaveArcade(session(shared:true), 'match'), isFalse);
    expect(ProactiveSelectionPolicy.gameOutcomeStatus('valley_occupied'), 'wait');
  });

  group('R29.8.1 receipts persist together with actual progress', () {
    late AppDatabase db;
    late BrainWorkFence fence;
    setUp(() async {
      db = await AppDatabase.createForTesting(databaseFactoryFfi);
      fence = (await db.captureBrainWorkFence())!;
    });
    tearDown(() async => db.closeForTesting());
    Future<bool> report(String task, {bool progressed = true, bool busy = false,
        bool completed = false, int minutes = 900}) =>
        ValleyPlayFeedback(db).reconcile(fence: fence, now: now, fatigue: .68, task: task,
            busy: busy, progressed: progressed, completed: completed, minutes: minutes);
    Future<int> count() async =>
        (await DesireSatisfactionLedgerController(db).load()).actions['play_game']?.count ?? 0;
    test('R29.9.4 only confirmed progress before takeover is credited, once', () async {
      const task = 'a1234567-1234-1234-1234-123456789abc';
      const saved = <String,Object?>{
        'version':1, 'task':task, 'phase':'failed', 'enabled':true, 'reason':'player_saved',
        'day':1, 'date':'2027-01-01', 'calls':3, 'minutes':90, 'progress':true,
        'blocked':true, 'used':1, 'limit':2, 'sequence':1, 'accepted':false,
      };
      for (final change in [
        {'reason':'player'}, {'reason':'save'}, {'reason':'manual_changed'}, {'reason':'interrupted'},
        {'minutes':0, 'progress':false}, {'phase':'paused'}, {'blocked':false}, {'accepted':true},
      ]) {
        final bad = ValleyPlayState.decode({...saved,...change}, 'permit');
        expect(bad.progressed, isFalse, reason: change.toString());
        await report(bad.task, progressed:bad.progressed, minutes:bad.minutes);
      }
      expect(await count(), 0);
      final ok = ValleyPlayState.decode(saved,'permit');
      expect(ok.handedOff, isTrue);
      expect(ok.completed || ok.available || ok.resumable, isFalse);
      for (var i=0; i<2; i++) {
        await report(ok.task, progressed:ok.progressed, minutes:ok.minutes);
      }
      expect(await count(), 1);
      expect(await db.getSetting(ValleyPlayFeedback.key), contains('"minutes":90'));
    });
    test('status, rejected calls, unknown progress and a changed device never earn satisfaction', () async {
      await report('', completed: true);
      await report('launch-only', busy: true);
      await report('uncertain', progressed: false);
      await report('no-progress', minutes: 0);
      await db.setSetting('runtime_state_epoch_v1', 'restore');
      expect(await report('after-restore'), isFalse);
      expect(await count(), 0);
      expect(await db.getSetting(ValleyPlayFeedback.key), isNull);
    });
    test('concurrent receipts and a resume affect one task once, with a lighter cost for a short outing', () async {
      await Future.wait([report('task-one', minutes: 60), report('task-one', minutes: 60)]);
      await report('task-one', completed: true);
      expect(await count(), 1);
      expect(await db.getSetting(FatigueAffectController.exertionCountKey), '1');
      final fatigue = double.parse((await db.getSetting(FatigueAffectController.debtKey))!);
      final first = (await db.getSetting(ValleyPlayFeedback.key))!;
      expect(first, isNot(contains('task-one')));
      final short = ValleyPlayFeedback.saturation(first, now);
      expect(short, lessThan(.02));
      await report('task-two', completed: true);
      expect(await count(), 2);
      expect(await db.getSetting(FatigueAffectController.exertionCountKey), '2');
      expect(double.parse((await db.getSetting(FatigueAffectController.debtKey))!), greaterThan(2*fatigue));
      final latest = (await db.getSetting(ValleyPlayFeedback.key))!;
      expect(ValleyPlayFeedback.saturation(latest, now), greaterThan(short));
      expect(ValleyPlayFeedback.saturation(latest, now.add(const Duration(hours: 6))), 0);
    });
    test('a signed-channel simulation checks permissions, mutual exclusion, ownership and receipt', () async {
      final device = Device();
      await device.bind();
      String? permit;
      var phase = 'ready', task = '';
      var starts = 0;
      final game = ValleyPlay.inject(device.link, () async => permit,
          (value) async {permit = value;}, (command) async {
        if (command['action'] == 'start') {
          starts++;
          task = command['task'] as String;
          phase = 'starting';
        }
        return {
          'version':1, 'task':task, 'phase':phase, 'enabled':true,
          'reason':'', 'blocked':false, 'progress':phase == 'completed',
          'day':1, 'date':'2026-12-31', 'calls':0, 'minutes':phase == 'completed' ? 840 : 0,
          'used':phase == 'completed' ? 1 : 0, 'limit':2, 'sequence':1,
          'accepted':command['action'] == 'start',
        };
      });
      final service = AutonomousPlay(db, game: game, clock: () => now);
      Future<PlayOffer> offer() => service.offer(origin: fence, arcade: const [arcade],
          session: null, atCheckpoint: false, allowNew: true, now: now, interest: .7,
          arcadeBias: 0, fatigue: .15, affect: FatigueAffectSnapshot.neutral);
      expect((await offer()).needsChoice, isFalse);
      await game.enable(current: () async => true);
      final request = await offer();
      expect(request.needsChoice, isTrue);
      expect(starts, 0);
      const key = 'cedar_toy_action_lease_until';
      expect(await db.tryAcquireLocalLease(key), isTrue);
      expect((await service.start(request)).status, 'wait');
      await db.releaseLocalLease(key);
      await db.setSetting(CedarToyActivityStore.userControlRevisionKey, 'hand-off');
      expect((await service.start(request)).status, 'blocked');
      expect(starts, 0);
      final fresh = await offer();
      expect((await service.start(fresh)).status, 'wait');
      expect(starts, 1);
      expect(await service.occupied(), isTrue);
      expect((await offer()).candidates, isEmpty);
      expect(await count(), 0);
      phase = 'completed';
      expect((await offer()).needsChoice, isTrue);
      await offer();
      expect(await count(), 1);
      expect((await service.start(fresh)).status, 'blocked');
      expect(starts, 1);
      expect(device.factReads, isEmpty);
    });
    test('resume checks visibility before dispatch and keeps the same task when the user opens the game', () async {
      final device = Device();
      await device.bind();
      const task = 'bbccaabb-11aa-42bb-8610-123456780000';
      String? permit;
      final starts = <Object?>[];
      var watching = false;
      final pauses = <Object?>[];
      final game = ValleyPlay.inject(device.link, () async => permit,
          (value) async {permit = value;}, (command) async {
        final resume = command['action'] == 'start';
        if (resume) {
          starts.add(command['task']);
          watching = true;
        }
        if (command['action'] == 'pause') pauses.add(command['task']);
        return {
          'version':1, 'task':task, 'phase':resume ? 'starting' : 'paused', 'enabled':true,
          'reason':'', 'blocked':false, 'progress':true, 'day':1, 'date':'2026-12-31',
          'calls':4, 'minutes':81, 'used':2, 'limit':2, 'sequence':1, 'accepted':resume,
        };
      });
      var clock = now;
      final service = AutonomousPlay(db, game: game, clock: () => clock);
      final grant = await game.enable(current: () async => true);
      expect(grant.resumable, isTrue);
      Future<bool> visible() async => !watching;
      expect((await service.resume('stale', visible)).blocked, isTrue);
      expect((await service.resume(grant.epoch, () async => false)).blocked, isTrue);
      clock = DateTime(2026,12,31,4);
      expect((await service.resume(grant.epoch, visible)).blocked, isTrue);
      clock = now;
      const key = 'cedar_toy_action_lease_until';
      expect(await db.tryAcquireLocalLease(key), isTrue);
      expect((await service.resume(grant.epoch, visible)).blocked, isTrue);
      await db.releaseLocalLease(key);
      expect(starts, isEmpty);
      expect((await service.resume(grant.epoch, visible)).accepted, isTrue);
      expect(watching, isTrue);
      expect(starts, [task]);
      expect(pauses, isEmpty);
      expect(await db.isLocalLeaseHeld(key), isFalse);
    });
  });
}
