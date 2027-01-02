import 'web_trace.dart';
import 'island_usage.dart';
import 'daily_spend.dart';
import '../fishbowl/island_service.dart';
import '../fishbowl/island_life_context.dart';
import 'chat_display_trace.dart';
import 'jev_usage_log.dart';
import '../sync/backup_restore_summary.dart';
import 'third_channel_diagnostics.dart';
import '../ai/third_channel_event.dart';
import '../../integrations/qq_private/qq_failure_history.dart';
import '../../integrations/qq_private/qq_voice_usage.dart';
import '../../integrations/qq_private/qq_illustration_audit.dart';
import '../../integrations/qq_private/qq_addressing.dart';
import '../../integrations/qq_private/qq_display_names.dart';
import '../agent/agent_task_loop.dart';
import '../self/dream_store.dart';
import '../creative/creative_store.dart';
import '../desire/daily_wake_store.dart';
import '../mood/mood_service.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:flutter/services.dart';

import '../database/app_database.dart';
import '../sync/snapshot_restore_coordinator.dart';
import 'conversation_initiative_telemetry.dart';
import 'attachment_pipeline_telemetry.dart';
import 'video_reply_diagnostic.dart';
import 'video_sampling_diagnostic.dart';
import 'conversation_initiative_ablation_telemetry.dart';
import 'dialogue_expression_telemetry.dart';
import 'provider_health.dart';
import 'model_usage_telemetry.dart';
import 'visible_reasoning_language_telemetry.dart';
import '../desire/desire_core_policy.dart';
import '../desire/desire_satisfaction_ledger.dart';
import '../desire/fatigue_affect_controller.dart';
import '../grounding/grounding_engine.dart';
import '../integration/moe_expression_prompt_adapter.dart';
import '../moe/application/moe_dynamics_policy.dart';
import '../moe/infrastructure/sqlite_moe_repository.dart';
import '../models/desire_state.dart';
import '../models/proactive_notification_settings.dart';
import '../models/thought.dart';
import '../platform/android_bridge.dart';
import '../storage/secure_config.dart';
import '../tts/tts_service.dart';
import '../tts/tts_provider.dart';
import '../../widgets/caicai_live2d_stage.dart';

class PreflightCheck {
  const PreflightCheck({
    required this.id,
    required this.title,
    required this.level,
    required this.summary,
  });

  final String id;
  final String title;
  final String level; // pass / warn / fail / info
  final String summary;

  Map<String, Object?> toJson() => {
        'id': id,
        'title': title,
        'level': level,
        'summary': summary,
      };
}

class PreflightSnapshot {
  const PreflightSnapshot({
    required this.createdAt,
    required this.deep,
    required this.checks,
    required this.report,
  });

  final DateTime createdAt;
  final bool deep;
  final List<PreflightCheck> checks;
  final Map<String, Object?> report;

  int get failures => checks.where((e) => e.level == 'fail').length;
  int get warnings => checks.where((e) => e.level == 'warn').length;
  bool get readyForDeviceCheckpoint => failures == 0;
}

/// Builds a local-only, redacted device-readiness report.
///
/// Privacy invariant: except for the owner's explicitly requested Jev decision
/// trace (latest user text and bounded recent context), this service never queries message bodies, Thought bodies, memories,
/// RelationshipEvent content, Reference text, notification/accessibility raw
/// text or API credentials. Device/lineage/snapshot identities are emitted only
/// as short SHA-256 fingerprints.
class PreflightDiagnosticsService {
  PreflightDiagnosticsService({
    AppDatabase? db,
    AndroidBridge? android,
    TtsService? tts,
  })  : db = db ?? AppDatabase.instance,
        android = android ?? AndroidBridge.instance,
        tts = tts ?? TtsService();

  final AppDatabase db;
  final AndroidBridge android;
  final TtsService tts;

  static Future<List<Map<String, Object?>>> _videoDownloads() async {
    try {
      final raw = await const MethodChannel('ai_companion/shared_video')
          .invokeMethod<String>('downloadDiagnostics').timeout(const Duration(seconds: 2));
      final rows = jsonDecode(raw ?? '[]');
      if (rows is! List) return [];
      const events = {'waiting_permission', 'network_changed', 'lookup', 'lookup_http_error',
        'download', 'restarted_track', 'verified_range', 'complete', 'source_changed',
        'dns_failure', 'timeout', 'tls_failure', 'http_error', 'storage_full', 'transfer_error'};
      final route = RegExp(r'^(offline|(vpn_)?(wifi|mobile|mixed|unknown))$');
      return [
        for (final row in rows.whereType<Map>().take(32))
          if (row['at'] is int && events.contains(row['event']) &&
              row['route'] is String && route.hasMatch(row['route'] as String))
            {
              for (final k in ['at', 'event', 'route']) k: row[k],
              if (const {'dash', 'mp4'}.contains(row['format'])) 'format': row['format'],
              if (row['http'] is int && (row['http'] as int) >= 100 &&
                  (row['http'] as int) <= 599) 'http': row['http'],
            },
      ];
    } catch (_) {
      return [];
    }
  }

  /// Show a small, truthful local snapshot before the full diagnostic's many
  /// database queries finish. Only run() produces an exportable full report.
  Future<PreflightSnapshot> quickOverview() async {
    final now = DateTime.now();
    final checks = <PreflightCheck>[];
    final report = <String, Object?>{'quickOnly': true};
    try {
      final active = await (() async {
        await db.ensureReady();
        return db.getSetting('active_brain');
      })().timeout(const Duration(seconds: 2));
      checks.add(PreflightCheck(
        id: 'active_brain', title: '本机主设备状态',
        level: active == '0' ? 'warn' : 'pass',
        summary: active == '0' ? '当前为待机设备。' : '本机状态已读取。',
      ));
    } catch (_) {
      checks.add(const PreflightCheck(
        id: 'database', title: '本机存档', level: 'warn',
        summary: '读取时间较长，完整自检继续检查。',
      ));
    }
    try {
      final native = await android.quickPreflightStatus()
          .timeout(const Duration(seconds: 2));
      report['native'] = {'app': native['app']};
      checks.add(const PreflightCheck(
        id: 'android_bridge', title: 'Android 原生桥', level: 'pass',
        summary: '已读取本机状态，完整诊断继续进行。',
      ));
    } catch (_) {
      checks.add(const PreflightCheck(
        id: 'android_bridge', title: 'Android 原生桥', level: 'warn',
        summary: '快速读取未完成，完整诊断继续进行。',
      ));
    }
    try {
      final status = await tts.localStatus().timeout(const Duration(seconds: 2));
      checks.add(PreflightCheck(
        id: 'tts_packaged', title: 'TTS 随包资源',
        level: status.available ? 'pass' : 'warn',
        summary: status.available ? 'APK 资源存在；语音进程尚未校验。' : '未读到 APK 资源。',
      ));
    } catch (_) {
      checks.add(const PreflightCheck(
        id: 'tts_packaged', title: 'TTS 随包资源', level: 'warn',
        summary: '快速读取未完成。',
      ));
    }
    report['checks'] = checks.map((check) => check.toJson()).toList();
    return PreflightSnapshot(createdAt: now, deep: false, checks: checks, report: report);
  }

  Future<PreflightSnapshot> run({bool deep = false}) async {
    final now = DateTime.now();
    final checks = <PreflightCheck>[];
    // Keep the last native stage available even when opening the database
    // or building any of its diagnostics fails after an interrupted restore.
    final restoreAttempts = await android.backupRestoreRecent();
    final report = <String, Object?>{
      'format': 'ai-companion-redacted-preflight-v1',
      'backupRestoreAttempts': restoreAttempts,
      'chatDisplay': ChatDisplayTrace.snapshot(),
      'createdAt': now.toUtc().toIso8601String(),
      'deep': deep,
      'privacy': {
        ..._decisionPrivacy(false),
        'memoryBodiesIncluded': false,
        'memoryRetrievalQueriesIncluded': false,
        'visionImageBytesIncluded': false,
        'visionPathsIncluded': false,
        'visionCaptionIncluded': false,
        'visionSummaryIncluded': false,
        'visionRawErrorIncluded': false,
        'attachmentPipelinePathsIncluded': false,
        'attachmentPipelineImageBytesIncluded': false,
        'attachmentPipelineCaptionOrSummaryIncluded': false,
        'attachmentPipelineRawErrorsIncluded': false,
        'rawNotificationTextIncluded': false,
        'rawAccessibilityTextIncluded': false,
        'apiSecretsIncluded': false,
        'fullOwnershipIdsIncluded': false,
        'autonomousIntentReasonIncluded': false,
        'autonomousQueryOrUrlIncluded': false,
        'autonomousScreenOrWebContentIncluded': false,
        'publicWebCandidateTitleIncluded': false,
        'publicWebCandidateSummaryIncluded': false,
        'publicWebCandidateUrlIncluded': false,
        'publicWebQueryOrInterestKeyIncluded': false,
        'aiInterestKeysIncluded': false,
        'aiInterestLabelsOrDomainsIncluded': false,
        'aiInterestEvidenceBodiesIncluded': false,
        'aiInterestSourceRefsIncluded': false,
        'companionAlbumImageBytesIncluded': false,
        'companionAlbumPathsIncluded': false,
        'companionAlbumSourceUrlsIncluded': false,
        'companionAlbumTitlesOrSummariesIncluded': false,
        'companionAlbumReasonsOrCommentsIncluded': false,
        'companionAlbumContentHashesIncluded': false,
        'providerHealthRawErrorIncluded': false,
        'providerHealthQueryOrUrlIncluded': false,
        'providerHealthImageContentIncluded': false,
        'proactivePolicyAppIdentityIncluded': false,
        'proactivePolicyThoughtOrMessageTextIncluded': false,
        'proactivePolicyExternalContentIncluded': false,
        'proactiveSceneContentIncluded': false,
        'circadianFatigueThoughtOrMessageTextIncluded': false,
        'circadianFatigueUserScheduleTextIncluded': false,
        'runtimeErrorTextIncluded': false,
        'agentToolArgumentsIncluded': false,
        'agentToolResultBodiesIncluded': false,
        'agentToolOutcomeDeviceIdsIncluded': false,
        'albumSearchQueryIncluded': false,
        'albumSearchTitlesOrSummariesIncluded': false,
        'albumSearchImageBytesOrPathsIncluded': false,
        'albumSearchUrlsOrHashesIncluded': false,
        'albumSearchCommentsIncluded': false,
        'overlayRawPackageIncluded': false,
        'historicalExitDescriptionIncluded': false,
        'historicalExitTraceIncluded': false,
        'historicalAnrRawTraceIncluded': false,
        'historicalNativeRawTraceIncluded': false,
        'reasoningLanguageTextIncluded': false,
        'reasoningLanguageMatchedWordsIncluded': false,
        'moePromptBodiesIncluded': false,
        'moeStyleDirectivesIncluded': false,
        'moeAxisOrRecipeNamesIncluded': false,
        'personalityTemplateBodiesIncluded': false,
        'personalityExecutionAnchorBodyIncluded': false,
        'moeValuesOrThresholdsIncluded': false,
        'conversationInitiativePromptBodiesIncluded': false,
        'conversationInitiativeMessageBodiesIncluded': false,
        'conversationInitiativeThoughtBodiesIncluded': false,
        'conversationInitiativeModelJsonIncluded': false,
        'informationQuestionGuardMatchedTextIncluded': false,
        'personalityLearningCandidateBodiesIncluded': false,
        'personalityLearningEvidenceBodiesIncluded': false,
        'personalityLearningSubjectKeysIncluded': false,
        'personalityLearningModelProposalIncluded': false,
        'personalityLearningSemanticReviewBodiesIncluded': false,
        'selfExperienceSourceBodiesIncluded': false,
        'selfExperienceThoughtBodiesIncluded': false,
        'desireEventThoughtOrMessageBodiesIncluded': false,
        'cedarRoomMessageBodiesIncluded': false,
        'cedarContinuationParamsIncluded': false,
        'cedarRoomIdentityIncluded': false,
        'modelPromptBodiesIncluded': false,
        'modelPromptSegmentHashesIncluded': true,
      },
    };
    var attachmentPipeline = <String, Object?>{};

    try {
      await db.ensureReady();
      final identity = await db.transferStateIdentity();
      final active = (await db.getSetting('active_brain')) != '0';
      final transferLock = (await db.getSetting('transfer_lock')) == '1';
      final pendingImport = await db.pendingImportedTransfer();
      final pendingOutboundId = await db.getSetting('pending_outbound_snapshot_id') ?? '';
      final pendingOutboundGeneration =
          int.tryParse(await db.getSetting('pending_outbound_generation') ?? '') ?? 0;
      final lastTakeoverAt = int.tryParse(await db.getSetting('last_takeover_at') ?? '') ?? 0;
      final jobs = await db.postTurnJobStats();
      final memoryStats = await db.memoryStats();
      final somaticDiagnostics = await db.somaticDiagnosticStats();
      final emotionDiagnostics = await db.emotionDiagnosticStats(now: now);
      final reasoningLanguageDiagnostics =
          await VisibleReasoningLanguageTelemetry.snapshot(db);
      final memoryRetrievalDiagnostics =
          await db.memoryRetrievalDiagnosticStats(now: now);
      final memoryLifecycleDiagnostics =
          await db.memoryLifecycleDiagnosticStats();
      final visionDiagnostics = await db.attachmentVisionDiagnosticStats();
      attachmentPipeline = await AttachmentPipelineTelemetry.snapshot(db);
      final stateWriterLeases = await db.localLeaseDiagnostics(const [
        ...AppDatabase.transferWriterLeaseKeys,
        DreamStore.leaseKey,
        AppDatabase.sharedMediaLeaseKey,
        SnapshotRestoreCoordinator.leaseKey,
      ]);
      final chatTurnLease = stateWriterLeases['chat_turn_lease'];
      final autonomousActions =
          await db.autonomousActionDiagnosticStats(now: now);
      final autonomousBehaviors =
          await db.autonomousBehaviorDiagnosticStats(now: now);
      final agentToolOutcomes = await db.agentToolOutcomeDiagnosticStats();
      final publicWebCandidates =
          await db.publicWebCandidateDiagnosticStats(now: now);
      final aiInterestEvidence =
          await db.aiInterestEvidenceDiagnosticStats(now: now);
      final companionAlbum = await db.companionAlbumDiagnosticStats();
      final providerHealth = await db.providerHealthDiagnosticStats(now: now);
      final proactivePolicy =
          await db.proactivePolicyDiagnosticStats(now: now);
      final personalityTrials = await db.personalityTrialDiagnostics();
      final personalityLearning =
          await db.personalityLearningDiagnosticStats();
      final selfExperience =
          await db.selfExperienceDiagnosticStats(now: now);
      final desireEvents = await db.desireEventDiagnosticStats(now: now);
      final satisfactionLedger =
          await DesireSatisfactionLedgerController(db).load(now: now);
      final moeRepository = SqliteMoeRepository(() => db.database);
      final moeState = await moeRepository.loadState();
      final moePlan = const MoeDynamicsPolicy().expressionPlan(moeState);
      final moeExpressionEnabled =
          (await db.getSetting('moe_expression_enabled')) != '0';
      final moePromptTelemetry =
          await MoeExpressionPromptTelemetry.snapshot(db);
      final conversationInitiative =
          await ConversationInitiativeTelemetry.snapshot(db);
      final conversationInitiativeAblation =
          await ConversationInitiativeAblationTelemetry.snapshot(db);
      final dialogueExpression =
          await DialogueExpressionTelemetry.snapshot(db);
      conversationInitiative['contextResetAt'] = int.tryParse(
            await db.getSetting('conversation_context_reset_at') ?? '',
          ) ??
          0;
      conversationInitiative['contextResetCount'] = int.tryParse(
            await db.getSetting('conversation_context_reset_count') ?? '',
          ) ??
          0;
      final generationJob = await db.blockingGenerationJob();
      final failedGeneration = await db.failedGenerationNeedingAttention();
      final grounding = await GroundingEngine(db).capture(now: now);
      final desireSnapshot = await db.loadDesire();
      final fatigueAffect = await FatigueAffectController(db).snapshot(
        now: now,
        persistRecovery: false,
      );
      final desireThoughts = await db.activeThoughtMetadata(limit: 40);
      const adultRelationshipDriveEnabled = true;
      final desireCandidates = DesireCorePolicy.candidates(
        drives: desireSnapshot.drives,
        refractoryUntil: desireSnapshot.refractoryUntil,
        thoughts: desireThoughts,
        now: now,
        baselines: desireSnapshot.baselines,
        lastWildcardAt: desireSnapshot.lastWildcardAt,
        intimacyAllowed: adultRelationshipDriveEnabled,
        fatigueAffect: fatigueAffect,
      );
      final currentFatigue =
          desireSnapshot.drives[DriveKey.fatigue] ?? 0.0;
      final wake = await DailyWakeStore.read(await db.database, now);
      final circadianFatigueFloor =
          DesireCorePolicy.circadianFatigueFloor(now, wakeAt: wake.wakeAt);
      DesireCoreCandidate? restCandidate;
      DesireCoreCandidate? strongestNonRestCandidate;
      for (final candidate in desireCandidates) {
        if (candidate.drive == DriveKey.fatigue ||
            candidate.action == 'rest') {
          restCandidate ??= candidate;
        } else {
          strongestNonRestCandidate ??= candidate;
        }
      }
      final selectedDesireCandidate =
          desireCandidates.isEmpty ? null : desireCandidates.first;
      final strongDesireOverrideActive = restCandidate != null &&
          selectedDesireCandidate != null &&
          selectedDesireCandidate.drive != DriveKey.fatigue &&
          selectedDesireCandidate.action != 'rest';
      final fatigueOverrideCount = int.tryParse(
            await db.getSetting('circadian_fatigue_override_count') ?? '',
          ) ??
          0;
      final fatigueOverrideLastAt = int.tryParse(
            await db.getSetting('circadian_fatigue_override_last_at') ?? '',
          ) ??
          0;
      final fatigueOverrideLastDrive =
          await db.getSetting('circadian_fatigue_override_last_drive') ?? '';
      final fatigueOverrideLastCost = double.tryParse(
            await db.getSetting('circadian_fatigue_override_last_cost') ?? '',
          ) ??
          0.0;
      final provenanceCounts = <String, int>{};
      for (final thought in desireThoughts) {
        final key = thought.provenance.key;
        provenanceCounts[key] = (provenanceCounts[key] ?? 0) + 1;
      }
      final residueOrdered = desireThoughts.toList()
        ..sort((a, b) {
          final aWeight = a.residualStrength > 0
              ? a.residualStrength
              : a.strength;
          final bWeight = b.residualStrength > 0
              ? b.residualStrength
              : b.strength;
          return bWeight.compareTo(aWeight);
        });
      final strongestResidue = residueOrdered.isEmpty ? null : residueOrdered.first;
      final strongestResidueWeight = strongestResidue == null
          ? 0.0
          : strongestResidue.residualStrength > 0
              ? strongestResidue.residualStrength
              : strongestResidue.strength;
      final refractoryMinutes = <String, int>{};
      for (final entry in desireSnapshot.refractoryUntil.entries) {
        if (!entry.value.isAfter(now)) continue;
        refractoryMinutes[entry.key.name] = entry.value.difference(now).inMinutes;
      }
      final backgroundErrorCount = int.tryParse(
            await db.getSetting('background_error_count') ?? '',
          ) ??
          0;
      final hasBackgroundError =
          (await db.getSetting('last_background_error') ?? '').isNotEmpty;
      final backgroundErrorCategory = hasBackgroundError
          ? (await db.getSetting('last_background_error_category')) ??
              'legacy_unclassified'
          : 'none';
      final backgroundErrorAt = int.tryParse(
            await db.getSetting('last_background_error_at') ?? '',
          ) ??
          0;
      final hasMaintenanceError =
          (await db.getSetting('last_long_running_maintenance_error') ?? '')
              .isNotEmpty;
      final maintenanceErrorCategory = hasMaintenanceError
          ? (await db.getSetting(
                'last_long_running_maintenance_error_category',
              )) ??
              'legacy_unclassified'
          : 'none';
      final maintenanceErrorAt = int.tryParse(
            await db.getSetting('last_long_running_maintenance_error_at') ?? '',
          ) ??
          0;
      final maintenanceSuccessAt = int.tryParse(
            await db.getSetting('last_long_running_maintenance_success_at') ?? '',
          ) ??
          0;
      final recoveryState =
          await db.getSetting('recovery_orchestrator_state') ?? 'never';
      final hasRecoveryError =
          (await db.getSetting('recovery_orchestrator_last_error') ?? '')
              .isNotEmpty;
      final recoveryErrorCategory = hasRecoveryError
          ? (await db.getSetting(
                'recovery_orchestrator_last_error_category',
              )) ??
              'legacy_unclassified'
          : 'none';
      final recoveryErrorAt = int.tryParse(
            await db.getSetting('recovery_orchestrator_last_error_at') ?? '',
          ) ??
          0;
      final cedarRealtime = <String, Object?>{};
      final cedarRealtimeRaw =
          await db.getSetting('cedar_toy_realtime_diagnostics_v1') ?? '';
      if (cedarRealtimeRaw.isNotEmpty) {
        try {
          final decoded = jsonDecode(cedarRealtimeRaw);
          if (decoded is Map) {
            cedarRealtime.addAll(
              decoded.map((key, value) => MapEntry(key.toString(), value)),
            );
          }
        } catch (_) {}
      }
      final cedarObserveErrorCategory =
          (await db.getSetting('cedar_toy_last_observe_error_category') ?? '')
              .trim();
      final cedarJsonRetryCategory =
          (await db.getSetting('cedar_toy_json_retry_last_category') ?? '')
              .trim();
      final cedarAgentActionRetryCategory = (await db.getSetting(
                'cedar_toy_agent_action_retry_last_category',
              ) ??
              '')
          .trim();
      final cedarExecutionErrorCategory = (await db.getSetting(
                'cedar_toy_last_execution_error_category',
              ) ??
              '')
          .trim();
      cedarRealtime['enabled'] =
          (await db.getSetting('cedar_toy_enabled')) != '0';
      cedarRealtime['autonomyEnabled'] =
          (await db.getSetting('cedar_toy_autonomy_enabled')) != '0';
      cedarRealtime['lastContinuationState'] =
          (await db.getSetting('cedar_toy_last_continuation_state') ?? 'never')
              .trim();
      cedarRealtime['lastExecutionErrorCategory'] =
          cedarExecutionErrorCategory.isEmpty
              ? 'none'
              : cedarExecutionErrorCategory;
      cedarRealtime['lastExecutionErrorDetail'] =
          (await db.getSetting('cedar_toy_last_execution_error_detail') ?? '')
              .trim();
      cedarRealtime['lastExecutionErrorAt'] = int.tryParse(
            await db.getSetting('cedar_toy_last_execution_error_at') ?? '',
          ) ??
          0;
      cedarRealtime['lastObserveErrorCategory'] =
          cedarObserveErrorCategory.isEmpty ? 'none' : cedarObserveErrorCategory;
      cedarRealtime['playerProtocolCached'] =
          (await db.getSetting('cedar_toy_play_protocol_v2') ?? '')
              .trim()
              .isNotEmpty;
      cedarRealtime['noCallRecheckCount'] = int.tryParse(
            await db.getSetting('cedar_toy_no_call_recheck_count') ?? '',
          ) ??
          0;
      try {
        final routes = jsonDecode(
          await db.getSetting('cedar_toy_user_route_diagnostics_v1') ?? '[]',
        );
        cedarRealtime['recentUserRoutes'] = routes is List
            ? routes.take(12).toList(growable: false)
            : const <Object>[];
      } catch (_) {
        cedarRealtime['recentUserRoutes'] = const <Object>[];
      }
      cedarRealtime['jsonRetryCount'] = int.tryParse(
            await db.getSetting('cedar_toy_json_retry_count') ?? '',
          ) ??
          0;
      cedarRealtime['jsonRetryLastCategory'] =
          cedarJsonRetryCategory.isEmpty ? 'none' : cedarJsonRetryCategory;
      cedarRealtime['jsonRetryLastAt'] = int.tryParse(
            await db.getSetting('cedar_toy_json_retry_last_at') ?? '',
          ) ??
          0;
      cedarRealtime['agentActionRetryCount'] = int.tryParse(
            await db.getSetting('cedar_toy_agent_action_retry_count') ?? '',
          ) ??
          0;
      cedarRealtime['agentActionRetryLastCategory'] =
          cedarAgentActionRetryCategory.isEmpty
              ? 'none'
              : cedarAgentActionRetryCategory;
      cedarRealtime['agentActionRetryLastAt'] = int.tryParse(
            await db.getSetting('cedar_toy_agent_action_retry_last_at') ?? '',
          ) ??
          0;
      cedarRealtime['lastPreemptReason'] =
          (await db.getSetting('cedar_toy_last_preempt_reason') ?? 'none')
              .trim();
      cedarRealtime['lastPreemptAt'] = int.tryParse(
            await db.getSetting('cedar_toy_last_preempt_at') ?? '',
          ) ??
          0;
      try {
        final timedDiagnostic = jsonDecode(
            await db.getSetting('cedar_timed_play_diagnostic_v1') ?? '{}');
        if (timedDiagnostic is Map) cedarRealtime['timedTask'] = timedDiagnostic;
        final transitions = jsonDecode(
            await db.getSetting('cedar_timed_play_transitions_v1') ?? '[]');
        if (transitions is List) {
          cedarRealtime['timedTaskTransitions'] = transitions.reversed.take(32)
              .whereType<Map>().map((event) => {
                'at': (event['at'] as num?)?.toInt() ?? 0,
                for (final key in ['source', 'reason', 'before', 'after'])
                  key: (event[key]?.toString() ?? '').substring(0,
                      (event[key]?.toString() ?? '').length.clamp(0, 96).toInt()),
                'contentIncluded': false,
              }).toList(growable: false);
        }
      } catch (_) { /* Diagnostics never affect execution. */ }
      final cedarGateRaw =
          await db.getSetting('cedar_toy_last_continuation_gate_v1') ?? '';
      if (cedarGateRaw.isNotEmpty) {
        try {
          final decoded = jsonDecode(cedarGateRaw);
          if (decoded is Map) {
            cedarRealtime['continuationGate'] = decoded;
          }
        } catch (_) {}
      }
      final roomNotice =
          await db.getSetting('cedar_room_last_final_provider_notice') ?? '';
      cedarRealtime['roomDialogueProvider'] =
          roomNotice.startsWith('房间发言生成失败')
              ? 'none'
              : (await SecureConfig.instance.readChatProvider()).isGeminiRelay
                  ? (roomNotice.contains('DeepSeek') ? 'deepseek_fallback' : 'gemini')
                  : 'deepseek';
      cedarRealtime['roomFinalProviderFallback'] = roomNotice.contains('DeepSeek');
      cedarRealtime['roomMessageBodiesIncluded'] = false;
      cedarRealtime['continuationParamsIncluded'] = false;
      cedarRealtime['roomIdentityIncluded'] = false;

      // The owner explicitly requested full Jev questions, input context,
      // probabilities, chosen/applied answers and cost to audit accuracy.
      try {
        final events = await JevUsageLog.recent(await db.database);
        report['jevShortUsage'] = events;
        (report['privacy'] as Map).addAll(_decisionPrivacy(events.isNotEmpty));
      } catch (_) {
        report['jevShortUsage'] = const <Object>[];
        report['jevReadFailed'] = true;
      }
      try {
        final trace = jsonDecode(await db.getSetting('playful_heat_trace_v1') ?? '[]');
        report['playfulHeatTrace'] = trace is List ? trace : const <Object>[];
      } catch (_) {
        report['playfulHeatTrace'] = const <Object>[];
      }

      try {
        report['caicaiLive2d'] = await CaicaiLive2DService.diagnostics
            .timeout(const Duration(seconds: 3));
      } on MissingPluginException {
        report['caicaiLive2d'] = const {'status': 'not_on_android'};
      } catch (error) {
        report['caicaiLive2d'] = {'status': 'unavailable', 'detail': '$error'};
      }

      report['modelUsage'] = _modelUsageSummary(
        await db.getSetting('deepseek_usage_telemetry_v1') ?? '',
      );
      try {
        report['firstChannelRoutes'] = await ModelUsageTelemetry.recentRoutes(db)
            .timeout(const Duration(seconds: 2));
      } catch (_) {
        report['firstChannelRoutes'] = const <Object>[];
        report['firstChannelRoutesUnavailable'] = true;
      }
      try {
        report['qwenVisionRoutes'] = await ModelUsageTelemetry.recentRoutes(db,qwen:true)
            .timeout(const Duration(seconds: 2));
      } catch (_) {
        report['qwenVisionRoutes'] = const <Object>[];
        report['qwenVisionRoutesUnavailable'] = true;
      }
      try {
        report['deepseekDaily'] = await DailySpend.diagnostics(db, now: now)
            .timeout(const Duration(seconds: 2));
      } catch (_) {
        report['deepseekDaily'] = {'status': 'unavailable'};
      }
      try {
        report['mPlanDaily'] = await ModelUsageTelemetry.planDaily(db, now: now)
            .timeout(const Duration(seconds: 2));
      } catch (_) {
        report['mPlanDaily'] = {'status': 'unavailable'};
      }
      report['qqOperations'] = _qqOperationFailures(
        await db.getSetting('qq_operation_failures_v1') ?? '[]',
      );
      (report['qqOperations'] as Map<String,Object?>)['recentAddressing'] =
        QqAddressing.auditRows(await db.getSetting(QqAddressing.diagnosticKey) ?? '[]');
      (report['qqOperations'] as Map<String,Object?>)['recentGroupNames'] =
        QqDisplayNames.diagnostics(await db.getSetting(QqDisplayNames.diagnosticKey) ?? '[]');
      (report['qqOperations'] as Map<String,Object?>)['recentVoiceChoices'] = [
        for(final row in QqVoiceUsage.decode(await db.getSetting(QqVoiceUsage.key) ?? '[]'))
          {for(final k in ['at','voice','language'])k:row[k]}];
      (report['qqOperations'] as Map<String,Object?>)['illustrationChoices'] =
        QqIllustrationAudit.diagnostics(await db.getSetting(QqIllustrationAudit.key) ?? '[]');
      try {
        final connection = await const MethodChannel('ai_companion/qq_private_control')
            .invokeMapMethod<String,dynamic>('snapshot').timeout(const Duration(seconds:3));
        final raw = jsonDecode(connection?['autoReconnectHistory'] as String? ?? '[]');
        report['qqConnectionPreference'] = {
          for(final key in ['enabled','autoReconnect','running'])
            if(connection?[key] is bool) key:connection![key],
          'changes': raw is List ? [for(final row in raw.whereType<Map>().take(20))
            if(row['at'] is int && row['before'] is bool && row['after'] is bool &&
                const {'user_setting','explicit_stop','snapshot_restore','unbind'}.contains(row['reason']))
              {for(final key in ['at','before','after','reason'])key:row[key]}] : [],
        };
      } catch (_) { report['qqConnectionPreference'] = {'status':'unavailable'}; }
      try {
        report['fishbowl'] = await IslandService.instance.diagnostics()
            .timeout(const Duration(seconds: 2));
      } catch (_) {
        report['fishbowl'] = {'status': 'unavailable'};
      }
      try {
        report['islandLife'] = await IslandLifeContext.diagnostics(db)
            .timeout(const Duration(seconds: 2));
      } catch (_) {
        report['islandLife'] = {'status': 'unavailable'};
      }
      try {
        report['fishbowlUsage'] = await IslandUsage.today(db).timeout(const Duration(seconds: 2));
      } catch (_) {
        report['fishbowlUsage'] = {'status': 'unavailable'};
      }
      report['creativeAgent'] = await CreativeStore(db).diagnostics();
      report['finalReplyRouting'] = {
        'configuredProvider': (await SecureConfig.instance.readChatProvider()).storageValue,
        'policy': 'third_if_enabled_then_selected_second_or_first; fallback_only_after_channel_failure',
        // These are last notices, not evidence that every earlier turn used a provider.
        'lastProactiveNotice': await db.getSetting('proactive_last_final_provider_notice') ?? '',
        'lastProactiveFailure': _safeJsonObject(
          await db.getSetting('proactive_last_final_failure_v1') ?? '{}'),
        'lastProactiveAttempts': _safeJsonObject(
          await db.getSetting('proactive_last_final_attempts_v1') ?? '{}'),
        'lastRoomNotice': await db.getSetting('cedar_room_last_final_provider_notice') ?? '',
        'lastCalendarNotice': await db.getSetting('calendar_last_final_provider_notice') ?? '',
      };
      try {
        final third = await SecureConfig.instance.readThirdChannel();
        report['thirdChannel'] = {'enabled': third.enabled, 'configured': third.configured,
          'model': third.requestedModel, 'clientAccountPool': false,'requestedReasoningEffort':third.reasoningEffort,
          'totalTimeoutSeconds': 120, 'healthTimeoutSeconds': 15,
          'diagnostics': await ThirdChannelDiagnostics.read(db),
          'maxResends': 1, 'credentialsIncluded': false,
          'appQwenEnabled': await db.getSetting('app_qwen_vision_enabled_v1') != '0',
          'appVisionFallback': 'qwen_switch_base_chain', 'qqVisionFallback': 'first'};
      } catch (_) { report['thirdChannel'] = {'status': 'configuration_unavailable'}; }

      report['database'] = {
        'schemaVersion': AppDatabase.schemaVersion,
        'deviceFp': _fingerprint(identity.deviceId),
        'lineageFp': _fingerprint(identity.lineageId),
        'stateGeneration': identity.generation,
        'activeBrain': active,
        'transferLock': transferLock,
        'restoreHealth': restoreHealth(
          await db.getSetting('manual_outbound_phase_v1'),
          await db.getSetting('snapshot_restore_outcome_v1'),
        ),
        'pendingOutbound': pendingOutboundId.isEmpty
            ? null
            : {
                'snapshotFp': _fingerprint(pendingOutboundId),
                'generation': pendingOutboundGeneration,
              },
        'pendingImport': pendingImport == null
            ? null
            : {
                'snapshotFp': _fingerprint(pendingImport.snapshotId),
                'lineageFp': _fingerprint(pendingImport.lineageId),
                'sourceDeviceFp': _fingerprint(pendingImport.sourceDeviceId),
                'generation': pendingImport.sourceGeneration,
                'stateHashFp': _fingerprint(pendingImport.stateSha256),
              },
        'lastTakeoverAt': lastTakeoverAt,
        'postTurnJobs': jobs,
        'generationRequest': await _generationRequestState(),
        'generationFinalRoute': await _generationFinalRoute(),
        'proactiveRequest': await _generationRequestState(setting: 'proactive_request_timing_v1'),
        'webPromptReadTiming': await _webPromptReadTiming(),
        'backupRestoreAttempts': restoreAttempts,
        'backupRestoreTiming': {
          for (final entry in _safeJsonObject(await db.getSetting('backup_restore_timing_v1') ?? '').entries)
            if (const ['validationMs', 'prepareFilesMs', 'databaseMs', 'commitFilesMs', 'at'].contains(entry.key) && entry.value is num)
              entry.key: entry.value,
        },
        'blockingGenerationStatus': generationJob?.status ?? 'none',
        'failedGenerationNeedsAttention': failedGeneration != null,
        'recordCounts': memoryStats,
        'chatTurnLease': chatTurnLease,
        'stateWriterLeases': stateWriterLeases,
        'emotionObservability': emotionDiagnostics,
        'persistentMood': {'enabled': await MoodService(db).enabled,
          ...(await MoodService(db).snapshot(now: now)).diagnostic()},
        'visibleReasoningLanguage': reasoningLanguageDiagnostics,
        'memoryRetrieval': memoryRetrievalDiagnostics,
        'memoryLifecycle': memoryLifecycleDiagnostics,
        'imageVision': visionDiagnostics,
        'attachmentPipeline': attachmentPipeline,
        'somaticObservability': somaticDiagnostics,
        'personalityTrials': personalityTrials,
        'personalityLearning': personalityLearning,
        'aiInterestEvidence': aiInterestEvidence,
        'selfExperience': selfExperience,
        'desireEvents': desireEvents,
        'dynamicMoe': {
          'd2': {
            'enabled': moeState.enabled,
            'policyVersion': moeState.policyVersion,
            'stateUpdatedAt': moeState.updatedAt.millisecondsSinceEpoch,
          },
          'd3': {
            'enabled': moeExpressionEnabled,
            'mode': moeState.expressionMode.name,
            'planNeutral': moePlan.neutral,
            'primaryPresent': moePlan.primary != null,
            'secondaryPresent': moePlan.secondary != null,
            'promptConsumption': moePromptTelemetry,
          },
          'privacy': {
            'promptBodiesIncluded': false,
            'styleDirectivesIncluded': false,
            'axisOrRecipeNamesIncluded': false,
            'valuesOrThresholdsIncluded': false,
            'eventProvenanceIncluded': false,
          },
        },
        'nsfwRouting': {
          'active': (await db.getSetting('nsfw_active')) == '1',
          'referenceActive':
              (await db.getSetting('nsfw_reference_active')) == '1',
          'source': await db.getSetting('nsfw_route_source') ?? 'initial',
          'manualOverridePending':
              (await db.getSetting('nsfw_manual_override') ?? '').isNotEmpty,
          'promptBodiesIncluded': false,
          'chatContentIncluded': false,
        },
        'errorFlags': {
          'backgroundErrorCount': backgroundErrorCount,
          'hasBackgroundError': hasBackgroundError,
          'backgroundErrorCategory': backgroundErrorCategory,
          'backgroundErrorAt': backgroundErrorAt,
          'hasGenerationRecoveryError':
              (await db.getSetting('last_generation_recovery_error') ?? '').isNotEmpty,
          'hasAsyncWorkerError': (await db.getSetting('last_async_worker_error') ?? '').isNotEmpty,
          'hasMaintenanceError': hasMaintenanceError,
          'maintenanceErrorCategory': maintenanceErrorCategory,
          'maintenanceErrorAt': maintenanceErrorAt,
          'maintenanceSuccessAt': maintenanceSuccessAt,
          'hasDailyContinuityError':
              (await db.getSetting('last_daily_continuity_error') ?? '').isNotEmpty,
          'hasTtsError': (await db.getSetting('last_tts_error') ?? '').isNotEmpty,
        },
        'recovery': {
          'state': recoveryState,
          'cycleCount': int.tryParse(
                await db.getSetting('recovery_orchestrator_cycle_count') ?? '',
              ) ??
              0,
          'hasLastError': hasRecoveryError,
          'lastErrorCategory': recoveryErrorCategory,
          'lastErrorAt': recoveryErrorAt,
        },
        'cedarRealtime': cedarRealtime,
        'grounding': {
          ...grounding.toRedactedJson(),
          'proactiveGuardBlockCount': int.tryParse(
                await db.getSetting('grounding_guard_block_count') ?? '',
              ) ??
              0,
          'proactiveGuardLastAt': int.tryParse(
                await db.getSetting('grounding_guard_last_at') ?? '',
              ) ??
              0,
          'proactiveGuardLastReason':
              await db.getSetting('grounding_guard_last_reason') ?? '',
          'proactiveGroundingRetryCount': int.tryParse(
                await db.getSetting('grounding_retry_count') ?? '',
              ) ??
              0,
          'proactiveGroundingRetryLastAt': int.tryParse(
                await db.getSetting('grounding_retry_last_at') ?? '',
              ) ??
              0,
          'proactiveGroundingRetryLastReason':
              await db.getSetting('grounding_retry_last_reason') ?? '',
        },
        'serviceTemplateGuard': {
          'matchCount': int.tryParse(
                await db.getSetting('service_template_guard_match_count') ?? '',
              ) ??
              0,
          'rewriteCount': int.tryParse(
                await db.getSetting('service_template_guard_rewrite_count') ?? '',
              ) ??
              0,
          'blockCount': int.tryParse(
                await db.getSetting('service_template_guard_block_count') ?? '',
              ) ??
              0,
          'lastAt': int.tryParse(
                await db.getSetting('service_template_guard_last_at') ?? '',
              ) ??
              0,
          'lastMode':
              await db.getSetting('service_template_guard_last_mode') ?? '',
          'lastAction':
              await db.getSetting('service_template_guard_last_action') ?? '',
          'lastReason':
              await db.getSetting('service_template_guard_last_reason') ?? '',
          'lastFamily':
              await db.getSetting('service_template_guard_last_family') ?? '',
          'matchedTextIncluded': false,
          'chatContentIncluded': false,
        },
        'informationQuestionGuard': {
          'matchCount': int.tryParse(
                await db.getSetting('information_question_guard_match_count') ?? '',
              ) ??
              0,
          'rewriteCount': int.tryParse(
                await db.getSetting('information_question_guard_rewrite_count') ?? '',
              ) ??
              0,
          'blockCount': int.tryParse(
                await db.getSetting('information_question_guard_block_count') ?? '',
              ) ??
              0,
          'lastAt': int.tryParse(
                await db.getSetting('information_question_guard_last_at') ?? '',
              ) ??
              0,
          'lastReason':
              await db.getSetting('information_question_guard_last_reason') ?? '',
          'matchedTextIncluded': false,
          'chatContentIncluded': false,
        },
        'agentTools': {
          'registry': 'unified_v1',
          'userTurnRequestCount': int.tryParse(
                await db.getSetting('agent_tool_user_turn_request_count') ?? '',
              ) ??
              0,
          'userTurnSuccessCount': int.tryParse(
                await db.getSetting('agent_tool_user_turn_success_count') ?? '',
              ) ??
              0,
          'userTurnFailureCount': int.tryParse(
                await db.getSetting('agent_tool_user_turn_failure_count') ?? '',
              ) ??
              0,
          'lastTool':
              await db.getSetting('agent_tool_user_turn_last_tool') ?? '',
          'lastStatus':
              await db.getSetting('agent_tool_user_turn_last_status') ?? '',
          'lastReasonTag':
              await db.getSetting('agent_tool_user_turn_last_reason_tag') ?? '',
          'lastResultCount': int.tryParse(
                await db.getSetting('agent_tool_user_turn_last_result_count') ??
                    '',
              ) ??
              0,
          'lastErrorCode':
              await db.getSetting('agent_tool_user_turn_last_error_code') ?? '',
          'lastAt': int.tryParse(
                await db.getSetting('agent_tool_user_turn_last_at') ?? '',
              ) ??
              0,
          'loopMode': 'bounded_observe_act_verify_v2',
          'maxPlanningRoundsPerTurn': AgentTaskLoopPolicy.maxPlanningRounds,
          'deepThinkingEnabled': (await db.getSetting('deep_thinking_enabled')) == '1',
          'lastTurnDeepThinking': (await db.getSetting('agent_v2_last_deep_thinking')) == '1',
          'deepMaxPlanningRounds': AgentTaskLoopPolicy.deepMaxPlanningRounds,
          'deepMaxToolCalls': AgentTaskLoopPolicy.deepMaxToolCalls,
          'maxCallsPerPlanningRound': 2,
          'maxCallsPerTurn': AgentTaskLoopPolicy.maxToolCalls,
          'v2TurnCount': int.tryParse(
                await db.getSetting('agent_v2_turn_count') ?? '',
              ) ??
              0,
          'v2MultiRoundTurnCount': int.tryParse(
                await db.getSetting('agent_v2_multi_round_turn_count') ?? '',
              ) ??
              0,
          'v2LastPlanningRounds': int.tryParse(
                await db.getSetting('agent_v2_last_planning_rounds') ?? '',
              ) ??
              0,
          'v2LastToolCalls': int.tryParse(
                await db.getSetting('agent_v2_last_tool_calls') ?? '',
              ) ??
              0,
          'v2LastVerification':
              await db.getSetting('agent_v2_last_verification') ?? '',
          'v2LastAt': int.tryParse(
                await db.getSetting('agent_v2_last_at') ?? '',
              ) ??
              0,
          'countsAgainstAutonomousBudget': false,
          'argumentsIncluded': false,
          'resultBodiesIncluded': false,
          'recentOutcomes': agentToolOutcomes,
          'albumSearch': {
            'requestCount': int.tryParse(
                  await db.getSetting('album_search_tool_request_count') ?? '',
                ) ??
                0,
            'successCount': int.tryParse(
                  await db.getSetting('album_search_tool_success_count') ?? '',
                ) ??
                0,
            'noResultCount': int.tryParse(
                  await db.getSetting('album_search_tool_no_result_count') ??
                      '',
                ) ??
                0,
            'failureCount': int.tryParse(
                  await db.getSetting('album_search_tool_failure_count') ?? '',
                ) ??
                0,
            'lastOutcome':
                await db.getSetting('album_search_tool_last_outcome') ?? '',
            'lastResultCount': int.tryParse(
                  await db.getSetting('album_search_tool_last_result_count') ??
                      '',
                ) ??
                0,
            'lastAt': int.tryParse(
                  await db.getSetting('album_search_tool_last_at') ?? '',
                ) ??
                0,
            'queryIncluded': false,
            'titlesOrSummariesIncluded': false,
            'imageBytesOrPathsIncluded': false,
            'urlsOrHashesIncluded': false,
            'commentsIncluded': false,
          },
        },
        'desireCore': {
          'adultRelationshipDriveEnabled': adultRelationshipDriveEnabled,
          'drives': {
            for (final entry in desireSnapshot.drives.entries)
              entry.key.name: double.parse(entry.value.toStringAsFixed(4)),
          },
          'baselines': {
            for (final entry in desireSnapshot.baselines.entries)
              entry.key.name: double.parse(entry.value.toStringAsFixed(4)),
          },
          'refractoryMinutes': refractoryMinutes,
          'lastIntent': desireSnapshot.lastIntent ?? '',
          'lastIntentDrive': desireSnapshot.lastIntentDrive ?? '',
          'lastIntentScore': desireSnapshot.lastIntentScore == null
              ? null
              : double.parse(desireSnapshot.lastIntentScore!.toStringAsFixed(4)),
          'lastSatisfiedAction': desireSnapshot.lastSatisfiedAction ?? '',
          'lastSatisfiedAt': desireSnapshot.lastSatisfiedAt?.millisecondsSinceEpoch ?? 0,
          'satisfactionLedger': satisfactionLedger.diagnostic(now),
          'screenOffContactWindow': {
            'policy': 'one_pulse_per_screen_off_session_v1',
            'minimumOffMinutes': 90,
            'lastReason':
                await db.getSetting('screen_off_contact_last_reason') ?? 'never',
            'lastNightScale': double.tryParse(
                  await db.getSetting('screen_off_contact_last_scale') ?? '',
                ) ??
                0.0,
            'lastPulseAt': int.tryParse(
                  await db.getSetting('screen_off_contact_last_pulse_at') ?? '',
                ) ??
                0,
            'treatsScreenOffAsUserFree': false,
          },
          'fatigueGateActive':
              currentFatigue >= DesireCorePolicy.fatigueRestGate,
          'fatiguePolicyMode': 'circadian_affect_debt_v04191',
          'dailyWake': wake.toJson(now),
          'circadianFatigue': {
            'localHour': now.hour,
            'floor': double.parse(
              circadianFatigueFloor.toStringAsFixed(4),
            ),
            'current': double.parse(currentFatigue.toStringAsFixed(4)),
            'floorAppliedToCurrent':
                currentFatigue + 0.0001 >= circadianFatigueFloor,
            'competitionFloor': DesireCorePolicy.fatigueCompetitionFloor,
            'restCompeting': restCandidate != null,
            'restScore': restCandidate == null
                ? 0.0
                : double.parse(restCandidate.score.toStringAsFixed(4)),
            'strongestNonRestScore': strongestNonRestCandidate == null
                ? 0.0
                : double.parse(
                    strongestNonRestCandidate.score.toStringAsFixed(4),
                  ),
            'outboundActionPenalty': double.parse(
              DesireCorePolicy.fatigueActionPenalty(
                currentFatigue,
                affect: fatigueAffect,
              )
                  .toStringAsFixed(4),
            ),
            'affectMode': fatigueAffect.mode,
            'positiveActivation': double.parse(
              fatigueAffect.positiveActivation.toStringAsFixed(4),
            ),
            'negativeRestlessness': double.parse(
              fatigueAffect.negativeRestlessness.toStringAsFixed(4),
            ),
            'sleepDebt': double.parse(
              fatigueAffect.sleepDebt.toStringAsFixed(4),
            ),
            'restScoreAdjustment': double.parse(
              fatigueAffect.restScoreAdjustment.toStringAsFixed(4),
            ),
            'actionPenaltyAdjustment': double.parse(
              fatigueAffect.actionPenaltyAdjustment.toStringAsFixed(4),
            ),
            'debtUpdatedAt':
                fatigueAffect.updatedAt?.millisecondsSinceEpoch ?? 0,
            'lastExertionAt':
                fatigueAffect.lastExertionAt?.millisecondsSinceEpoch ?? 0,
            'lastExertionSource': fatigueAffect.lastExertionSource,
            'strongDesireOverrideActive': strongDesireOverrideActive,
            'hardVetoEnabled': false,
            'outboundFatigueCostEnabled': true,
            'overrideCount': fatigueOverrideCount,
            'lastOverrideAt': fatigueOverrideLastAt,
            'lastOverrideDrive': fatigueOverrideLastDrive,
            'lastOverrideCost': double.parse(
              fatigueOverrideLastCost.toStringAsFixed(4),
            ),
            'thoughtOrMessageTextIncluded': false,
            'userScheduleTextIncluded': false,
          },
          'intimacyActionAllowed': adultRelationshipDriveEnabled,
          'wildcardCooldownMinutes': desireSnapshot.lastWildcardAt == null
              ? 0
              : max(
                  0,
                  DesireCorePolicy.wildcardCooldown.inMinutes -
                      now.difference(desireSnapshot.lastWildcardAt!).inMinutes,
                ),
          'selected': desireCandidates.isEmpty
              ? null
              : {
                  'drive': desireCandidates.first.drive.name,
                  'action': desireCandidates.first.action,
                  'score': double.parse(desireCandidates.first.score.toStringAsFixed(4)),
                  'reasonSource': ThoughtProvenancePolicy
                      .fromSource(desireCandidates.first.reasonSource)
                      .key,
                  'hasThought': desireCandidates.first.thoughtId != null,
                },
          'topCandidates': desireCandidates.take(4).map((candidate) => {
                'drive': candidate.drive.name,
                'action': candidate.action,
                'score': double.parse(candidate.score.toStringAsFixed(4)),
                'hasThought': candidate.thoughtId != null,
              }).toList(),
          'activeThoughtCount': desireThoughts.length,
          'thoughtProvenanceCounts': provenanceCounts,
          'innerVoiceContinuity': {
            'policy': 'first_person_reaction_expression_v2',
            'usesPersistedDesireAndThoughtMetadata': true,
            'storesRawReasoningAsMemory': false,
            'strongestResidueDrive': strongestResidue?.driveKey ?? '',
            'strongestResidueState': strongestResidue?.lifecycleState ?? 'none',
            'strongestResidueBand': strongestResidueWeight >= 0.68
                ? 'high'
                : strongestResidueWeight >= 0.32
                    ? 'medium'
                    : 'low',
          },
        },
        'autonomousActions': autonomousActions,
        'autonomousBehaviors': autonomousBehaviors,
        'publicWebCandidates': publicWebCandidates,
        'companionAlbum': companionAlbum,
        'providerHealth': providerHealth,
        'webStageHistory': await WebTrace.recent(db),
        'deepSeekWebRecoveryEnabled': await db.getSetting(WebTrace.recoverySetting) == '1',
        'proactivePolicy': proactivePolicy,
        'proactiveSceneContinuity': _safeJsonObject(
          await db.getSetting('proactive_scene_continuity_last_v1') ?? '',
        ),
        'conversationInitiative': conversationInitiative,
        'conversationInitiativeAblation': conversationInitiativeAblation,
        'dialogueExpression': dialogueExpression,
        'autonomousExpression': _safeJsonObject(await db.getSetting('autonomous_expression_snapshot_v1') ?? '{}'),
        'backgroundPresence': {
          'lastWakeReason':
              await db.getSetting('recovery_orchestrator_last_wake_reason') ?? '',
          'lastProactiveReason':
              await db.getSetting('recovery_orchestrator_last_proactive_reason') ?? '',
          'lastPerceptionAt': int.tryParse(
                await db.getSetting('last_perception_capture_at') ?? '',
              ) ??
              0,
          'nextHeartbeatAt': int.tryParse(
                await db.getSetting('recovery_orchestrator_next_heartbeat_at') ?? '',
              ) ??
              0,
          'presenceMomentum': double.tryParse(
                await db.getSetting('presence_momentum_score') ?? '',
              ) ??
              0.0,
          'presenceEvidence': _safeJsonObject(
            await db.getSetting('presence_last_evidence') ?? '{}',
          ),
          'presenceSignalClass':
              await db.getSetting('presence_last_signal_class') ?? '',
          'presenceLastThoughtAt': int.tryParse(
                await db.getSetting('presence_last_thought_at') ?? '',
              ) ??
              0,
          'presenceLastThoughtStrength': double.tryParse(
                await db.getSetting('presence_last_thought_strength') ?? '',
              ) ??
              0.0,
          'lastGateBreakdown': _safeJsonObject(
            await db.getSetting('presence_last_gate_breakdown') ?? '',
          ),
        },
        'sharedVideoReplies': await VideoReplyDiagnostic.snapshot(db),
        'sharedVideoSampling': await VideoSamplingDiagnostic.snapshot(db),
        'sharedVideoDownloads': await _videoDownloads(),
        'nightlyDream': await DreamStore(db).diagnostics(),
        'deepReflection': _safeJsonObject(
          await db.getSetting('deep_reflection_last_execution_v1') ?? '{}',
        ),
        'backgroundRecall': _safeJsonObject(
          await db.getSetting('background_recall_diagnostic_v1') ?? '{}',
        ),
        'memoryPromptAdmission': _safeJsonObject(
          await db.getSetting('memory_prompt_admission_v042120') ?? '{}',
        ),
        'wishLifecycle': _safeJsonObject(
          await db.getSetting('companion_wish_last_review_v2') ?? '{}',
        ),
        'diaryGeneration': _safeJsonObject(
          await db.getSetting('simulated_phone_diary_last_attempt_v1') ?? '{}',
        ),
        'publicWebCompaction': {
          'enabled':
              (await db.getSetting('agnes_web_compaction_enabled')) != '0',
          'lastAttemptAt': int.tryParse(
                await db.getSetting('agnes_compaction_last_attempt_at') ?? '',
              ) ??
              0,
          'lastSuccessAt': int.tryParse(
                await db.getSetting('agnes_compaction_last_success_at') ?? '',
              ) ??
              0,
          'lastOutcome':
              await db.getSetting('agnes_compaction_last_outcome') ?? 'never',
          'lastInputCount': int.tryParse(
                await db.getSetting('agnes_compaction_last_input_count') ?? '',
              ) ??
              0,
          'lastOutputCount': int.tryParse(
                await db.getSetting('agnes_compaction_last_output_count') ?? '',
              ) ??
              0,
          'lastErrorCategory': ProviderHealth.errorCategory(
            await db.getSetting('agnes_compaction_last_error') ?? '',
          ),
          'queryOrWebContentIncluded': false,
          'apiSecretIncluded': false,
          'rawErrorIncluded': false,
        },
        'currentContext': {
          'available': (int.tryParse(
                    await db.getSetting('current_context_last_refresh_at') ?? '',
                  ) ??
                  0) >
              0,
          'lastRefreshAt': int.tryParse(
                await db.getSetting('current_context_last_refresh_at') ?? '',
              ) ??
              0,
          'lastRefreshReason':
              await db.getSetting('current_context_last_refresh_reason') ?? '',
          'refreshCount': int.tryParse(
                await db.getSetting('current_context_refresh_count') ?? '',
              ) ??
              0,
          'screenInteractive':
              (await db.getSetting('current_context_screen_interactive')) == '1',
          'deviceLocked':
              (await db.getSetting('current_context_device_locked')) == '1',
          'busyScore': double.tryParse(
                await db.getSetting('current_context_busy_score') ?? '',
              ) ??
              0.0,
          'currentActivityClass':
              await db.getSetting('current_context_current_activity') ?? '',
          'currentAppNameResolved':
              (await db.getSetting('current_context_current_app_resolved')) == '1',
          'currentAppNameIncluded': false,
          'currentAppSource':
              await db.getSetting('current_context_current_app_source') ?? 'none',
          'currentAppRetryUsed':
              (await db.getSetting('current_context_current_app_retry_used')) ==
                  '1',
          'dominantActivityClass':
              await db.getSetting('current_context_dominant_activity') ?? '',
          'observationCount': int.tryParse(
                await db.getSetting('current_context_observation_count') ?? '',
              ) ??
              0,
          'lastError': await db.getSetting('current_context_last_error') ?? '',
          'rawPackageOrTextIncluded': false,
          'desireAdvancedByRefresh': false,
        },
      };
      checks.add(const PreflightCheck(
        id: 'database',
        title: '本地数据库',
        level: 'pass',
        summary: '数据库可打开，身份与 schema 可读取。',
      ));
      final hasCurrentBackgroundFault = hasBackgroundError ||
          hasMaintenanceError ||
          hasRecoveryError ||
          recoveryState == 'error';
      checks.add(PreflightCheck(
        id: 'background_recovery',
        title: '后台自主循环与长期维护',
        level: hasCurrentBackgroundFault
            ? 'warn'
            : backgroundErrorCount > 0
                ? 'info'
                : 'pass',
        summary: hasMaintenanceError
            ? '当前长期维护失败，类别=$maintenanceErrorCategory；后台自主心跳可能在主动选择前中断。'
            : hasCurrentBackgroundFault
                ? '当前后台恢复循环仍有错误，类别=$recoveryErrorCategory/$backgroundErrorCategory。'
                : backgroundErrorCount > 0
                    ? '当前循环已恢复；历史累计后台错误 $backgroundErrorCount 次未清零，仅用于连续观察。'
                    : '后台恢复循环和长期维护未发现当前错误。',
      ));
      final aiToSelf = _asMap(somaticDiagnostics['aiToSelf']);
      final aiToSelfCount = (aiToSelf['total'] as num?)?.toInt() ?? 0;
      checks.add(PreflightCheck(
        id: 'somatic_ai_to_self',
        title: 'AI → self 感官回响',
        level: aiToSelfCount > 0 ? 'pass' : 'info',
        summary: aiToSelfCount > 0
            ? '至少一条已提交的 AI 自发完成动作产生了脱敏感官回响。'
            : '尚无 AI → self 正向事件；需用一条明确已完成的自发触碰动作定向验收。',
      ));
      final actionByStatus =
          _asMap(autonomousActions['byStatus']);
      final runningActions =
          (actionByStatus['running'] as num?)?.toInt() ?? 0;
      checks.add(PreflightCheck(
        id: 'autonomous_action_foundation',
        title: '自主行动公共底座',
        level: runningActions > 0 ? 'info' : 'pass',
        summary: runningActions > 0
            ? '当前存在已领取的自主工具任务；报告已保留脱敏执行状态。'
            : 'Desire → Intent → Tool Gate → Action → Outcome 持久化与脱敏诊断已就绪。',
      ));
      final publicWebRuntime =
          _asMap(publicWebCandidates['runtime']);
      final publicWebOutcome =
          publicWebRuntime['lastOutcome'] as String? ?? 'never';
      checks.add(PreflightCheck(
        id: 'public_web_discovery',
        title: '欲望驱动的公开网页发现',
        level: publicWebOutcome == 'provider_failure' ? 'warn' : 'pass',
        summary: publicWebOutcome == 'never'
            ? '真实 Provider 已接入；等待符合阈值的 Desire Intent，候选只进入不可信候选池。'
            : publicWebOutcome == 'provider_failure'
                ? '最近一次公开网页发现由 Provider/网络失败；脱敏原因已记录，未满足欲望。'
                : '公开网页发现已有脱敏运行结果；标题、摘要、网址、查询词均未进入报告。',
      ));
      if (transferLock) {
        final expected = pendingImport != null || pendingOutboundId.isNotEmpty;
        checks.add(PreflightCheck(
          id: 'transfer_lock',
          title: '设备接管锁',
          level: expected ? 'warn' : 'fail',
          summary: expected
              ? '当前有未完成的接管会话，写入已冻结。'
              : 'transfer_lock=1 但没有对应 pending snapshot，需要恢复检查。',
        ));
      } else if (pendingImport != null) {
        checks.add(const PreflightCheck(
          id: 'pending_import',
          title: '待接管状态',
          level: 'warn',
          summary: '存在已导入但尚未激活的状态包，本机应保持 standby。',
        ));
      } else {
        checks.add(PreflightCheck(
          id: 'ownership',
          title: 'Active Brain',
          level: active ? 'pass' : 'info',
          summary: active ? '本机是当前 Active Brain。' : '本机当前是 standby。',
        ));
      }
    } catch (_) {
      report['database'] = {'available': false};
      checks.add(const PreflightCheck(
        id: 'database',
        title: '本地数据库',
        level: 'fail',
        summary: '数据库或 ownership 状态无法读取。',
      ));
    }

    try {
      final native = _normalizeMap(await android.preflightStatus());
      report['native'] = native;
      final capabilities = _asMap(native['capabilities']);
      final androidInfo = _asMap(native['android']);
      final audio = _asMap(native['audio']);
      final selfHealCount =
          (capabilities['overlaySelfHealCount'] as num?)?.toInt() ?? 0;
      final coverSessionId =
          (capabilities['overlayCoverSessionId'] as num?)?.toInt() ?? 0;
      final coverState = capabilities['overlayCoverState'] as String? ?? 'idle';
      final inputSuspect = capabilities['overlayInputSuspect'] == true;
      final systemCoverActive = capabilities['overlaySystemCoverActive'] == true;
      final recoveryInProgress =
          capabilities['overlayRecoveryInProgress'] == true;
      final transientCoverRecovery = inputSuspect &&
          (systemCoverActive ||
              recoveryInProgress ||
              coverState == 'covered_detached' ||
              coverState == 'covered_suspect' ||
              coverState == 'exit_pending' ||
              coverState == 'recovery_scheduled');
      final possibleRecoveryLoop = coverSessionId > 0 &&
          selfHealCount > (coverSessionId * 2 + 2);
      report['overlayTouch'] = {
        'bubbleAttached': capabilities['overlayBubbleAttached'] == true,
        'bubbleTouchable': capabilities['overlayBubbleTouchable'] == true,
        'positionSafe': capabilities['overlayPositionSafe'] == true,
        'chatWindowAttached': capabilities['overlayChatWindowAttached'] == true,
        'chatExpanded': capabilities['overlayChatExpanded'] == true,
        'lastTouchAt': capabilities['overlayLastTouchAt'] ?? 0,
        'lastTouchAction': capabilities['overlayLastTouchAction'] ?? '',
        'lastSelfHealAt': capabilities['overlayLastSelfHealAt'] ?? 0,
        'lastSelfHealReason': capabilities['overlayLastSelfHealReason'] ?? '',
        'selfHealCount': selfHealCount,
        'inputSuspect': inputSuspect,
        'lastSystemCoverAt': capabilities['overlayLastSystemCoverAt'] ?? 0,
        'lastSystemCoverReason': capabilities['overlayLastSystemCoverReason'] ?? '',
        'lastCoverRecoveryAt': capabilities['overlayLastCoverRecoveryAt'] ?? 0,
        'windowVisibility': capabilities['overlayLastWindowVisibility'] ?? 0,
        'recoveryInProgress': recoveryInProgress,
        'coverRecoveryCount': capabilities['overlayCoverRecoveryCount'] ?? 0,
        'coverState': coverState,
        'systemCoverActive': systemCoverActive,
        'coverSessionId': coverSessionId,
        'coverRecoveryAttempt': capabilities['overlayCoverRecoveryAttempt'] ?? 0,
        'lastCoverExitAt': capabilities['overlayLastCoverExitAt'] ?? 0,
        'lastCoverExitReason': capabilities['overlayLastCoverExitReason'] ?? '',
        'lastCoverRecoveryResult':
            capabilities['overlayLastCoverRecoveryResult'] ?? '',
        'coverDetachCount': capabilities['overlayCoverDetachCount'] ?? 0,
        'coverHistory': capabilities['overlayCoverHistory'] ?? const [],
        'rawPackageIncluded': false,
        'transientSystemCoverRecovery': transientCoverRecovery,
        'possibleRecoveryLoop': possibleRecoveryLoop,
        'selfHealsPerCoverSession': coverSessionId <= 0
            ? 0.0
            : double.parse((selfHealCount / coverSessionId).toStringAsFixed(2)),
      };
      report['backgroundContinuity'] = {
        'processAgeMs': capabilities['processAgeMs'] ?? 0,
        'serviceUptimeMs': capabilities['serviceUptimeMs'] ?? 0,
        'serviceStartCount': capabilities['serviceStartCount'] ?? 0,
        'serviceCleanStopCount': capabilities['serviceCleanStopCount'] ?? 0,
        'possibleUncleanRestartCount':
            capabilities['possibleUncleanRestartCount'] ?? 0,
        'lastPossibleUncleanRestartAt':
            capabilities['lastPossibleUncleanRestartAt'] ?? 0,
        'lastTaskRemovedAt': capabilities['lastTaskRemovedAt'] ?? 0,
        'lastTrimMemoryAt': capabilities['lastTrimMemoryAt'] ?? 0,
        'lastTrimMemoryLevel': capabilities['lastTrimMemoryLevel'] ?? 0,
        'backgroundBrainReadyAt': capabilities['backgroundBrainReadyAt'] ?? 0,
        'backgroundBrainReadyCount': capabilities['backgroundBrainReadyCount'] ?? 0,
        'backgroundBrainFailureAt': capabilities['backgroundBrainFailureAt'] ?? 0,
        'backgroundBrainFailureCount':
            capabilities['backgroundBrainFailureCount'] ?? 0,
        'backgroundBrainFailureReason':
            capabilities['backgroundBrainFailureReason'] ?? '',
        'historicalExitReason':
            capabilities['historicalExitReason'] ?? 'unavailable',
        'historicalExitAt': capabilities['historicalExitAt'] ?? 0,
        'historicalExitStatus': capabilities['historicalExitStatus'] ?? 0,
        'historicalExitImportance':
            capabilities['historicalExitImportance'] ?? 0,
        'historicalExitProcessRole':
            capabilities['historicalExitProcessRole'] ?? 'unknown',
        'historicalExitPssKb': capabilities['historicalExitPssKb'] ?? 0,
        'historicalExitRssKb': capabilities['historicalExitRssKb'] ?? 0,
        'historicalLastAbnormalExits': _asMap(capabilities['historicalLastAbnormalExits']),
        for (final child in const ['Tts', 'Singing', 'Slam'])
          for (final field in const ['Reason', 'At', 'Status'])
            if (capabilities.containsKey('historical${child}ChildExit$field'))
              'historical${child}ChildExit$field': capabilities['historical${child}ChildExit$field'],
        'historicalExitDescriptionIncluded': false,
        'historicalExitTraceIncluded': false,
        'historicalAnrTraceAvailable':
            capabilities['historicalAnrTraceAvailable'] == true,
        'historicalAnrSanitizedSummaryVersion':
            capabilities['historicalAnrSanitizedSummaryVersion'] ?? 1,
        'historicalAnrMainThreadSeen':
            capabilities['historicalAnrMainThreadSeen'] == true,
        'historicalAnrMainThreadState':
            capabilities['historicalAnrMainThreadState'] ?? 'unknown',
        'historicalAnrAppFrameCount':
            capabilities['historicalAnrAppFrameCount'] ?? 0,
        'historicalAnrAppTopFrames':
            capabilities['historicalAnrAppTopFrames'] ?? const <String>[],
        'historicalAnrFrameCategories':
            capabilities['historicalAnrFrameCategories'] ?? const <String>[],
        'historicalAnrTraceSizeBucket':
            capabilities['historicalAnrTraceSizeBucket'] ?? 'unavailable',
        'historicalAnrTraceTruncated':
            capabilities['historicalAnrTraceTruncated'] == true,
        'historicalAnrRawTraceIncluded': false,
        'historicalNativeTraceAvailable':
            capabilities['historicalNativeTraceAvailable'] == true,
        'historicalNativeSanitizedSummaryVersion':
            capabilities['historicalNativeSanitizedSummaryVersion'] ?? 1,
        'historicalNativeSignalNumber':
            capabilities['historicalNativeSignalNumber'] ?? 0,
        'historicalNativeSignalName':
            capabilities['historicalNativeSignalName'] ?? 'unknown',
        'historicalNativeSignalCode':
            capabilities['historicalNativeSignalCode'] ?? 0,
        'historicalNativeSignalCodeName':
            capabilities['historicalNativeSignalCodeName'] ?? 'unknown',
        'historicalNativeAbortMessagePresent':
            capabilities['historicalNativeAbortMessagePresent'] == true,
        'historicalNativeAbortCategory':
            capabilities['historicalNativeAbortCategory'] ?? 'unavailable',
        'historicalNativeCauseCategories':
            capabilities['historicalNativeCauseCategories'] ?? const <String>[],
        'historicalNativeCrashThreadCategory':
            capabilities['historicalNativeCrashThreadCategory'] ?? 'unknown',
        'historicalNativeBacktraceModules':
            capabilities['historicalNativeBacktraceModules'] ?? const <String>[],
        'historicalNativeBacktraceFrameCategories':
            capabilities['historicalNativeBacktraceFrameCategories'] ??
                const <String>[],
        'historicalNativeTraceSizeBucket':
            capabilities['historicalNativeTraceSizeBucket'] ?? 'unavailable',
        'historicalNativeTraceTruncated':
            capabilities['historicalNativeTraceTruncated'] == true,
        'historicalNativeRawTraceIncluded': false,
        'batteryOptimizationIgnored':
            androidInfo['batteryOptimizationIgnored'] == true,
        'backgroundRestricted': androidInfo['backgroundRestricted'] == true,
        'contentsIncluded': false,
      };
      report['attachmentAnrCorrelation'] =
          AttachmentPipelineTelemetry.correlateHistoricalExit(
        attachmentPipeline,
        historicalExitAt:
            (capabilities['historicalExitAt'] as num?)?.toInt() ?? 0,
        historicalExitReason:
            capabilities['historicalExitReason']?.toString() ?? '',
      );
      final historicalExitAt =
          (capabilities['historicalExitAt'] as num?)?.toInt() ?? 0;
      final processStartedAt =
          (capabilities['processStartedAt'] as num?)?.toInt() ?? 0;
      final restartDeltaMs = historicalExitAt > 0 &&
              processStartedAt >= historicalExitAt
          ? processStartedAt - historicalExitAt
          : -1;
      final databaseReport = _asMap(report['database']);
      final attachmentCorrelation = _asMap(report['attachmentAnrCorrelation']);
      final blockingGenerationStatus =
          databaseReport['blockingGenerationStatus']?.toString() ?? 'unavailable';
      final backgroundBrainFailureAt =
          (capabilities['backgroundBrainFailureAt'] as num?)?.toInt() ?? 0;
      final lastTrimMemoryAt =
          (capabilities['lastTrimMemoryAt'] as num?)?.toInt() ?? 0;
      final accessibilityLastEventAtForAnr =
          (capabilities['accessibilityLastEventAt'] as num?)?.toInt() ?? 0;
      report['anrContext'] = {
        'historicalExitWasAnr':
            capabilities['historicalExitReason']?.toString() == 'anr',
        'restartDeltaBucket': restartDeltaMs < 0
            ? 'unavailable'
            : restartDeltaMs <= 2 * 1000
                ? 'within_2s'
                : restartDeltaMs <= 30 * 1000
                    ? 'within_30s'
                    : 'over_30s',
        'generationBlockingAtExport': blockingGenerationStatus != 'none' &&
            blockingGenerationStatus != 'unavailable',
        'generationFailureAtExport':
            databaseReport['failedGenerationNeedsAttention'] == true,
        'attachmentStageNearExit':
            attachmentCorrelation['possibleRecentAttachmentStage'] == true,
        'overlayRecoveryAtExport': recoveryInProgress,
        'overlayRecoveryLoopAtExport': possibleRecoveryLoop,
        'systemCoverAtExport': systemCoverActive,
        'backgroundBrainFailureSinceProcessStart':
            backgroundBrainFailureAt >= processStartedAt && processStartedAt > 0,
        'memoryTrimSinceProcessStart':
            lastTrimMemoryAt >= processStartedAt && processStartedAt > 0,
        'accessibilityEventStreamActiveAtExport':
            accessibilityLastEventAtForAnr > 0 &&
                now.millisecondsSinceEpoch - accessibilityLastEventAtForAnr <=
                    const Duration(seconds: 30).inMilliseconds,
        'accessibilityDeviceEventScheduledProcessCount':
            capabilities['accessibilityDeviceEventScheduledProcessCount'] ?? 0,
        'accessibilityDeviceEventCoalescedProcessCount':
            capabilities['accessibilityDeviceEventCoalescedProcessCount'] ?? 0,
        'sanitizedMainThreadTraceAvailable':
            capabilities['historicalAnrTraceAvailable'] == true,
        'sanitizedFrameCategories':
            capabilities['historicalAnrFrameCategories'] ?? const <String>[],
        'attribution': capabilities['historicalAnrTraceAvailable'] == true
            ? 'sanitized_trace_available'
            : 'unattributed_multi_signal_snapshot',
        'causalityEstablished': false,
        'rawTraceOrContentIncluded': false,
      };

      _addPermissionCheck(checks, 'overlay', '悬浮窗权限', capabilities['overlay'] == true);
      _addPermissionCheck(checks, 'usage', '使用情况访问', capabilities['usage'] == true);
      _addPermissionCheck(
        checks,
        'notification_listener',
        '通知访问',
        capabilities['notificationListener'] == true,
      );
      final accessibilityAuthorized =
          capabilities['accessibilityAuthorized'] == true ||
              capabilities['accessibility'] == true;
      final accessibilityConnected =
          capabilities['accessibilityConnected'] == true;
      final accessibilityComponentMatch =
          capabilities['accessibilityComponentMatch'] == true;
      final accessibilityPackageEntryCount =
          (capabilities['accessibilityPackageEntryCount'] as num?)?.toInt() ?? 0;
      final accessibilityEventCount =
          (capabilities['accessibilityEventCount'] as num?)?.toInt() ?? 0;
      final accessibilityLastEventAt =
          (capabilities['accessibilityLastEventAt'] as num?)?.toInt() ?? 0;
      final accessibilityProcessStartedAt =
          (capabilities['processStartedAt'] as num?)?.toInt() ?? 0;
      final accessibilityLastConnectedAt =
          (capabilities['accessibilityLastConnectedAt'] as num?)?.toInt() ?? 0;
      final accessibilityLastDisconnectedAt =
          (capabilities['accessibilityLastDisconnectedAt'] as num?)?.toInt() ?? 0;
      final accessibilityProbeAt =
          (capabilities['accessibilityStatusProbeAt'] as num?)?.toInt() ?? 0;
      final accessibilityProbeStale = accessibilityProbeAt > 0 &&
          now.millisecondsSinceEpoch - accessibilityProbeAt >
              const Duration(minutes: 2).inMilliseconds;
      final accessibilityProcessRestarted = !accessibilityConnected &&
          accessibilityLastConnectedAt > 0 &&
          accessibilityProcessStartedAt > accessibilityLastConnectedAt &&
          accessibilityLastDisconnectedAt < accessibilityLastConnectedAt;
      final accessibilityEventStalled = accessibilityConnected &&
          accessibilityEventCount > 0 &&
          accessibilityLastEventAt > 0 &&
          capabilities['screenInteractive'] == true &&
          capabilities['deviceLocked'] != true &&
          now.millisecondsSinceEpoch - accessibilityLastEventAt >
              const Duration(minutes: 45).inMilliseconds;
      final accessibilityHealthState = accessibilityProbeStale
          ? 'STALE_UI'
          : !accessibilityComponentMatch &&
                  accessibilityPackageEntryCount > 0
              ? 'COMPONENT_MISMATCH'
              : !accessibilityAuthorized
                  ? 'SYSTEM_DISABLED'
                  : !accessibilityConnected
                      ? accessibilityProcessRestarted
                          ? 'PROCESS_RESTARTED'
                          : 'ENABLED_NOT_CONNECTED'
                      : accessibilityEventCount <= 0 ||
                              accessibilityLastEventAt <= 0
                          ? 'CONNECTED_NO_EVENTS'
                          : accessibilityEventStalled
                              ? 'EVENT_STREAM_STALLED'
                              : 'CONNECTED_EVENTS_OK';
      report['accessibilityLifecycle'] = {
        'healthState': accessibilityHealthState,
        'authorized': accessibilityAuthorized,
        'componentMatch': accessibilityComponentMatch,
        'enabledEntryCount':
            capabilities['accessibilityEnabledEntryCount'] ?? 0,
        'packageEntryCount': accessibilityPackageEntryCount,
        'statusProbeAt': accessibilityProbeAt,
        'lastStatusProbeAt':
            capabilities['accessibilityLastStatusProbeAt'] ?? 0,
        'lastAuthorizationChangedAt':
            capabilities['accessibilityLastAuthorizationChangedAt'] ?? 0,
        'authorizationChangeCount':
            capabilities['accessibilityAuthorizationChangeCount'] ?? 0,
        'connected': accessibilityConnected,
        'serviceGeneration':
            capabilities['accessibilityServiceGeneration'] ?? 0,
        'connectCount': capabilities['accessibilityConnectCount'] ?? 0,
        'disconnectCount':
            capabilities['accessibilityDisconnectCount'] ?? 0,
        'interruptCount':
            capabilities['accessibilityInterruptCount'] ?? 0,
        'destroyCount': capabilities['accessibilityDestroyCount'] ?? 0,
        'eventCount': accessibilityEventCount,
        'allowedEventCount':
            capabilities['accessibilityAllowedEventCount'] ?? 0,
        'deviceEventScheduledProcessCount':
            capabilities['accessibilityDeviceEventScheduledProcessCount'] ?? 0,
        'deviceEventCoalescedProcessCount':
            capabilities['accessibilityDeviceEventCoalescedProcessCount'] ?? 0,
        'deviceEventWritesRunOffMainThread': true,
        'rootProbeProcessCount':
            capabilities['accessibilityRootProbeProcessCount'] ?? 0,
        'windowProbeProcessCount':
            capabilities['accessibilityWindowProbeProcessCount'] ?? 0,
        'queryCoalescedProcessCount':
            capabilities['accessibilityQueryCoalescedProcessCount'] ?? 0,
        'queryMaxDurationMs':
            capabilities['accessibilityQueryMaxDurationMs'] ?? 0,
        'runtimeTelemetryWriteCoalescingMs': 2000,
        'lastEventAt': accessibilityLastEventAt,
        'lastEventType': capabilities['accessibilityLastEventType'] ?? '',
        'lastEventPackageHash':
            capabilities['accessibilityLastEventPackageHash'] ?? '',
        'lastWindowEventAt':
            capabilities['accessibilityLastWindowEventAt'] ?? 0,
        'lastReadableRootAt': capabilities['accessibilityLastRootAt'] ?? 0,
        'rawPackageOrTextIncluded': false,
        'lastConnectedAt': capabilities['accessibilityLastConnectedAt'] ?? 0,
        'lastDisconnectedAt':
            capabilities['accessibilityLastDisconnectedAt'] ?? 0,
        'lastInterruptAt': capabilities['accessibilityLastInterruptAt'] ?? 0,
        'lastReason': capabilities['accessibilityLastReason'] ?? '',
      };
      checks.add(PreflightCheck(
        id: 'accessibility',
        title: '无障碍应用感知',
        level: accessibilityHealthState == 'CONNECTED_EVENTS_OK'
            ? 'pass'
            : accessibilityHealthState == 'CONNECTED_NO_EVENTS'
                ? 'info'
                : 'warn',
        summary: switch (accessibilityHealthState) {
          'SYSTEM_DISABLED' => '系统当前未授权；应用感知不会运行。',
          'COMPONENT_MISMATCH' =>
            '系统存在本 App 的无障碍条目，但组件名不匹配；请保存本报告。',
          'ENABLED_NOT_CONNECTED' =>
            '系统已授权但服务未连接；请进入无障碍设置重新开关后保存本报告。',
          'PROCESS_RESTARTED' =>
            'App 进程曾重启，系统授权仍在但服务尚未重新连接。',
          'CONNECTED_NO_EVENTS' =>
            '服务已连接，但本次安装尚未收到 AccessibilityEvent。',
          'EVENT_STREAM_STALLED' =>
            '服务仍标记连接，但事件流长时间无心跳，疑似已停滞。',
          'STALE_UI' => '当前权限快照已过期，请刷新页面后重新导出诊断。',
          _ => '系统授权、服务连接与事件流心跳均正常。',
        },
      ));
      _addPermissionCheck(
        checks,
        'post_notifications',
        '发送通知',
        capabilities['postNotifications'] == true,
      );

      report['currentAppFusion'] = {
        'source': capabilities['currentAppFusionSource'] ?? 'none',
        'ageMs': capabilities['currentAppFusionAgeMs'] ?? -1,
        'usageEventCount':
            capabilities['currentAppFusionUsageEventCount'] ?? 0,
        'labelResolved':
            capabilities['currentAppFusionLabelResolved'] == true,
        'rawPackageIncluded': false,
      };
      report['currentAppTracker'] = {
        'hasCandidate': capabilities['currentAppTrackerHasCandidate'] == true,
        'candidatePackageHash':
            capabilities['currentAppTrackerPackageHash'] ?? '',
        'observedAt': capabilities['currentAppTrackerObservedAt'] ?? 0,
        'ageMs': capabilities['currentAppTrackerAgeMs'] ?? -1,
        'source': capabilities['currentAppTrackerSource'] ?? '',
        'invalidatedAt':
            capabilities['currentAppTrackerInvalidatedAt'] ?? 0,
        'invalidationReason':
            capabilities['currentAppTrackerInvalidationReason'] ?? '',
        'windowProbeAt': capabilities['currentAppWindowProbeAt'] ?? 0,
        'windowCount': capabilities['currentAppWindowCount'] ?? 0,
        'activeWindowCount':
            capabilities['currentAppWindowActiveCount'] ?? 0,
        'focusedWindowCount':
            capabilities['currentAppWindowFocusedCount'] ?? 0,
        'candidateWindowCount':
            capabilities['currentAppWindowCandidateCount'] ?? 0,
        'windowResult': capabilities['currentAppWindowResult'] ?? '',
        'lastRetryCount': capabilities['currentAppLastRetryCount'] ?? 0,
        'lastRetryResult': capabilities['currentAppLastRetryResult'] ?? '',
        'lastRetryAt': capabilities['currentAppLastRetryAt'] ?? 0,
        'rawPackageIncluded': false,
      };
      report['proactiveNotificationDelivery'] = {
        'notificationsEnabled':
            capabilities['companionNotificationsEnabled'] == true,
        'lastPosted':
            capabilities['companionNotificationLastPosted'] == true,
        'lastAt': capabilities['companionNotificationLastAt'] ?? 0,
        'lastReason':
            capabilities['companionNotificationLastReason'] ?? '',
        'lastChannel':
            capabilities['companionNotificationLastChannel'] ?? '',
        'lastChannelImportance':
            capabilities['companionNotificationLastChannelImportance'] ?? -1,
        'lastSound': capabilities['companionNotificationLastSound'] ?? '',
        'style': capabilities['companionNotificationStyle'] ?? '',
        'lastAcknowledgedAt':
            capabilities['companionNotificationLastAcknowledgedAt'] ?? 0,
        'lastAcknowledgeReason':
            capabilities['companionNotificationLastAcknowledgeReason'] ?? '',
        'messageBodyIncluded': false,
      };
      final delayedStatus =
          capabilities['delayedProactiveTestStatus'] as String? ?? 'idle';
      report['delayedProactiveTest'] = {
        'status': delayedStatus,
        'scheduledAt':
            capabilities['delayedProactiveTestScheduledAt'] ?? 0,
        'dueAt': capabilities['delayedProactiveTestDueAt'] ?? 0,
        'firedAt': capabilities['delayedProactiveTestFiredAt'] ?? 0,
        'latencyMs': capabilities['delayedProactiveTestLatencyMs'] ?? -1,
        'appSource':
            capabilities['delayedProactiveTestAppSource'] ?? 'none',
        'appAgeMs': capabilities['delayedProactiveTestAppAgeMs'] ?? -1,
        'appCategory':
            capabilities['delayedProactiveTestAppCategory'] ?? 'unknown',
        'packageHash':
            capabilities['delayedProactiveTestPackageHash'] ?? '',
        'labelHash': capabilities['delayedProactiveTestLabelHash'] ?? '',
        'labelResolved':
            capabilities['delayedProactiveTestLabelResolved'] == true,
        'appResolutionResult':
            capabilities['delayedProactiveTestAppResolutionResult'] ?? 'not_run',
        'appRetryCount':
            capabilities['delayedProactiveTestAppRetryCount'] ?? 0,
        'overlayAssessment':
            capabilities['delayedProactiveTestOverlayAssessment'] ?? '',
        'notificationPosted':
            capabilities['delayedProactiveTestNotificationPosted'] == true,
        'notificationReason':
            capabilities['delayedProactiveTestNotificationReason'] ?? '',
        'cancelledAt':
            capabilities['delayedProactiveTestCancelledAt'] ?? 0,
        'cancelReason':
            capabilities['delayedProactiveTestCancelReason'] ?? '',
        'cancelRejectedAt':
            capabilities['delayedProactiveTestCancelRejectedAt'] ?? 0,
        'cancelRejectedReason':
            capabilities['delayedProactiveTestCancelRejectedReason'] ?? '',
        'rawAppIncluded': false,
        'memoryWritten': false,
        'modelCalled': false,
      };
      if (delayedStatus == 'completed') {
        final notificationPosted =
            capabilities['delayedProactiveTestNotificationPosted'] == true;
        final appResolved =
            capabilities['delayedProactiveTestLabelResolved'] == true;
        checks.add(PreflightCheck(
          id: 'delayed_proactive_notification',
          title: '5分钟测试 · 通知发布',
          level: notificationPosted ? 'pass' : 'warn',
          summary: notificationPosted
              ? '已向 Android 提交通知，横幅是否可见需在手机上确认。'
              : '测试已到点，${delayedNotificationOutcome(false, capabilities['delayedProactiveTestNotificationReason'])}。',
        ));
        checks.add(PreflightCheck(
          id: 'delayed_proactive_current_app',
          title: '5分钟测试 · 当前 App',
          level: appResolved ? 'pass' : 'warn',
          summary: appResolved
              ? '提醒触发时成功解析当前 App；来源和取样次数已脱敏记录。'
              : '提醒触发时多次取样仍未解析当前 App；通知成功不再掩盖此项失败。',
        ));
      } else if (delayedStatus == 'cancelled') {
        checks.add(PreflightCheck(
          id: 'delayed_proactive_cancelled',
          title: '5分钟测试 · 已取消',
          level: 'info',
          summary: '这次测试没有触发通知；取消时间和确认入口已脱敏记录。',
        ));
      }

      final overlayEnabled = capabilities['overlayUserEnabled'] == true;
      final overlayRunning = capabilities['overlayRunning'] == true;
      final backgroundReady = capabilities['backgroundBrainReady'] == true;
      checks.add(PreflightCheck(
        id: 'background_brain',
        title: '后台大脑连接',
        level: !overlayEnabled
            ? 'info'
            : overlayRunning && backgroundReady
                ? 'pass'
                : 'warn',
        summary: !overlayEnabled
            ? '悬浮陪伴未启用，本轮不要求后台 FlutterEngine 常驻。'
            : overlayRunning && backgroundReady
                ? '常驻服务与后台 Dart 命令通道均已就绪。'
                : '悬浮服务已启用，但后台 Dart 命令通道尚未就绪或正在恢复。',
      ));

      final bubbleAttached = capabilities['overlayBubbleAttached'] == true;
      final bubbleTouchable = capabilities['overlayBubbleTouchable'] == true;
      final bubblePositionSafe = capabilities['overlayPositionSafe'] == true;
      final chatWindowAttached = capabilities['overlayChatWindowAttached'] == true;
      final chatExpanded = capabilities['overlayChatExpanded'] == true;
      checks.add(PreflightCheck(
        id: 'overlay_touch',
        title: '悬浮球触摸健康',
        level: !overlayEnabled
            ? 'info'
            : possibleRecoveryLoop
                ? 'warn'
                : bubbleAttached && bubbleTouchable && bubblePositionSafe &&
                        (!chatWindowAttached || chatExpanded)
                    ? 'pass'
                    : transientCoverRecovery
                        ? 'info'
                        : 'warn',
        summary: !overlayEnabled
            ? '悬浮陪伴未启用，本轮不检查触摸窗口。'
            : possibleRecoveryLoop
                ? '系统页面次数与自愈次数不成比例，疑似重复恢复循环。'
                : bubbleAttached && bubbleTouchable && bubblePositionSafe &&
                        (!chatWindowAttached || chatExpanded)
                    ? '悬浮入口已附着、可触摸且位于系统安全区域。'
                    : transientCoverRecovery
                        ? '系统图片/文件/权限页面刚退出，悬浮输入通道正在一次性恢复。'
                        : '悬浮入口存在输入通道、坐标或隐藏聊天窗口异常；服务会尝试自动恢复。',
      ));

      final backgroundRestricted = androidInfo['backgroundRestricted'] == true;
      final batteryIgnored = androidInfo['batteryOptimizationIgnored'] == true;
      checks.add(PreflightCheck(
        id: 'background',
        title: 'Android 后台条件',
        level: backgroundRestricted ? 'warn' : 'pass',
        summary: backgroundRestricted
            ? '系统报告 App 处于后台受限状态。'
            : batteryIgnored
                ? '未发现后台限制，且已忽略电池优化。'
                : '未发现后台限制；电池优化仍可能由厂商系统影响长期保活。',
      ));

      final outputs = (audio['outputDevices'] as List?) ?? const [];
      final audioMode = (audio['mode'] as num?)?.toInt() ?? 0;
      checks.add(PreflightCheck(
        id: 'audio_route',
        title: 'Android 音频输出',
        level: outputs.isEmpty || audioMode != 0 ? 'warn' : 'pass',
        summary: outputs.isEmpty
            ? '没有读取到可用输出设备。'
            : audioMode != 0
                ? '当前 Android 音频模式不是普通模式，来电/通话可能影响 TTS。'
                : '已读取到本机音频输出路由。',
      ));
    } catch (_) {
      report['native'] = {'available': false};
      checks.add(const PreflightCheck(
        id: 'android_bridge',
        title: 'Android 原生桥',
        level: 'fail',
        summary: '无法读取 Android preflight 状态。',
      ));
    }

    try {
      TtsStatus status = deep
          ? await tts.status()
          : await tts.localStatus().timeout(const Duration(seconds: 2));
      if (deep) {
        status = await tts.verifyArtifacts();
        if (status.integrityVerified) status = await tts.initialize();
      }
      report['tts'] = {
        'available': status.available,
        'runtimeChecked': deep,
        'initialized': status.initialized,
        'engine': status.engine,
        'integrity': status.integrity,
        'artifactCount': status.artifactCount,
        'goldenReference': status.goldenReference,
        'diagnosticStage': status.diagnosticStage,
        'diagnosticTrace': status.diagnosticTrace,
        // Detail is intentionally omitted from export: native errors are kept
        // in the redacted RuntimeDiagnosticStore instead.
      };
      final ok = status.available && (!deep || (status.integrityVerified && status.initialized));
      checks.add(PreflightCheck(
        id: 'tts',
        title: deep ? 'TTS 资源校验与初始化' : 'TTS 安装资源',
        level: ok ? 'pass' : 'fail',
        summary: deep
            ? ok
                ? '本地语音资源校验通过，语音引擎初始化成功。本次未播放声音。'
                : '本地语音资源校验或语音引擎初始化未通过。'
            : status.available
                ? 'TTS 安装资源存在；子进程与发声状态需在深度自检或试听时确认。'
                : 'APK 中没有读取到 TTS 安装资源。',
      ));
    } catch (_) {
      report['tts'] = {'available': false, 'deepAttempted': deep};
      checks.add(PreflightCheck(
        id: 'tts',
        title: 'TTS 本地核心',
        level: 'fail',
        summary: deep ? '深度 TTS 自检发生异常。' : 'TTS 状态无法读取。',
      ));
    }

    try {
      final events = await android.runtimeDiagnostics(limit: 120);
      report['runtimeDiagnostics'] = events.map(_normalizeMap).toList();
      final errors = events.where((e) => e['severity'] == 'error').length;
      checks.add(PreflightCheck(
        id: 'runtime_history',
        title: '本机运行诊断历史',
        level: errors == 0 ? 'pass' : 'warn',
        summary: errors == 0
            ? '最近的脱敏 Native 诊断中没有 error。'
            : '最近脱敏 Native 诊断中有 $errors 条 error，可随报告导出定位。',
      ));
    } catch (_) {
      report['runtimeDiagnostics'] = const [];
    }

    report['checks'] = checks.map((e) => e.toJson()).toList();
    return PreflightSnapshot(
      createdAt: now,
      deep: deep,
      checks: checks,
      report: report,
    );
  }

  // Treat every JEV entry as potentially containing private dialogue. No
  // attempt to infer the absence of personal text from a model's response.
  static Map<String, Object> _decisionPrivacy(bool included) => {
    'relationshipPlaintextIncluded': included,
    'messageBodiesIncluded': included,
    'chatExcerptsMayBePresent': included,
    'jevDecisionContextIncluded': included,
    'jevDecisionLimit': JevUsageLog.limit,
    'fullConversationArchiveIncluded': false,
  };

  static Map<String, Object> restoreHealth(String? phase, String? raw) {
    final result = <String, Object>{
      if (const {'preparing', 'saving', 'unknown', 'delivered'}.contains(phase))
        'outboundStage': phase!,
    };
    if (raw != null && raw.length <= 4096) {
      try {
        final value = jsonDecode(raw);
        if (value is Map) {
          for (final key in const ['committed', 'recoveredOnRestart',
              'calendarMirrorReplaced', 'calendarActive', 'calendarScheduled']) {
            if (value[key] is bool) result[key] = value[key] as bool;
          }
        }
      } on FormatException {
        // A broken diagnostic is not a reason to lose the rest of the report.
      }
    }
    return result;
  }

  /// Build the technical report from a closed list. New full-report keys,
  /// strings from providers, diagnostics history and JEV context stay out.
  static String formatExport(PreflightSnapshot snapshot, {required bool technical}) {
    final report = snapshot.report;
    final native = report['native'];
    final app = native is Map ? native['app'] : null;
    final version = app is Map ? app['versionName'] : null;
    final code = app is Map ? app['versionCode'] : null;
    final safe = version is String && RegExp(r'^[0-9]{1,5}(\.[0-9]{1,5}){1,4}$').hasMatch(version);
    final buildLabel = safe ? 'v$version${code is int && code > 0 ? '+$code' : ''}' : 'unknown build';
    final raw = report['database'];
    final database = raw is Map ? raw : const {};
    final health = database['restoreHealth'];
    final attempts = report['backupRestoreAttempts'];
    final entries = report['jevShortUsage'];
    final count = entries is List ? entries.length : 0;
    final output = technical ? <String, Object?>{
      'format': 'ai-companion-technical-summary-v1',
      'createdAt': snapshot.createdAt.toUtc().toIso8601String(),
      'deep': snapshot.deep,
      'privacy': {
        'relationshipPlaintextIncluded': false,
        'messageBodiesIncluded': false,
        'jevDecisionContextIncluded': false,
        'chatExcerptsMayBePresent': false,
        'apiSecretsIncluded': false,
        'rawNotificationTextIncluded': false,
        'rawAccessibilityTextIncluded': false,
      },
      'checks': {
        'count': snapshot.checks.length,
        'failures': snapshot.failures,
        'warnings': snapshot.warnings,
        'attention': [
          for (final check in snapshot.checks)
            if ((check.level == 'fail' || check.level == 'warn') &&
                RegExp(r'^[a-z0-9_]{1,70}$').hasMatch(check.id))
              {'id': check.id, 'level': check.level},
        ],
      },
      'database': {
        for (final k in const ['available', 'activeBrain', 'transferLock'])
          if (database[k] is bool) k: database[k],
        for (final k in const ['schemaVersion', 'stateGeneration'])
          if (database[k] is int) k: database[k],
        'pendingOutbound': database['pendingOutbound'] is Map,
        'pendingImport': database['pendingImport'] is Map,
        if (health is Map) 'restoreHealth': {
          for (final k in const ['committed', 'recoveredOnRestart',
              'calendarMirrorReplaced', 'calendarActive', 'calendarScheduled'])
            if (health[k] is bool) k: health[k],
          if (const {'preparing', 'saving', 'unknown', 'delivered'}.contains(health['outboundStage']))
            'outboundStage': health['outboundStage'],
        },
      },
      'backupRestoreAttempts': backupRestoreSummary(attempts is List ? attempts : const []),
    } : {
      ...report,
      'privacy': {
        if (report['privacy'] is Map) ...(report['privacy'] as Map),
        ..._decisionPrivacy(count > 0),
      },
    };
    final header = technical
        ? 'REDACTED LOCAL DIAGNOSTIC REPORT · 技术摘要 · 不含 JEV 上下文、聊天原文或原始日志。'
        : '私人完整诊断 · 附有 $count 条 JEV 判断记录（最多 ${JevUsageLog.limit} 条）。判断问题和上下文可能包含聊天原话，请勿公开。';
    return 'AI Companion $buildLabel · $header\n\n${const JsonEncoder.withIndent('  ').convert(output)}';
  }

  Future<bool> export(PreflightSnapshot snapshot, {bool technical = false}) async {
    final temp = await getTemporaryDirectory();
    final stamp = snapshot.createdAt.toUtc().toIso8601String().replaceAll(':', '-').replaceAll('.', '-');
    final name = technical ? 'ai_companion_technical_$stamp.txt' : 'ai_companion_diagnostics_$stamp.txt';
    final file = File(p.join(temp.path, name));
    await file.writeAsString(formatExport(snapshot, technical: technical), flush: true);
    try {
      return await android.saveDiagnosticReport(
        sourcePath: file.path,
        suggestedName: name,
      );
    } finally {
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
  }

  Future<void> clearNativeHistory() => android.clearRuntimeDiagnostics();

  void _addPermissionCheck(
    List<PreflightCheck> checks,
    String id,
    String title,
    bool enabled,
  ) {
    checks.add(PreflightCheck(
      id: id,
      title: title,
      level: enabled ? 'pass' : 'warn',
      summary: enabled ? '已授权。' : '尚未授权；相关能力在真机测试时不可用。',
    ));
  }

  String _fingerprint(String raw) {
    if (raw.trim().isEmpty) return '';
    return sha256.convert(utf8.encode(raw)).toString().substring(0, 12);
  }

  Map<String,Object?> _qqOperationFailures(String raw) {
    const phases={'context','vision','participation','reply_generation','first_reply','second_reply',
      'illustration_generation','sketch_generation','sketch_request','sketch_json','sketch_validation','sketch_render','sketch_budget',
      'group_boundary','media_upload','send','archive','voice','voice_generation','voice_upload'};
    Map<String,Object?>? safe(Map item) {
      if(item['at'] is! int || item['attempt'] is! int || item['elapsed_ms'] is! int ||
        !phases.contains(item['phase']) || item['code'] is! String ||
        !RegExp(r'^[a-z0-9_]{1,64}$').hasMatch(item['code'] as String))return null;
      return {for(final k in ['at','phase','code','attempt','elapsed_ms'])k:item[k],...QqFailureHistory.safeDetails(item)};
    }
    final rows=<Map<String,Object?>>[];
    for(final item in QqFailureHistory.decode(raw)) {
      final row=safe(item);if(row==null)continue;
      row['outcome']=QqFailureHistory.safeCode(item['outcome'] as String? ?? 'unknown');
      if(item['attempts'] is List)row['attempts']=[for(final a in (item['attempts'] as List).whereType<Map>())if(safe(a)!=null)safe(a)];
      rows.add(row);
    }
    return {'recentFailures':rows,'messageBodiesIncluded':false,'svgBodiesIncluded':false,
      'credentialsIncluded':false,'automaticSketchRetry':false,
      'formatRepairMaxAttempts':2,'repairConsumesBudget':true,'repairSharesRequestDeadline':true};
  }

  Map<String, Object?> _modelUsageSummary(String raw) {
    final byLane = <String, Map<String, int>>{};
    final recentPromptShapes = <Map<String, Object?>>[];
    final cedarRequests = <String, List<Map<String, Object?>>>{};
    var eventCount = 0;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        for (final item in decoded.whereType<Map>()) {
          eventCount += 1;
          final lane = item['lane']?.toString().trim() ?? '';
          final key = lane.isEmpty ? 'unclassified' : lane;
          final totals = byLane.putIfAbsent(key, () => <String, int>{
                'calls': 0,
                'inputTokens': 0,
                'outputTokens': 0,
                'cacheHitTokens': 0,
                'cacheMissTokens': 0,
              });
          totals['calls'] = totals['calls']! + 1;
          totals['inputTokens'] = totals['inputTokens']! +
              ((item['input_tokens'] as num?)?.toInt() ?? 0);
          totals['outputTokens'] = totals['outputTokens']! +
              ((item['output_tokens'] as num?)?.toInt() ?? 0);
          totals['cacheHitTokens'] = totals['cacheHitTokens']! +
              ((item['cache_hit_tokens'] as num?)?.toInt() ?? 0);
          totals['cacheMissTokens'] = totals['cacheMissTokens']! +
              ((item['cache_miss_tokens'] as num?)?.toInt() ?? 0);
          final shape = item['prompt_shape'];
          if (shape is Map) {
            recentPromptShapes.add(<String, Object?>{
              'lane': key,
              'at': (item['at'] as num?)?.toInt() ?? 0,
              'shape': _normalizeMap(shape),
            });
            if (key == 'cedar_background_plan' || key == 'cedar_outcome') {
              final samples = cedarRequests.putIfAbsent(key, () => []);
              samples.add({...recentPromptShapes.last,
                for (final field in ['input_tokens', 'output_tokens', 'cache_hit_tokens', 'cache_miss_tokens', 'cache_usage_available'])
                  if (item.containsKey(field)) field: item[field],
              });
              if (samples.length > 8) samples.removeAt(0);
            }
          }
        }
      }
    } catch (_) {}
    return <String, Object?>{
      'eventCount': eventCount,
      'deepseekCacheAudit': ModelUsageTelemetry.cacheAudit(raw),
      'recentCedarRequests': cedarRequests,
      'planningTasks': ModelUsageTelemetry.planningTasks(raw),
      'thirdChannelUsage': ModelUsageTelemetry.thirdChannelAudit(raw),
      'byLane': byLane,
      'recentPromptShapes': recentPromptShapes.length <= 24
          ? recentPromptShapes
          : recentPromptShapes.sublist(recentPromptShapes.length - 24),
      'promptBodiesIncluded': false,
      'promptSegmentHashesIncluded': true,
      'responseBodiesIncluded': false,
      'credentialsIncluded': false,
    };
  }

  Map<String, Object?> _safeJsonObject(String raw) {
    if (raw.trim().isEmpty) return const <String, Object?>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return const <String, Object?>{};
      return decoded.map((key, value) => MapEntry(key.toString(), value));
    } catch (_) {
      return const <String, Object?>{};
    }
  }

  Map<String, Object?> _normalizeMap(Map<dynamic, dynamic> raw) => {
        for (final entry in raw.entries)
          entry.key.toString(): _normalizeValue(entry.value),
      };

  Object? _normalizeValue(Object? value) {
    if (value is Map) return _normalizeMap(value);
    if (value is List) return value.map(_normalizeValue).toList();
    if (value is num || value is bool || value is String || value == null) return value;
    return value.toString();
  }

  Map<String, Object?> _asMap(Object? value) =>
      value is Map ? _normalizeMap(value) : const <String, Object?>{};
  Future<Map<String, Object?>> _webPromptReadTiming() async {
    final raw = (await db.getSetting('web_prompt_read_timing_v1') ?? '').split('|');
    if (raw.length != 4) return const {};
    return {
      for (final entry in ['at', 'requested', 'ready', 'elapsedMs'].asMap().entries)
        entry.value: int.tryParse(raw[entry.key]) ?? 0,
      'contentIncluded': false,
    };
  }

  Future<Map<String, Object?>> _generationFinalRoute() async {
    try {
      final value = jsonDecode(await db.getSetting('generation_final_route_v1') ?? '{}');
      if (value is! Map) return const {};
      return {
        'thirdAttempted': value['thirdAttempted'] == true,
        'thirdFailureCode': ThirdChannelEvent.safeCode(value['thirdFailureCode'] ?? ''),
        for (final key in ['jobId', 'reason', 'model'])
          key: value[key]?.toString().substring(0,
              min(160, value[key]?.toString().length ?? 0)) ?? '',
        'contentIncluded': false,
      };
    } catch (_) { return const {}; }
  }

  Future<Map<String, Object?>> _generationRequestState({String setting = 'generation_request_state_v1'}) async {
    try {
      final value = jsonDecode(await db.getSetting(setting) ?? '{}');
      if (value is! Map) return const {};
      final web = value['webDelivery'];
      // A restored settings row is untrusted. Keep only counts and bounded
      // numeric part positions, never the source object, URL or page text.
      return {
        if (web is Map) 'webDelivery': {
          for (final key in ['pageCount', 'wholePages', 'estimatedRoom'])
            if (web[key] is int && (web[key] as int) >= 0 && (web[key] as int) <= 98304)
              key: web[key],
          if (web['coverage'] is List) 'coverage': [
            for (final page in (web['coverage'] as List).whereType<Map>().take(48))
              {
                for (final key in ['parts', 'excerpts'])
                  if (page[key] is List) key: (page[key] as List).whereType<int>()
                      .where((n) => n > 0 && n <= 128).take(128).toList(),
              },
          ],
        },
        for (final key in ['lane', 'provider', 'configuredProvider', 'phase', 'errorType', 'streamEndReason'])
          key: value[key]?.toString().substring(0,
              min(96, value[key]?.toString().length ?? 0)) ?? '',
        'thirdAttempted': value['thirdAttempted'] == true,
        'thirdFailureCode': ThirdChannelEvent.safeCode(value['thirdFailureCode'] ?? ''),
        for (final key in ['startedAt', 'updatedAt', 'firstProgressMs', 'firstContentMs', 'elapsedMs',
          'terminalSignalMs', 'streamEndedMs', 'tailWaitMs', 'postStreamMs'])
          key: value[key] is num ? value[key] : 0,
        'contentIncluded': false,
      };
    } catch (_) { return const {}; }
  }

}
