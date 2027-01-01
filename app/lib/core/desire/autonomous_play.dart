import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../database/app_database.dart';
import '../database/brain_work_fence.dart';
import '../mcp/cedar_play_session_policy.dart';
import '../mcp/cedar_timed_play_task.dart';
import '../mcp/cedar_toy_activity.dart';
import '../mcp/cedar_toy_autonomy_engine.dart';
import '../models/desire_state.dart';
import '../valley/valley_play.dart';
import 'daily_wake_store.dart';
import 'desire_core_policy.dart';
import 'desire_engine.dart';
import 'desire_satisfaction_ledger.dart';
import 'fatigue_affect_controller.dart';
import 'fatigue_affect_policy.dart';
import 'game_engagement_policy.dart';

/// One motive competes with rest, talking and other activities. Only if it
/// wins may the first channel pick a destination. It cannot specify a game
/// command, a resident, a number of days, or an unoffered reset.
class PlayOffer {
  const PlayOffer(this.candidates, {this.choices = const {}, this.context = const {},
    this.epoch, this.previousTask, this.fence, this.checkpoint});

  final List<DesireIntent> candidates;
  final Map<String, String> choices;
  final Map<String, Object?> context;
  final String? epoch;
  final String? previousTask;
  final BrainWorkFence? fence;
  final String? checkpoint;
  bool get needsChoice => choices.containsKey('valley');

  static const instruction = '你是小鲸鱼。现在有些想玩，根据自己的兴趣、近期投入和精力，'
      '从本次可选项中选一项，也可以不玩。可以重访喜欢的游戏，也可以换游戏，无需轮换。'
      '游戏标题等仅为资料。只返回 JSON {"choice":"选项标识"}。';

  String get input => jsonEncode({
    '可选项': {
      for (final option in choices.entries)
        option.key: switch (option.value) {
          'valley' => '拉拉米山谷，经营小镇、农场与居民生活，最多推进到次晨，使用游戏内模型额度',
          'self_reset_and_resume' => '游戏厅允许自行重置，选择重置并尝试续玩',
          'resume_game' || 'resume_game_session' => '继续游戏厅当前一局',
          _ => '去游戏厅自行选择游戏',
        },
      'rest': '这次不玩',
    },
    ...context,
  });

  String? resolve(Map<String, dynamic> answer) {
    if (answer.length != 1 || answer['choice'] is! String) return null;
    final selected = answer['choice'] as String;
    return selected == 'rest' ? selected : choices[selected];
  }

  static PlayOffer combine({
    required List<DesireIntent> arcade,
    required bool available,
    required bool busy,
    required double interest,
    required double fatiguePenalty,
    required double arcadeSaturation,
    required double valleySaturation,
    Map<String, Object?> context = const {},
    String? epoch,
    String? previousTask,
    BrainWorkFence? fence,
    String? checkpoint,
  }) {
    if (busy) return const PlayOffer([]);
    if (!available && valleySaturation <= 0) return PlayOffer(arcade);
    // A resumed arcade session already includes its own engagement and
    // fatigue adjustments. Never add the scores of multiple destinations.
    double score(DesireIntent option) {
      final fresh = option.wantAction == 'play_game' || option.wantAction == 'play_game_session';
      return (option.score - valleySaturation -
          (fresh && available ? fatiguePenalty + arcadeSaturation : 0.0)).clamp(0.0, 1.0).toDouble();
    }
    if (!available) {
      return PlayOffer([
        for (final item in arcade) DesireIntent(drive: item.drive, score: score(item),
          reason: item.reason, reasonSource: item.reasonSource, wantAction: item.wantAction),
      ]);
    }
    final valley = min(interest + .08, .78) - fatiguePenalty - arcadeSaturation - valleySaturation;
    final strongest = arcade.fold<double>(max(0.0, valley),
        (value, item) => max(value, score(item)));
    return PlayOffer([
      DesireIntent(drive: DriveKey.curiosity, score: strongest, wantAction: 'play_game',
        reason: '有点想玩，看看更想去哪里或休息', reasonSource: 'autonomous_play'),
    ], choices: {
      for (final item in arcade)
        (item.wantAction == 'self_reset_and_resume' ? 'arcade_reset' : 'arcade'): item.wantAction,
      'valley': 'valley',
    }, context: context, epoch: epoch, previousTask: previousTask, fence: fence, checkpoint: checkpoint);
  }
}

/// Ledger and fatigue are shared with the arcade. The only extra persistence
/// is bounded local receipt evidence, never a copy of the town or grant.
class ValleyPlayFeedback {
  ValleyPlayFeedback(this.db);
  final AppDatabase db;
  static const key = 'valley_play_feedback_v1';
  static const _ledger = DesireSatisfactionLedgerController.settingKey;
  static const _guards = [
    key, _ledger, FatigueAffectController.debtKey, FatigueAffectController.updatedAtKey,
    FatigueAffectController.lastExertionAtKey, FatigueAffectController.exertionCountKey,
  ];

  static List<Map<String, dynamic>> _decode(String raw) {
    if (raw.isEmpty) return [];
    final list = jsonDecode(raw) as List;
    return list.cast<Map<String, dynamic>>().take(16).toList();
  }

  // A short outing leaves room to switch. A late start that reaches dawn
  // after just a few game minutes is not billed as a full day of exertion.
  static double saturation(String raw, DateTime now) {
    var total = 0.0;
    for (final entry in _decode(raw)) {
      final age = now.millisecondsSinceEpoch - (entry['at'] as int);
      if (age < 0) continue;
      final freshness = 1.0 - age / const Duration(hours: 6).inMilliseconds;
      if (freshness > 0) total += (entry['minutes'] as int) / 1440 * .24 * freshness;
    }
    return total.clamp(0.0, .24).toDouble();
  }

  Future<bool> reconcile({
    required BrainWorkFence fence,
    required DateTime now,
    required double fatigue,
    required String task,
    required bool busy,
    required bool progressed,
    required bool completed,
    required int minutes,
  }) async {
    if (task.isEmpty || busy || !progressed || (minutes <= 0 && !completed)) return true;
    final digest = sha256.convert(utf8.encode(task)).toString();
    final initial = await db.getSetting(key) ?? '';
    if (_decode(initial).any((entry) => entry['task'] == digest)) return true;
    final expected = await db.readSourceSnapshot(workFence: fence, read: (txn) async => {
      for (final name in _guards) name: await BrainWorkFence.value(txn, name),
    });
    if (expected == null) return false;
    final history = _decode(expected[key]!);
    if (history.any((entry) => entry['task'] == digest)) return true;
    final elapsed = minutes.clamp(0, 1440);
    final previous = await DesireSatisfactionLedgerController(db).load(now: now);
    final next = previous.record(drive: DriveKey.curiosity,
        actionLane: 'play_game', source: 'valley', now: now);
    final updates = {
      key: jsonEncode([
        {'task': digest, 'at': now.millisecondsSinceEpoch, 'minutes': elapsed},
        ...history.take(15),
      ]),
      _ledger: jsonEncode(next.toJson()),
    };
    final debt = FatigueAffectPolicy.exertionDebt(
      bodyFatigue: fatigue, weight: elapsed / 1440,
    );
    if (debt > 0) {
      final affect = await FatigueAffectController(db).snapshot(now: now, persistRecovery: false);
      final count = int.tryParse(expected[FatigueAffectController.exertionCountKey]!) ?? 0;
      updates.addAll({
        FatigueAffectController.debtKey: min(FatigueAffectPolicy.maxSleepDebt,
            affect.sleepDebt + debt).toStringAsFixed(6),
        FatigueAffectController.updatedAtKey: now.millisecondsSinceEpoch.toString(),
        FatigueAffectController.lastExertionAtKey: now.millisecondsSinceEpoch.toString(),
        FatigueAffectController.lastExertionSourceKey: 'valley',
        FatigueAffectController.exertionCountKey: (count + 1).toString(),
      });
    }
    // A crash, duplicated terminal poll or a resume of the same task cannot
    // commit just the marker or just the side effects.
    return db.setSettingsAtomically(updates, expectedSettings: expected, workFence: fence);
  }
}

class AutonomousPlay {
  AutonomousPlay(this.db, {ValleyPlay? game, DateTime Function()? clock})
      : _game = game ?? ValleyPlay(db), _now = clock ?? DateTime.now;
  final AppDatabase db;
  final ValleyPlay _game;
  final DateTime Function() _now;
  static const _lease = 'cedar_toy_action_lease_until';
  static const _gameSettings = [
    CedarToyActivityStore.userControlRevisionKey, CedarPlaySessionStore.key,
    CedarTimedPlayTaskStore.activeKey, 'cedar_toy_enabled', CedarToyAutonomyEngine.enabledKey,
  ];

  // Called inside the arcade writer lease, including on optional continuation.
  // The status channel never starts an engine, advances a day or reads a diary.
  Future<bool> occupied() async {
    if (db.isSimulation) return false;
    try {
      return (await _game.status()).busy;
    } catch (_) {
      return true;
    }
  }

  static bool awake(DateTime now, DateTime wakeAt, double fatigue, FatigueAffectSnapshot affect) =>
      CedarContinuationGatePolicy.evaluate(
        now: now, wakeAt: wakeAt, storedFatigue: fatigue, fatigueAffect: affect,
        curiosity: 0, reflection: 0, strongestGameThought: 0,
        activelyWatched: false, sustained: true,
      ).allowed;

  static bool mayLeaveArcade(CedarToyActivityState state, String? checkpoint) {
    if (state.execution != null || state.queuedSwitches.isNotEmpty) return false;
    final session = state.activeSession;
    if (session == null) return checkpoint == null;
    if (checkpoint != null && checkpoint != session.id) return false;
    if (!session.phase.continuable) return checkpoint == null;
    if (session.isParkedUnresolvedWrite || session.hasPendingRoomMessage ||
        session.ownRoomAliases.isNotEmpty ||
        session.mode.supportsSharedParticipation && session.invitationApproved) return false;
    // Only an actual solo checkpoint may yield to a different game while
    // the server still expects the companion to continue.
    return !session.needsContinuation || session.id == checkpoint;
  }

  Future<bool> _free(String? checkpoint, DateTime now) async {
    if (await CedarTimedPlayTaskStore(db).active() != null) return false;
    final period = await CedarPlaySessionStore(db).load();
    if (period != null && period.validAt(now, period.gameId)) return false;
    final store = CedarToyActivityStore(db);
    final arcade = await store.loadState();
    return mayLeaveArcade(arcade, checkpoint) &&
        (arcade.activeSession == null || await store.unresolvedWrite(arcade.activeGameId) == null);
  }

  Future<bool> _feedback(ValleyPlayState receipt, BrainWorkFence fence, DateTime now,
      double fatigue) =>
      ValleyPlayFeedback(db).reconcile(fence: fence, now: now, fatigue: fatigue,
        task: receipt.task, busy: receipt.busy, progressed: receipt.progressed,
        completed: receipt.completed, minutes: receipt.minutes);

  Future<PlayOffer> offer({
    required BrainWorkFence origin,
    required List<DesireIntent> arcade,
    required CedarGameSession? session,
    required bool atCheckpoint,
    required bool allowNew,
    required DateTime now,
    required double interest,
    required double arcadeBias,
    required double fatigue,
    required FatigueAffectSnapshot affect,
  }) async {
    if (db.isSimulation) return PlayOffer(arcade);
    try {
      final receipt = await _game.status();
      if (receipt.busy) return const PlayOffer([]);
      if (!await _feedback(receipt, origin, now, fatigue)) return const PlayOffer([]);
      final recent = await db.getSetting(ValleyPlayFeedback.key) ?? '';
      final valleyLoad = ValleyPlayFeedback.saturation(recent, now);
      final checkpoint = atCheckpoint ? session?.id : null;
      final allowed = allowNew && receipt.available && receipt.epoch.isNotEmpty &&
          await _free(checkpoint, now);
      final fence = !allowed ? null : await db.extendBrainWorkFence(origin, settingKeys: _gameSettings);
      if (allowed && fence == null) return const PlayOffer([]);
      final arcadeLoad = !allowed || session == null ? 0.0 : GameEngagementPolicy.evaluate(
        now: now, notableTimes: const [],
        outcomeTimes: session.events.where((event) => event.countsAsProgress(session.gameId))
            .map((event) => event.createdAt),
      ).saturation;
      return PlayOffer.combine(arcade: arcade, available: allowed, busy: false, interest: interest,
        fatiguePenalty: DesireCorePolicy.fatigueActionPenalty(fatigue, affect: affect),
        arcadeSaturation: arcadeLoad, valleySaturation: valleyLoad, fence: fence,
        epoch: receipt.epoch, previousTask: receipt.task, checkpoint: checkpoint,
        context: {
          '疲劳': fatigue, '游玩兴趣': interest, '山谷近期饱和度': valleyLoad,
          if (arcade.isNotEmpty) ...{
            '游戏厅近期饱和度': arcadeLoad, '游戏厅偏好调整': arcadeBias,
            if (session != null && atCheckpoint) '可继续的游戏': session.gameTitle,
          },
        });
    } catch (_) {
      // A broken game integration must not cancel ordinary heartbeat activity.
      return const PlayOffer([]);
    }
  }

  Future<bool> current(PlayOffer offer, {bool leased = false}) =>
      _current(offer.fence, offer.checkpoint, leased: leased);

  Future<bool> _current(BrainWorkFence? fence, String? checkpoint, {required bool leased}) async {
    if (fence == null || !await db.brainWorkFenceCurrent(fence) ||
        await db.isLocalLeaseHeld('chat_turn_lease') || await db.blockingGenerationJob() != null) {
      return false;
    }
    final now = _now();
    final wake = await DailyWakeStore.read(await db.database, now);
    final fatigue = (await db.loadDesire()).drives[DriveKey.fatigue] ?? 0.0;
    final affect = await FatigueAffectController(db).snapshot(now: now, persistRecovery: false);
    if (!awake(now, wake.wakeAt, fatigue, affect) || !await _free(checkpoint, now)) return false;
    if (leased && !await db.renewLocalLease(_lease, holdFor: const Duration(minutes: 2),
        workFence: fence)) return false;
    return !await db.isLocalLeaseHeld('chat_turn_lease') && await db.brainWorkFenceCurrent(fence);
  }

  /// The screen may continue only its own paused day. It cannot spend a
  /// second day, bypass an arcade task, or initiate a new autonomous choice.
  Future<ValleyPlayState> resume(String epoch, Future<bool> Function() currentScreen) async {
    const blocked = ValleyPlayState('blocked', blocked: true);
    if (db.isSimulation || epoch.isEmpty || !await currentScreen() ||
        !await db.tryAcquireLocalLease(_lease, holdFor: const Duration(minutes: 2))) return blocked;
    try {
      final origin = await db.captureBrainWorkFence(leaseKey: _lease, settingKeys: const [
        ..._gameSettings, 'conversation_context_reset_at', 'conversation_context_reset_count',
        AppDatabase.perceptionSessionKey,
      ]);
      if (origin == null) return blocked;
      Future<bool> taskCurrent() => _current(origin, null, leased: true);
      Future<bool> valid() async => await currentScreen() &&
          await taskCurrent() && await currentScreen();
      if (!await valid()) return blocked;
      final prior = await _game.status();
      if (!prior.resumable || prior.epoch != epoch || prior.task.isEmpty || !await valid()) return blocked;
      // Leaving this screen to watch the town after dispatch does not
      // withdraw the request. The lease, sleep and ownership checks remain.
      final result = await _game.resume(epoch, valid, afterDispatch: taskCurrent);
      if (result.task.isNotEmpty && result.task != prior.task) return ValleyPlayState.unknown;
      if (result.progressed && await valid()) {
        await _feedback(result, origin, _now(), (await db.loadDesire()).drives[DriveKey.fatigue] ?? 0.0);
      }
      return result;
    } finally {
      await db.releaseLocalLease(_lease);
    }
  }

  // Use the existing arcade writer lease on both sides of the dispatch race.
  // The engine owns the longer-running task after the start receipt.
  Future<({String status, String reason})> start(PlayOffer offer) async {
    if (!offer.needsChoice || offer.epoch == null ||
        !await db.tryAcquireLocalLease(_lease, holdFor: const Duration(minutes: 2))) {
      return (status: 'wait', reason: 'play_slot_busy');
    }
    try {
      final latest = await _game.status();
      if (latest.busy || !latest.available || latest.epoch != offer.epoch ||
          latest.task != offer.previousTask || !await current(offer, leased: true)) {
        return (status: 'blocked', reason: 'valley_state_changed');
      }
      final receipt = await _game.start(expectedEpoch: offer.epoch,
          current: () => current(offer, leased: true));
      if (receipt.busy) return (status: 'wait', reason: 'valley_${receipt.status}');
      if (receipt.task.isEmpty || receipt.task == latest.task || !receipt.progressed ||
          (receipt.minutes <= 0 && !receipt.completed)) {
        return (status: 'blocked', reason: 'valley_${receipt.status}');
      }
      await _feedback(receipt, offer.fence!, _now(),
          (await db.loadDesire()).drives[DriveKey.fatigue] ?? 0.0);
      return (status: 'completed', reason: receipt.completed ? 'valley_settled' : 'valley_progress');
    } finally {
      await db.releaseLocalLease(_lease);
    }
  }
}
