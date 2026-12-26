import '../illustration/illustration_worker.dart';
import '../mcp/cedar_play_session_policy.dart';
import 'dart:math';

import '../ai/durable_generation_recovery.dart';
import '../ai/generation_cancellation.dart';
import '../ai/memory_extractor.dart';
import '../database/app_database.dart';
import '../diagnostics/runtime_error_category.dart';
import '../desire/proactive_engine.dart';
import '../models/desire_state.dart';
import '../presence/background_presence_policy.dart';
import '../phone/simulated_phone_repository.dart';
import '../phone/calendar_reminder_followup.dart';
import '../immersive/immersive_archive_worker.dart';
import '../model_dialogue/model_dialogue_archive_worker.dart';
import '../phone/companion_album_discovery_engine.dart';

class RecoveryCycleResult {
  const RecoveryCycleResult({
    required this.state,
    required this.nextDelay,
    this.generationRecovered = false,
    this.proactiveReason = '',
    this.heartbeatAdvanced = false,
  });

  final String state;
  final Duration nextDelay;
  final bool generationRecovered;
  final String proactiveReason;
  final bool heartbeatAdvanced;
}

/// Coordinates durable recovery queues. Queue polling and the companion's
/// inner-life heartbeat deliberately use separate clocks: a job retry due in a
/// few seconds must never make Desire/Thought tick at that same frequency.
class RecoveryOrchestrator {
  RecoveryOrchestrator({
    required this.db,
    required this.generationRecovery,
    required this.memoryExtractor,
    required this.proactive,
    Random? random,
  }) : _random = random ?? Random();

  final AppDatabase db;
  final DurableGenerationRecovery generationRecovery;
  final MemoryExtractor memoryExtractor;
  final ProactiveEngine proactive;
  final Random _random;

  static const _orchestratorLease = 'recovery_orchestrator_lease_until';
  static const _nextHeartbeatKey = 'recovery_orchestrator_next_heartbeat_at';

  Future<RecoveryCycleResult> runOnce({
    String wakeReason = 'scheduled',
    bool allowProactive = true,
  }) async {
    await db.ensureReady();
    IllustrationWorker(db).start();
    try {
      await ImmersiveArchiveWorker(db).drainOne();
    } catch (_) {
      // A pending archive remains durable and must not block other recovery.
    }
    try {
      await ModelDialogueArchiveWorker(db).drainOne();
    } catch (_) {
      // A failed dialogue archive stays queued without blocking other work.
    }
    final reminders = CalendarReminderFollowup(db);
    try {
      await reminders.deliverOne();
    } on GenerationSuspendedByRuntimeGateException {
      rethrow;
    } catch (error) {
      // Reminder delivery is an independent lane. A missing platform method
      // or one failed reminder must not abort every Desire/Thought heartbeat.
      await db.setSetting(
        'calendar_reminder_followup_last_error_category',
        classifyRuntimeError(error),
      );
      await db.setSetting(
        'calendar_reminder_followup_last_error_at',
        DateTime.now().millisecondsSinceEpoch.toString(),
      );
    }
    final phoneRepository = SimulatedPhoneRepository(db);
    try {
      await phoneRepository.maintainAlbum();
      await phoneRepository.refreshIfDue();
    } on GenerationSuspendedByRuntimeGateException {
      rethrow;
    } catch (error) {
      // Phone upkeep is optional; a persistent failure must not prevent the
      // independent Desire/Thought heartbeat on every background wake.
      await db.setSetting('phone_upkeep_last_error_category', classifyRuntimeError(error));
      await db.setSetting('phone_upkeep_last_error_at',
          DateTime.now().millisecondsSinceEpoch.toString());
    }
    if (!await db.brainWorkAllowed()) {
      return const RecoveryCycleResult(
        state: 'inactive_brain',
        nextDelay: Duration(minutes: 10),
      );
    }
    final acquired = await db.tryAcquireLocalLease(
      _orchestratorLease,
      holdFor: const Duration(minutes: 6),
    );
    if (!acquired) {
      return const RecoveryCycleResult(
        state: 'orchestrator_busy',
        nextDelay: Duration(seconds: 8),
      );
    }

    final startedAt = DateTime.now();
    try {
      await _markStarted(startedAt, wakeReason);
      var generationRecovered = false;
      try {
        generationRecovered = await generationRecovery.recoverOne();
      } on GenerationSuspendedByRuntimeGateException {
        throw const _RecoveryOrchestratorOwnershipLost();
      } catch (error) {
        // A broken retry remains durable; its failure must not permanently
        // starve the separate local heartbeat. The blocking-job check below
        // still prevents a second visible reply while that turn is running.
        await db.setSetting('generation_recovery_last_error_category', classifyRuntimeError(error));
        await db.setSetting('generation_recovery_last_error_at',
            DateTime.now().millisecondsSinceEpoch.toString());
      }
      await _guardOrchestratorOwnership();
      try {
        await memoryExtractor.drainPending(
          retryIfBusy: false,
          maxJobs: 2,
        );
      } on GenerationSuspendedByRuntimeGateException {
        throw const _RecoveryOrchestratorOwnershipLost();
      } catch (error) {
        await db.setSetting('memory_drain_last_error_category', classifyRuntimeError(error));
        await db.setSetting('memory_drain_last_error_at',
            DateTime.now().millisecondsSinceEpoch.toString());
      }
      await _guardOrchestratorOwnership();

      if (await db.blockingGenerationJob() == null) {
        final albumDiscovery = CompanionAlbumDiscoveryEngine(db: db);
        try {
          final albumState = await albumDiscovery.runOneIfDue();
          await db.setSetting('companion_album_last_worker_state', albumState);
          if (albumState != 'failed') {
            await db.setSetting('companion_album_last_error', '');
          }
        } on GenerationSuspendedByRuntimeGateException {
          throw const _RecoveryOrchestratorOwnershipLost();
        } catch (albumError) {
          await db.setSetting(
            'companion_album_last_error',
            _compact(albumError.toString(), 360),
          );
        } finally {
          albumDiscovery.close();
        }
      }
      await _guardOrchestratorOwnership();

      final now = DateTime.now();
      final blocking = await db.blockingGenerationJob();
      var cedarContinuationState = 'not_checked';
      if (blocking != null || !allowProactive) {
        await CedarPlaySessionStore(db).pause(now);
      }
      if (blocking == null && allowProactive) {
        try {
          // Cedar planning and MCP calls are network waits. Never keep the
          // orchestrator's global state-writer lease across them: foreground
          // chat and backup/restore must remain able to take priority while a
          // game provider is slow. The Cedar action lease remains the narrow
          // writer fence for this operation.
          cedarContinuationState = await _continueCedarOutsideLease(now);
          await db.setSetting('cedar_toy_last_continuation_error', '');
        } on GenerationSuspendedByRuntimeGateException {
          throw const _RecoveryOrchestratorOwnershipLost();
        } on _RecoveryOrchestratorOwnershipLost {
          rethrow;
        } catch (cedarError) {
          cedarContinuationState = 'failed';
          await db.setSetting(
            'cedar_toy_last_continuation_error',
            _compact(cedarError.toString(), 360),
          );
        }
      }
      Duration? cedarDelay;
      try {
        cedarDelay = await proactive.cedarContinuationDelay(now: DateTime.now());
      } on GenerationSuspendedByRuntimeGateException {
        throw const _RecoveryOrchestratorOwnershipLost();
      } catch (error) {
        await db.setSetting('cedar_toy_last_delay_error_category', classifyRuntimeError(error));
      }
      if (cedarContinuationState == 'user_chat') {
        cedarDelay = const Duration(seconds: 5);
      } else if (cedarContinuationState == 'action_in_progress') {
        cedarDelay = const Duration(seconds: 5);
      } else if (cedarContinuationState == 'observe_failed') {
        cedarDelay = const Duration(seconds: 5);
      } else if (cedarContinuationState == 'play_failed' ||
          cedarContinuationState == 'mode_unknown' ||
          cedarContinuationState == 'invalid_action_choice' ||
          cedarContinuationState == 'invalid_continuation_call' ||
          cedarContinuationState == 'invalid_continuation_params') {
        cedarDelay = const Duration(seconds: 15);
      } else if (cedarContinuationState == 'catalog_failed' ||
          cedarContinuationState == 'guide_failed' ||
          cedarContinuationState == 'queued_guide_failed' ||
          cedarContinuationState == 'queued_game_not_in_catalog') {
        cedarDelay = const Duration(minutes: 1);
      } else if (cedarContinuationState == 'execution_failed') {
        cedarDelay = const Duration(seconds: 15);
      } else if (cedarContinuationState == 'failed' ||
          cedarContinuationState.endsWith('failed')) {
        cedarDelay = const Duration(seconds: 30);
      }
      await db.setSetting(
        'cedar_toy_last_continuation_state',
        cedarContinuationState,
      );
      final cedarDidWork = const <String>{
        'played_one_step',
        'play_failed',
        'queued_guide_ready',
        'guide_too_long',
        'invitation_staged',
        'remote_event_companion_turn',
        'remote_room_message',
        'remote_wait_renewed',
        'write_outcome_sync',
      }.contains(cedarContinuationState);
      ProactiveDecision? cedarDirectShare;
      if (blocking == null && allowProactive) {
        try {
          cedarDirectShare = await proactive.deliverPendingCedarShareIfAny();
        } on GenerationSuspendedByRuntimeGateException {
          throw const _RecoveryOrchestratorOwnershipLost();
        } catch (cedarShareError) {
          await db.setSetting(
            'cedar_toy_last_direct_share_error',
            _compact(cedarShareError.toString(), 360),
          );
        }
      }
      final cedarDirectShareSent = cedarDirectShare?.sent == true;
      final playPeriod = await CedarPlaySessionStore(db).load();
      final cedarSustainedActive = playPeriod != null &&
          playPeriod.validAt(DateTime.now(), playPeriod.gameId);
      final scheduledHeartbeatDue = await _heartbeatIsDue(now);
      final reactiveHeartbeatDue = await _reactiveHeartbeatIsDue(
        now: now,
        wakeReason: wakeReason,
      );
      final episodeCheckpointDue = const <String>{
        'episode_checkpoint',
        'anti_addiction_checkpoint',
      }.contains(cedarContinuationState);
      final decisionDue = BackgroundPresencePolicy.shouldEvaluateChoices(
        scheduledHeartbeatDue: scheduledHeartbeatDue, episodeCheckpointDue: episodeCheckpointDue,
        reactiveHeartbeatDue: reactiveHeartbeatDue);
      final heartbeatDue = decisionDue || reactiveHeartbeatDue;
      final perceptionMinInterval = reactiveHeartbeatDue
          ? BackgroundPresencePolicy.reactivePerceptionMinInterval
          : const Duration(minutes: 4);
      var heartbeatAdvanced = false;
      var proactiveReason = '';
      Duration heartbeatDelay;

      try {
        if (heartbeatDue) {
          if (cedarDirectShareSent) {
            heartbeatAdvanced = true;
            final snapshot = await db.loadDesire();
            heartbeatDelay = _nextHeartbeat(snapshot, _random);
            await _storeNextHeartbeat(now.add(heartbeatDelay));
            proactiveReason = 'cedar_watched_share_sent';
          } else if (!decisionDue || blocking != null || !allowProactive ||
              (cedarDidWork && !cedarSustainedActive)) {
            final heartbeat = await proactive.maintainLocalStateOnly(
              perceptionMinInterval: perceptionMinInterval,
            );
            if (heartbeat == null) {
              heartbeatDelay = const Duration(seconds: 30);
            } else {
              heartbeatAdvanced = true;
              // Reactive wakes update perception/inner life without rolling
              // another choice or moving the existing ordinary decision clock.
              heartbeatDelay = decisionDue
                  ? _nextHeartbeat(heartbeat.snapshot, _random)
                  : await _remainingHeartbeatDelay(now);
              if (decisionDue) await _storeNextHeartbeat(now.add(heartbeatDelay));
              proactiveReason = !decisionDue ? 'reactive_perception_only' : blocking != null
                  ? 'local_heartbeat_while_generation_waits'
                  : cedarDidWork
                      ? 'local_heartbeat_after_cedar_continuation'
                      : 'proactive_disabled_for_cycle';
            }
          } else {
            final decision = await proactive.evaluate(
              perceptionMinInterval: perceptionMinInterval,
            );
            proactiveReason = decision.reason;
            if (decision.reason == '主动心跳正在由另一引擎处理' ||
                decision.reason == '用户正在与我聊天') {
              heartbeatDelay = const Duration(seconds: 30);
            } else {
              heartbeatAdvanced = true;
              final snapshot = await db.loadDesire();
              heartbeatDelay = _nextHeartbeat(snapshot, _random);
              await _storeNextHeartbeat(now.add(heartbeatDelay));
            }
          }
        } else {
          heartbeatDelay = await _remainingHeartbeatDelay(now);
          if (cedarDirectShareSent) proactiveReason = 'cedar_watched_share_sent';
        }
      } finally {
        if (episodeCheckpointDue) {
          // Keep the clock due during this competition. Always defer an
          // unchosen checkpoint, including when evaluation was interrupted.
          await proactive.deferCedarCheckpointAfterCompetition(now: DateTime.now());
        }
      }

      await _guardOrchestratorOwnership();
      if (cedarContinuationState != 'user_chat' &&
          cedarContinuationState != 'action_in_progress' &&
          cedarContinuationState != 'observe_failed' &&
          cedarContinuationState != 'failed' &&
          !cedarContinuationState.endsWith('failed') &&
          cedarContinuationState != 'queued_game_not_in_catalog') {
        // The ordinary Desire heartbeat may just have chosen a new game and
        // fetched its guide. Re-read the lightweight clock so its first real
        // move does not wait for the next 7–24 minute personality heartbeat.
        try {
          cedarDelay = await proactive.cedarContinuationDelay(now: DateTime.now());
        } on GenerationSuspendedByRuntimeGateException {
          throw const _RecoveryOrchestratorOwnershipLost();
        } catch (error) {
          await db.setSetting('cedar_toy_last_delay_error_category', classifyRuntimeError(error));
        }
      }
      final postTurnDelay = await _nextPostTurnDelay();
      late Duration nextDelay;
      late String state;
      if (blocking != null) {
        final generationDelay = await db.nextGenerationRecoveryDelay();
        nextDelay = _smallestDelay(
          heartbeatDelay,
          generationDelay,
          postTurnDelay,
        );
        if (cedarDelay != null) nextDelay = _smallestDelay(nextDelay, cedarDelay);
        state = heartbeatAdvanced
            ? 'waiting_generation:${blocking.status}:heartbeat'
            : 'waiting_generation:${blocking.status}';
      } else {
        nextDelay = _smallestDelay(heartbeatDelay, postTurnDelay, cedarDelay);
        state = heartbeatAdvanced ? 'idle:heartbeat' : 'idle';
      }

      if (playPeriod?.taskId.isNotEmpty == true && !playPeriod!.paused) {
        nextDelay = _smallestDelay(nextDelay, CedarPlaySession.checkpointGap);
      }
      try {
        nextDelay = _smallestDelay(nextDelay, await reminders.nextRetryDelay());
      } catch (_) {
        // An unavailable reminder mirror must not delay unrelated recovery.
      }
      nextDelay = _boundedDelay(nextDelay);
      await _markCompleted(
        state: state,
        wakeReason: wakeReason,
        nextDelay: nextDelay,
        proactiveReason: proactiveReason,
      );
      return RecoveryCycleResult(
        state: state,
        nextDelay: nextDelay,
        generationRecovered: generationRecovered,
        proactiveReason: proactiveReason,
        heartbeatAdvanced: heartbeatAdvanced,
      );
    } on _RecoveryOrchestratorOwnershipLost {
      return const RecoveryCycleResult(
        state: 'orchestrator_ownership_lost',
        nextDelay: Duration(seconds: 8),
      );
    } catch (error) {
      await _markFailed(error, wakeReason);
      rethrow;
    } finally {
      await db.releaseLocalLease(_orchestratorLease);
    }
  }

  Future<void> _guardOrchestratorOwnership() async {
    if (!await db.brainWorkAllowed()) {
      throw const _RecoveryOrchestratorOwnershipLost();
    }
    final renewed = await db.renewLocalLease(
      _orchestratorLease,
      holdFor: const Duration(minutes: 6),
    );
    if (!renewed) throw const _RecoveryOrchestratorOwnershipLost();
  }

  Future<String> _continueCedarOutsideLease(DateTime now) async {
    await db.releaseLocalLease(_orchestratorLease);
    try {
      return await proactive.continueCedarActivityIfDue(now: now);
    } finally {
      final reacquired = await db.tryAcquireLocalLease(
        _orchestratorLease,
        holdFor: const Duration(minutes: 6),
      );
      if (!reacquired) throw const _RecoveryOrchestratorOwnershipLost();
    }
  }

  Future<bool> _reactiveHeartbeatIsDue({
    required DateTime now,
    required String wakeReason,
  }) async {
    if (!BackgroundPresencePolicy.isReactiveWakeReason(wakeReason)) return false;
    final raw = int.tryParse(await db.getSetting('last_perception_capture_at') ?? '');
    final last = raw == null ? null : DateTime.fromMillisecondsSinceEpoch(raw);
    return BackgroundPresencePolicy.shouldAdvanceHeartbeat(
      wakeReason: wakeReason,
      now: now,
      lastPerceptionAt: last,
    );
  }

  Future<bool> _heartbeatIsDue(DateTime now) async {
    final raw = int.tryParse(await db.getSetting(_nextHeartbeatKey) ?? '') ?? 0;
    return raw <= 0 || raw <= now.millisecondsSinceEpoch;
  }

  Future<Duration> _remainingHeartbeatDelay(DateTime now) async {
    final raw = int.tryParse(await db.getSetting(_nextHeartbeatKey) ?? '') ?? 0;
    if (raw <= 0) return Duration.zero;
    final at = DateTime.fromMillisecondsSinceEpoch(raw);
    return at.isAfter(now) ? at.difference(now) : Duration.zero;
  }

  Future<void> _storeNextHeartbeat(DateTime at) async {
    if (!await db.renewLocalLease(
      _orchestratorLease,
      holdFor: const Duration(minutes: 6),
    )) return;
    await db.setSetting(_nextHeartbeatKey, at.millisecondsSinceEpoch.toString());
  }

  Future<Duration?> _nextPostTurnDelay() async {
    if (await db.isLocalLeaseHeld('post_turn_memory_lease')) {
      return const Duration(seconds: 30);
    }
    return db.nextPostTurnRecoveryDelay();
  }

  Future<void> _markStarted(DateTime startedAt, String wakeReason) async {
    if (!await db.renewLocalLease(
      _orchestratorLease,
      holdFor: const Duration(minutes: 6),
    )) return;
    await db.setSetting(
      'recovery_orchestrator_last_started_at',
      startedAt.millisecondsSinceEpoch.toString(),
    );
    await db.setSetting('recovery_orchestrator_state', 'running');
    await db.setSetting(
      'recovery_orchestrator_last_wake_reason',
      _compact(wakeReason, 120),
    );
  }

  Future<void> _markCompleted({
    required String state,
    required String wakeReason,
    required Duration nextDelay,
    required String proactiveReason,
  }) async {
    if (!await db.renewLocalLease(
      _orchestratorLease,
      holdFor: const Duration(minutes: 6),
    )) return;
    final now = DateTime.now();
    final count = int.tryParse(
          await db.getSetting('recovery_orchestrator_cycle_count') ?? '',
        ) ??
        0;
    await db.setSetting('recovery_orchestrator_cycle_count', '${count + 1}');
    await db.setSetting(
      'recovery_orchestrator_last_completed_at',
      now.millisecondsSinceEpoch.toString(),
    );
    await db.setSetting('recovery_orchestrator_state', state);
    await db.setSetting(
      'recovery_orchestrator_last_wake_reason',
      _compact(wakeReason, 120),
    );
    await db.setSetting('recovery_orchestrator_last_error', '');
    await db.setSetting('recovery_orchestrator_last_error_category', 'none');
    await db.setSetting(
      'recovery_orchestrator_next_wake_at',
      now.add(nextDelay).millisecondsSinceEpoch.toString(),
    );
    await db.setSetting(
      'recovery_orchestrator_last_proactive_reason',
      _compact(proactiveReason, 220),
    );
  }

  Future<void> _markFailed(Object error, String wakeReason) async {
    if (!await db.brainWorkAllowed()) return;
    if (!await db.renewLocalLease(
      _orchestratorLease,
      holdFor: const Duration(minutes: 2),
    )) return;
    final now = DateTime.now();
    await db.setSetting('recovery_orchestrator_state', 'error');
    await db.setSetting(
      'recovery_orchestrator_last_completed_at',
      now.millisecondsSinceEpoch.toString(),
    );
    await db.setSetting(
      'recovery_orchestrator_last_wake_reason',
      _compact(wakeReason, 120),
    );
    await db.setSetting(
      'recovery_orchestrator_last_error',
      _compact(error.toString(), 360),
    );
    await db.setSetting(
      'recovery_orchestrator_last_error_category',
      classifyRuntimeError(error),
    );
    await db.setSetting(
      'recovery_orchestrator_last_error_at',
      now.millisecondsSinceEpoch.toString(),
    );
    await db.setSetting(
      'recovery_orchestrator_next_wake_at',
      now.add(const Duration(minutes: 10)).millisecondsSinceEpoch.toString(),
    );
  }

  Duration _smallestDelay(Duration fallback, [Duration? a, Duration? b]) {
    var result = fallback;
    if (a != null && a < result) result = a;
    if (b != null && b < result) result = b;
    return result;
  }

  Duration _boundedDelay(Duration wait) {
    if (wait < const Duration(seconds: 5)) return const Duration(seconds: 5);
    if (wait > const Duration(minutes: 24)) return const Duration(minutes: 24);
    return wait;
  }

  String _compact(String text, int max) =>
      text.length <= max ? text : text.substring(0, max);
}

class _RecoveryOrchestratorOwnershipLost implements Exception {
  const _RecoveryOrchestratorOwnershipLost();
}

Duration _nextHeartbeat(DesireSnapshot snapshot, Random random) {
  final fatigue = snapshot.drives[DriveKey.fatigue] ?? 0.0;
  final strongestNonFatigue = DriveKey.values
      .where((d) => d != DriveKey.fatigue)
      .map((d) => snapshot.drives[d] ?? 0.0)
      .fold<double>(0.0, max);
  var minutes = 18.0 - strongestNonFatigue * 10.0 + fatigue * 8.0;
  minutes += (random.nextDouble() - 0.5) * 4.0;
  minutes = minutes.clamp(7.0, 24.0).toDouble();
  return Duration(seconds: (minutes * 60).round());
}
