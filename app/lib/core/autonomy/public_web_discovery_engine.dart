import '../ai/first_channel_model.dart';
import '../ai/generation_cancellation.dart';
import '../diagnostics/web_trace.dart';
import 'public_web_first_channel.dart';
import 'web_read_failure.dart';
import 'recent_web_topics.dart';
import 'ai_interest_evidence_policy.dart';
import '../mood/mood_service.dart';
import '../mood/mood_state.dart';
import 'package:uuid/uuid.dart';

import '../ai/deepseek_client.dart';
import '../database/app_database.dart';
import '../database/brain_work_fence.dart';
import '../database/conversation_source_store.dart';
import '../database/qq_context_evidence.dart';
import '../diagnostics/provider_health.dart';
import '../desire/desire_engine.dart';
import '../desire/fatigue_affect_controller.dart';
import '../models/autonomous_action.dart';
import '../models/desire_state.dart';
import '../models/public_web_candidate.dart';
import '../platform/android_bridge.dart';
import '../storage/secure_config.dart';
import 'autonomous_action_coordinator.dart';
import 'layered_public_web_provider.dart';
import 'public_web_discovery_policy.dart';
import 'public_web_appraisal_policy.dart';
import 'public_web_deepseek_appraiser.dart';
import 'public_web_question_planner.dart';
import 'subjective_search_seed.dart';
import 'wikimedia_public_web_provider.dart';

class PublicWebDiscoveryAvailability {
  const PublicWebDiscoveryAvailability({
    required this.available,
    required this.reason,
    required this.budgetLimit,
    required this.budgetUsed,
  });

  final bool available;
  final String reason;
  final int budgetLimit;
  final int budgetUsed;

  int get budgetRemaining =>
      (budgetLimit - budgetUsed).clamp(0, budgetLimit).toInt();
}

/// First scheduled autonomous tool provider.
///
/// It runs only after the existing Desire heartbeat has produced a snapshot,
/// uses a lossy subjective seed plus a fixed public fallback without exposing
/// user/Thought text, and stores untrusted results only in the candidate pool.
/// It never sends a message; proactive delivery remains a separate Gate.
class PublicWebDiscoveryEngine {
  PublicWebDiscoveryEngine({
    required this.db,
    required this.desire,
    required this.android,
    SecureConfig? secureConfig,
    PublicWebProvider? provider,
    PublicWebCandidateAppraiser? appraiser,
    PublicWebQuestionPlanner? questionPlanner,
    this.ai,
  })  : secureConfig = secureConfig ?? SecureConfig.instance,
        _providerOverride = provider,
        _appraiserOverride = appraiser,
        _questionPlannerOverride = questionPlanner;

  final AppDatabase db;
  final DesireEngine desire;
  final AndroidBridge android;
  final SecureConfig secureConfig;
  final PublicWebProvider? _providerOverride;
  final PublicWebCandidateAppraiser? _appraiserOverride;
  final PublicWebQuestionPlanner? _questionPlannerOverride;
  final DeepSeekClient? ai;
  final Uuid _uuid = Uuid();

  late final AutonomousActionCoordinator coordinator =
      AutonomousActionCoordinator(db);

  /// Resolve the recent route entirely on-device. Only a catalogue topic
  /// reaches the question planner; conversation evidence has a reset boundary
  /// distinct from the lifecycle of saved preferences and her own interests.
  static Future<PublicWebDiscoveryTopic> recentTopic(AppDatabase db, {
    required PublicWebDiscoveryTopic fallback,
    required DateTime instant,
    required List<String> recentKeys,
  }) async {
    final sql = await db.database;
    final own = await sql.query('ai_interest_candidates',
      columns: ['label', 'last_evidence_at'],
      where: "status = 'established' AND confidence >= ? AND version >= 1",
      whereArgs: [AiInterestEvidencePolicy.establishedConfidence],
      orderBy: 'last_evidence_at DESC', limit: 24);
    final ownLabels = own.where((row) {
      final stamp = row['last_evidence_at'] as num?;
      if (stamp == null) return false;
      final at = DateTime.fromMillisecondsSinceEpoch(stamp.toInt());
      return !at.isAfter(instant) &&
        const AiInterestEvidencePolicy().freshnessAt(at, instant) >= .25;
    }).map((row) => row['label'] as String? ?? '');
    final preferences = await db.memoriesByKind('preference', limit: 24);
    final recent = await sql.transaction((txn) async {
      final reset = int.tryParse(await BrainWorkFence.value(txn, 'conversation_context_reset_at')) ?? 0;
      final rows = await ConversationSourceStore.recentMaterials(txn, limit: 32,
          notBefore: instant.subtract(const Duration(days: 7)), notAfter: instant);
      return [
        for (final row in rows)
          if (row.message.isUser && row.source.mayGrow &&
              row.message.createdAt.millisecondsSinceEpoch > reset)
            QqContextEvidence.personalText(row.message.content),
      ];
    });
    return RecentWebTopics.choose(fallback: fallback, now: instant,
      ownInterest: ownLabels,
      userPreferences: preferences.where((p) => p.confidence >= .7).map((p) => p.content),
      userStatements: recent.where(QqContextEvidence.independentOriginal),
      recentKeys: recentKeys);
  }

  /// Capability availability is separate from motivation. Callers may turn
  /// an unavailable but still-strong intention into an explicit defer/wait
  /// candidate instead of redistributing its probability to another action.
  Future<PublicWebDiscoveryAvailability> availability({
    required DesireIntent sourceIntent,
    DateTime? now,
  }) async {
    final instant = now ?? DateTime.now();
    final recentVerified = await db.recentVerifiedPublicWebCount(now: instant);
    final budgetLimit = PublicWebDiscoveryPolicy.budgetLimitFor(
      intentScore: sourceIntent.score,
      recentVerifiedCount: recentVerified,
    );
    final budgetUsed = await db.autonomousToolUsageSince(
      AutonomousToolKind.publicWeb,
      instant.subtract(PublicWebDiscoveryPolicy.budgetWindow),
    );
    if ((await db.getSetting('public_web_discovery_enabled')) == '0') {
      return PublicWebDiscoveryAvailability(
        available: false,
        reason: 'disabled',
        budgetLimit: budgetLimit,
        budgetUsed: budgetUsed,
      );
    }
    if (budgetUsed >= budgetLimit) {
      return PublicWebDiscoveryAvailability(
        available: false,
        reason: 'budget_exhausted',
        budgetLimit: budgetLimit,
        budgetUsed: budgetUsed,
      );
    }
    return PublicWebDiscoveryAvailability(
      available: true,
      reason: 'available',
      budgetLimit: budgetLimit,
      budgetUsed: budgetUsed,
    );
  }

  Future<PublicWebDiscoveryDecision> maybeDiscover({
    required DesireSnapshot snapshot,
    DesireIntent? sourceIntentOverride,
    String? publicWorkTitle,
    DateTime? now,
  }) async {
    final instant = now ?? DateTime.now();
    if ((await db.getSetting('public_web_discovery_enabled')) == '0') {
      return const PublicWebDiscoveryDecision(state: 'disabled');
    }
    final thoughts = await db.activeThoughts(limit: 24);
    final fatigueAffect =
        await FatigueAffectController(db).snapshot(now: instant);
    final intents = desire.previewCandidates(
      snapshot,
      thoughts,
      now: instant,
      intimacyAllowed: false,
      fatigueAffect: fatigueAffect,
    );
    DesireIntent? sourceIntent = sourceIntentOverride;
    if (sourceIntent == null) {
      for (final intent in intents) {
        if (PublicWebDiscoveryPolicy.eligible(intent)) {
          sourceIntent = intent;
          break;
        }
      }
    }
    if (sourceIntentOverride == null &&
        sourceIntent != null &&
        !PublicWebDiscoveryPolicy.eligible(sourceIntent)) {
      sourceIntent = null;
    }
    if (sourceIntent == null) {
      return const PublicWebDiscoveryDecision(state: 'no_eligible_intent');
    }

    final recentKeys = await db.recentPublicWebInterestKeys();
    var topic = PublicWebDiscoveryPolicy.topicFor(
      intent: sourceIntent,
      now: instant,
      recentInterestKeys: recentKeys,
    );
    final recentMode = await db.getSetting('public_web_last_recent_mode') != '1';
    if (publicWorkTitle != null) {
      if (!RegExp(r'^[\u3400-\u9fffA-Za-z0-9 ·：:・-]{1,48}$').hasMatch(publicWorkTitle)) {
        return const PublicWebDiscoveryDecision(state: 'invalid_work_title');
      }
      topic = PublicWebDiscoveryTopic(query: '《$publicWorkTitle》的作品背景与剧情解读',
          interestKey: 'public_work:$publicWorkTitle', searchMode: 'public_work', domain: 'arts');
    } else if (recentMode) {
      topic = await recentTopic(db, fallback: topic, instant: instant, recentKeys: recentKeys);
    }
    final subjectiveSeed = SubjectiveSearchSeedPolicy.build(
      snapshot: snapshot,
      intent: sourceIntent,
      thoughts: thoughts,
      emotions: await db.activeEmotionEpisodes(now: instant, limit: 4),
      somatic: await db.activeSomaticAggregates(now: instant),
      now: instant,
    );
    final fence = await db.captureBrainWorkFence(settingKeys: const [
      'public_web_discovery_enabled', 'conversation_context_reset_at', 'conversation_context_reset_count',
    ]);
    if (fence == null || fence.expectedSettings['public_web_discovery_enabled'] == '0') {
      return const PublicWebDiscoveryDecision(state: 'blocked');
    }
    Future<bool> current() => db.brainWorkFenceCurrent(fence);
    final providerKey = _providerOverride?.providerKey ?? 'tavily_layered';
    final toolIntent = PublicWebDiscoveryPolicy.toToolIntent(sourceIntent);
    final capability = await availability(
      sourceIntent: sourceIntent,
      now: instant,
    );
    final budgetLimit = capability.budgetLimit;
    var screenInteractive = true;
    var deviceLocked = false;
    try {
      final status = await android.capabilityStatus();
      screenInteractive = status.screenInteractive;
      deviceLocked = status.deviceLocked;
    } catch (_) {
      // Public-web eligibility deliberately does not depend on screen state.
    }

    final requestResult = await coordinator.requestFromDesire(
      intent: toolIntent,
      tool: AutonomousToolKind.publicWeb,
      dedupeMaterial:
          '$providerKey|${topic.interestKey}|${subjectiveSeed.seedHash}|'
          '${PublicWebDiscoveryPolicy.dedupeWindow(instant)}',
      providerAvailable: true,
      screenInteractive: screenInteractive,
      deviceLocked: deviceLocked,
      sensitiveSurface: false,
      budgetLimit: budgetLimit,
      budgetWindow: PublicWebDiscoveryPolicy.budgetWindow,
      now: instant,
    );
    if (!requestResult.decision.allowed || !requestResult.recorded) {
      await db.recordProviderHealthEvent(ProviderHealthEvent(
        lane: 'search',
        context: 'autonomous',
        primaryProvider: ProviderHealth.providerKey(providerKey),
        primaryOutcome: 'not_called',
        finalOutcome: 'gate_blocked',
        latencyBucket: 'under_1s',
        createdAt: instant,
      ));
      await _recordRuntime(
        at: instant,
        outcome: requestResult.recorded
            ? 'gate_${requestResult.decision.reason.key}'
            : 'request_not_recorded',
      );
      return PublicWebDiscoveryDecision(
        state: 'blocked',
        gateReason: requestResult.decision.reason.key,
      );
    }

    final runToken = _uuid.v4();
    final run = await coordinator.claim(
      id: requestResult.request.id,
      runToken: runToken,
      now: instant,
    );
    if (run == null) {
      await _recordRuntime(at: instant, outcome: 'claim_lost');
      return const PublicWebDiscoveryDecision(state: 'claim_lost');
    }

    if (publicWorkTitle == null) await db.setSetting('public_web_last_recent_mode', recentMode ? '1' : '0');
    var planner = _questionPlannerOverride;
    if (planner == null) {
      final first = await secureConfig.readFirstProfile();
      planner = DeepSeekPublicWebQuestionPlanner(
        model: await FirstChannelModel.read(db),
        apiKey: first.apiKey,
        endpoint: first.endpoint,
        client: ai,
      );
    }
    final questionPlan = publicWorkTitle != null
        ? PublicWebQuestionPlan(query: topic.query, mode: 'public_work')
        : await planner.plan(
      topic: topic,
      drive: sourceIntent.drive,
      subjectiveSeed: subjectiveSeed,
    );
    await db.setSetting('public_web_last_query_plan_mode', questionPlan.mode);
    await db.setSetting(
      'public_web_last_subjective_motive',
      subjectiveSeed.motiveKind,
    );
    await db.setSetting(
      'public_web_last_subjective_seed_hash',
      subjectiveSeed.seedHash,
    );

    final provider = _providerOverride ?? await _configuredProvider(
      recentMode: recentMode, current: current);
    final stages = provider is LayeredPublicWebProvider ? provider.stages : <WebStage>[];
    try {
    await requireCurrentSource(current);
    final providerStarted = DateTime.now();
    final result = await provider.discover(
      query: questionPlan.query,
      driveKey: run.driveKey,
      intentAction: run.intentAction,
      interestKey: topic.interestKey,
      now: instant,
    );
    final providerElapsed = DateTime.now().difference(providerStarted);
    await db.recordProviderHealthEvent(ProviderHealth.webSearchEvent(
      result: result,
      context: 'autonomous',
      elapsed: providerElapsed, stages: stages,
    ));
    await db.recordProviderHealthEvent(ProviderHealth.webExtractionEvent(
      result: result,
      context: 'autonomous',
      elapsed: providerElapsed, stages: stages,
    ));
    await _recordCompactionTelemetry(result, instant);
    if (!result.succeeded) {
      final completed = await coordinator.completeWithoutSatisfaction(
        run: run,
        runToken: runToken,
        status: AutonomousActionStatus.failed,
        outcome: AutonomousOutcomeKind.providerFailure,
        now: DateTime.now(),
      );
      if (completed) {
        await _recordRuntime(
          at: instant,
          outcome: 'provider_failure',
          error: result.failureReason,
        );
      }
      return PublicWebDiscoveryDecision(
        state: completed ? 'provider_failure' : 'ownership_lost',
      );
    }
    if (result.candidates.isEmpty) {
      final completed = await coordinator.completeWithoutSatisfaction(
        run: run,
        runToken: runToken,
        status: AutonomousActionStatus.noResult,
        outcome: AutonomousOutcomeKind.noUsefulResult,
        now: DateTime.now(),
      );
      if (completed) {
        await _recordRuntime(at: instant, outcome: 'no_result');
      }
      return PublicWebDiscoveryDecision(
        state: completed ? 'no_result' : 'ownership_lost',
      );
    }

    final pages = await WebFirstCompaction.recover(
      db: db, secure: secureConfig, query: questionPlan.query,
      pages: result.candidates, current: current, stages: stages, client: ai,
    );
    await db.recordProviderHealthEvent(ProviderHealth.webCompactionEvent(
      result: result, context: 'autonomous', elapsed: providerElapsed, stages: stages,
      resultCount: pages.where((p) => p.isVerifiedRead).length,
    ));
    final sql = await db.database;
    final sharedPages = await sql.query('public_web_candidates', columns: ['title'],
      where: "lifecycle_state = 'shared' AND COALESCE(last_viewed_at, discovered_at) >= ?",
      whereArgs: [instant.subtract(const Duration(days: 14)).millisecondsSinceEpoch],
      orderBy: 'COALESCE(last_viewed_at, discovered_at) DESC', limit: 20);
    var appraiser = _appraiserOverride;
    if (appraiser == null) {
      final first = await secureConfig.readFirstProfile();
      appraiser = DeepSeekPublicWebAppraiser(
        model: await FirstChannelModel.read(db),
        apiKey: first.apiKey,
        endpoint: first.endpoint,
        client: ai,
        secure: secureConfig, current: current, stages: stages,
        sharedHeadlines: sharedPages.map((r) => r['title'] as String? ?? '').toList(),
      );
    }
    final appraisalStarted = DateTime.now();
    final seededCandidates = pages
        .map((candidate) => candidate.copyWith(
              motiveKind: subjectiveSeed.motiveKind,
              whyCared: subjectiveSeed.whyNow,
              subjectiveSeedHash: subjectiveSeed.seedHash,
            ))
        .toList(growable: false);
    final appraised = await appraiser.appraise(
      query: questionPlan.query,
      candidates: seededCandidates,
      sourceIntent: sourceIntent,
      socialExcess: (snapshot.drives[DriveKey.social] ?? 0.0) -
          (snapshot.baselines[DriveKey.social] ?? 0.0),
      subjectiveSeed: subjectiveSeed,
    );
    final appraisalCalled = pages.any(
      (candidate) => candidate.isVerifiedRead,
    );
    final appraisalFailed = appraisalCalled && appraised.any(
      (candidate) => candidate.isVerifiedRead && candidate.semanticState == 'pending_appraisal' &&
          WebReadFailure.missingAppraisal(candidate.appraisalReason),
    );
    await requireCurrentSource(current);
    await db.recordProviderHealthEvent(ProviderHealth.withWebStages(ProviderHealthEvent(
      lane: 'appraisal',
      context: 'autonomous',
      primaryProvider: 'deepseek',
      primaryOutcome: !appraisalCalled
          ? 'not_called'
          : appraisalFailed
              ? 'failed'
              : 'success',
      primaryErrorCategory: appraisalFailed ? 'invalid_response' : 'none',
      finalProvider:
          appraisalCalled && !appraisalFailed ? 'deepseek' : 'none',
      finalOutcome: !appraisalCalled
          ? 'not_called'
          : appraisalFailed
              ? 'failed'
              : 'success',
      resultCount: !appraisalCalled
          ? 0
          : appraised
              .where((candidate) =>
                  candidate.appraisalState != PublicWebAppraisalPolicy.discard)
              .length,
      latencyBucket: ProviderHealth.latencyBucket(
        DateTime.now().difference(appraisalStarted),
      ),
      createdAt: instant,
    ), stages, resultCount: appraised.where((page) =>
      page.isVerifiedRead && page.semanticState != 'pending_appraisal').length));
    final kept = appraised
        .where(
          (candidate) =>
              candidate.appraisalState != PublicWebAppraisalPolicy.discard,
        )
        .toList(growable: false);
    await db.setSetting(
      'public_web_last_search_mode',
      topic.searchMode,
    );
    await db.setSetting(
      'public_web_last_appraisal_counts',
      _appraisalCounts(appraised),
    );
    if (kept.isEmpty) {
      final failed = !appraisalCalled && (pages.any(
          (page) => page.readState == 'summary_failed') ||
          result.extractionAttempted && !result.extractionSucceeded);
      final completed = await coordinator.completeWithoutSatisfaction(
        run: run,
        runToken: runToken,
        status: failed ? AutonomousActionStatus.failed : AutonomousActionStatus.noResult,
        outcome: failed ? AutonomousOutcomeKind.providerFailure : AutonomousOutcomeKind.noUsefulResult,
        now: DateTime.now(),
      );
      if (completed) {
        await _recordRuntime(at: instant, outcome: failed ? 'provider_failure' : 'appraised_discard');
      }
      return PublicWebDiscoveryDecision(
        state: !completed ? 'ownership_lost' : failed ? 'provider_failure' : 'appraised_discard',
      );
    }

    final stored = await coordinator.completePublicWebSuccess(
      run: run,
      runToken: runToken,
      candidates: kept,
      suppressInterestEvidence: recentMode || publicWorkTitle != null,
      now: DateTime.now(),
    );
    if (stored > 0) {
      // Reuse the existing semantic appraisal, never equate HTTP success with joy.
      final discovery = kept.where((c) => c.isVerifiedRead &&
        c.semanticState == 'valid' && c.interestScore >= .65).firstOrNull;
      if (discovery != null) {
        try {
          await MoodService(db).external(MoodEvent(id: 'web:${discovery.fingerprint}',
            kind: 'discovery', source: 'web_discovery', at: instant));
        } catch (_) { /* Optional mood must not replay a committed discovery. */ }
      }
      await _recordRuntime(
        at: instant,
        outcome: 'candidate_stored',
        success: true,
      );
      return PublicWebDiscoveryDecision(
        state: 'candidate_stored',
        storedCount: stored,
      );
    }
    // A user generation may have started while HTTP was in flight. The
    // success transaction then refuses the result; close the still-owned run
    // without satisfying Desire so it cannot remain permanently `running`.
    final cancelled = await coordinator.completeWithoutSatisfaction(
      run: run,
      runToken: runToken,
      status: AutonomousActionStatus.cancelled,
      outcome: AutonomousOutcomeKind.cancelled,
      now: DateTime.now(),
    );
    if (cancelled) {
      await _recordRuntime(at: instant, outcome: 'cancelled_before_commit');
      return const PublicWebDiscoveryDecision(
        state: 'cancelled_before_commit',
      );
    }
    await _recordRuntime(at: instant, outcome: 'duplicate_or_ownership_lost');
    return const PublicWebDiscoveryDecision(
      state: 'duplicate_or_ownership_lost',
    );
    } on GenerationSuspendedByRuntimeGateException {
      final stopped = await coordinator.completeWithoutSatisfaction(
        run: run, runToken: runToken, status: AutonomousActionStatus.cancelled,
        outcome: AutonomousOutcomeKind.cancelled, now: DateTime.now());
      return PublicWebDiscoveryDecision(state: stopped ? 'cancelled_before_commit' : 'ownership_lost');
    } finally {
      if (_providerOverride == null && provider is LayeredPublicWebProvider) provider.close();
      if (await current()) await WebTrace.record(db, stages, context: 'autonomous');
    }
  }

  String _appraisalCounts(List<PublicWebCandidateDraft> candidates) {
    final counts = <String, int>{};
    for (final candidate in candidates) {
      counts[candidate.appraisalState] =
          (counts[candidate.appraisalState] ?? 0) + 1;
    }
    final keys = counts.keys.toList()..sort();
    return keys.map((key) => '$key:${counts[key]}').join(',');
  }

  Future<PublicWebProvider> _configuredProvider({
    bool recentMode = false, required Future<bool> Function() current,
  }) async {
    final agnesEnabled =
        (await db.getSetting('agnes_web_compaction_enabled')) != '0';
    final agnes = agnesEnabled ? await secureConfig.readAgnesProfile() : null;
    return LayeredPublicWebProvider(
      recovery: WebTrace.recovery(db, secureConfig, allowed: current),
      recentMode: recentMode,
      tavilyApiKey: await secureConfig.readTavilyApiKey() ?? '',
      agnesApiKey: agnes?.apiKey ?? '',
      agnesEndpoint: agnes?.endpoint ?? '',
      agnesModel: agnes?.model ?? '',
      agnesEnabled: agnesEnabled,
      extraSources: await db.getSetting('public_web_extra_sources') ?? '',
    );
  }

  Future<void> _recordCompactionTelemetry(
    PublicWebProviderResult result,
    DateTime at,
  ) async {
    if (!result.compactionAttempted || !await db.brainWorkAllowed()) return;
    await db.setSetting(
      'agnes_compaction_last_attempt_at',
      at.millisecondsSinceEpoch.toString(),
    );
    await db.setSetting(
      'agnes_compaction_last_outcome',
      result.compactionSucceeded ? 'success' : 'failed',
    );
    await db.setSetting(
      'agnes_compaction_last_input_count',
      '${result.compactionInputCount}',
    );
    await db.setSetting(
      'agnes_compaction_last_output_count',
      '${result.compactionOutputCount}',
    );
    await db.setSetting(
      'agnes_compaction_last_error',
      result.compactionFailureReason,
    );
    if (result.compactionSucceeded) {
      await db.setSetting(
        'agnes_compaction_last_success_at',
        at.millisecondsSinceEpoch.toString(),
      );
    }
  }

  Future<void> _recordRuntime({
    required DateTime at,
    required String outcome,
    String error = '',
    bool success = false,
  }) async {
    if (!await db.brainWorkAllowed()) return;
    await db.setSetting(
      'last_public_web_discovery_at',
      at.millisecondsSinceEpoch.toString(),
    );
    await db.setSetting('last_public_web_discovery_outcome', outcome);
    await db.setSetting('last_public_web_discovery_error', error);
    if (success) {
      await db.setSetting(
        'last_public_web_discovery_success_at',
        at.millisecondsSinceEpoch.toString(),
      );
    }
  }
}
