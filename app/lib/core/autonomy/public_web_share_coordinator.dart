import '../ai/first_channel_model.dart';
import '../diagnostics/web_trace.dart';
import 'public_web_first_channel.dart';
import 'web_read_failure.dart';
import '../ai/deepseek_client.dart';
import '../database/app_database.dart';
import '../database/brain_work_fence.dart';
import '../diagnostics/provider_health.dart';
import '../desire/desire_engine.dart';
import '../models/desire_state.dart';
import '../models/public_web_candidate.dart';
import '../models/thought.dart';
import '../storage/secure_config.dart';
import 'layered_public_web_provider.dart';
import 'public_web_appraisal_policy.dart';
import 'public_web_deepseek_appraiser.dart';
import 'public_web_share_policy.dart';
import 'public_web_share_contract.dart';
import 'public_web_read_service.dart';

class PublicWebShareStageResult {
  const PublicWebShareStageResult({
    required this.state,
    this.candidateId,
    this.thoughtId,
    this.candidateSource = 'none',
  });

  final String state;
  final String? candidateId;
  final String? thoughtId;
  final String candidateSource;

  bool get ready =>
      state == PublicWebSharePolicy.readyLifecycle &&
      candidateId != null &&
      thoughtId != null;
}

/// Bridges one untrusted web candidate into the existing Thought/Desire path.
///
/// It never sends a message. ProactiveEngine remains the only outbound writer
/// and must still pass its ordinary rhythm, device, Grounding and frequency
/// gates before the persona may share or return WAIT.
class PublicWebShareCoordinator {
  PublicWebShareCoordinator({
    required this.db,
    required this.desire,
    SecureConfig? secureConfig,
    this.refreshBeforeShare = false,
    this.ai,
    this.reader,
  }) : secureConfig = secureConfig ?? SecureConfig.instance;

  final AppDatabase db;
  final DesireEngine desire;
  final SecureConfig secureConfig;
  final bool refreshBeforeShare;
  final DeepSeekClient? ai;
  final WebCandidateReader? reader;

  Future<PublicWebShareStageResult> stageNextCandidate({
    DateTime? now,
    BrainWorkFence? workFence,
  }) async {
    final instant = now ?? DateTime.now();
    // Diagnostics may enter without the proactive lease; they still retain one
    // original reset/brain capability for the entire asynchronous stage.
    final fence = workFence ?? await db.captureBrainWorkFence(settingKeys: const [
      'conversation_context_reset_at', 'conversation_context_reset_count',
    ]);
    if (fence == null) return const PublicWebShareStageResult(state: 'ownership_lost');
    final claimed = await db.claimNextPublicWebCandidateForSharing(
      now: instant, workFence: fence);
    if (claimed == null) return const PublicWebShareStageResult(state: 'none');
    try {
      if (refreshBeforeShare && !await _refreshClaimedCandidate(claimed, instant)) {
        // The refresh can have declined the owned candidate, or lost ownership.
        // Releasing only this token cannot undo another worker's progress.
        final rows=await (await db.database).query('public_web_candidates',columns:['lifecycle_state','share_last_error','share_retry_at'],where:'id=?',whereArgs:[claimed.id],limit:1);
        var state='refresh_declined';
        if(rows.isNotEmpty && (rows.single['share_last_error'] as String).isNotEmpty) {
          state=rows.single['lifecycle_state']=='unread'?'refresh_retry_scheduled':'refresh_failed';
        }
        await db.abortPublicWebShareStage(claimed, outcome:state);
        return PublicWebShareStageResult(state:state,candidateId:claimed.id);
      }
      final thought = await db.finishPublicWebShareStage(claimed);
      return PublicWebShareStageResult(
        state: thought == null ? 'ownership_lost' : PublicWebSharePolicy.readyLifecycle,
        candidateId: claimed.id, thoughtId: thought?.id);
    } catch (_) {
      await db.abortPublicWebShareStage(claimed, outcome: 'stage_error');
      return PublicWebShareStageResult(state: 'stage_error', candidateId: claimed.id);
    }
  }

  Future<bool> _refreshClaimedCandidate(
    PublicWebShareStageLease claimed,
    DateTime instant,
  ) async {
    final original = await db.publicWebCandidateForRefresh(claimed.id);
    if (original == null) return false;
    if (reader != null) {
      final refreshed = await reader!(original,
        original.searchQuery.isEmpty ? original.title : original.searchQuery, null);
      final eligible = refreshed.isVerifiedRead && refreshed.semanticState == 'valid' &&
          refreshed.shareScore >= 0.68 &&
          refreshed.appraisalState == PublicWebAppraisalPolicy.shareCandidate;
      return await db.completePublicWebShareRefresh(claimed,
        refreshed: refreshed, eligible: eligible) && eligible;
    }
    final healthEvents = <ProviderHealthEvent>[];
    Future<bool> authorized() async =>
        (await db.getSetting('public_web_discovery_enabled')) != '0' &&
        await (await db.database).transaction((txn) =>
            claimed.matches(txn, checkOriginalMaterial: true));
    if (!await authorized()) return false;
    final enabled = (await db.getSetting('agnes_web_compaction_enabled')) != '0';
    final agnes = enabled ? await secureConfig.readAgnesProfile() : null;
    final provider = LayeredPublicWebProvider(
      recovery: WebTrace.recovery(db, secureConfig, allowed: authorized),
      tavilyApiKey: await secureConfig.readTavilyApiKey() ?? '',
      agnesApiKey: agnes?.apiKey ?? '',
      agnesEndpoint: agnes?.endpoint ?? '',
      agnesModel: agnes?.model ?? '',
      agnesEnabled: enabled,
      extraSources: await db.getSetting('public_web_extra_sources') ?? '',
    );
    final query = original.searchQuery.isEmpty ? original.title : original.searchQuery;
    final rereadStarted = DateTime.now();
    final PublicWebCandidateDraft primary;
    try {
      primary = await provider.rereadCandidate(
        candidate: original,
        query: query,
        now: instant,
      );
    } finally {
      provider.close();
    }
    final reread = (await WebFirstCompaction.recover(
      db: db, secure: secureConfig, query: query, pages: [primary],
      current: authorized, stages: provider.stages, client: ai,
    )).single;
    final rereadElapsed = DateTime.now().difference(rereadStarted);
    final extracted = reread.readState == 'extracted' ||
        reread.readState == 'summary_failed' ||
        reread.readState == 'verified';
    healthEvents.add(ProviderHealth.withWebStages(ProviderHealthEvent(
      lane: 'extraction',
      context: 'share_refresh',
      primaryProvider: 'tavily',
      primaryOutcome: extracted ? 'success' : 'no_result',
      primaryErrorCategory:
          extracted ? 'none' : ProviderHealth.errorCategory(reread.appraisalReason),
      finalProvider: extracted ? 'tavily' : 'none',
      finalOutcome: extracted ? 'success' : 'no_result',
      resultCount: extracted ? 1 : 0,
      latencyBucket: ProviderHealth.latencyBucket(rereadElapsed),
      createdAt: instant,
    ), provider.stages));
    final compacted = primary.isVerifiedRead;
    final compactionNotConfigured =
        primary.appraisalReason == 'agnes_not_configured';
    healthEvents.add(ProviderHealth.withWebStages(ProviderHealthEvent(
      lane: 'compaction',
      context: 'share_refresh',
      primaryProvider: 'agnes',
      primaryOutcome: compacted
          ? 'success'
          : compactionNotConfigured
              ? 'not_configured'
              : extracted
                  ? 'failed'
                  : 'not_called',
      primaryErrorCategory: compacted
          ? 'none'
          : ProviderHealth.errorCategory(primary.appraisalReason),
      finalProvider: compacted ? 'agnes' : 'none',
      finalOutcome: compacted
          ? 'success'
          : compactionNotConfigured
              ? 'not_configured'
              : extracted
                  ? 'failed'
                  : 'not_called',
      resultCount: reread.isVerifiedRead ? 1 : 0,
      latencyBucket: ProviderHealth.latencyBucket(rereadElapsed),
      createdAt: instant,
    ), provider.stages));
    final drive = DriveKey.values.firstWhere(
      (item) => item.name == original.driveKey,
      orElse: () => DriveKey.curiosity,
    );
    final first = await secureConfig.readFirstProfile();
    final appraiser = DeepSeekPublicWebAppraiser(
      model: await FirstChannelModel.read(db),
      apiKey: first.apiKey,
      endpoint: first.endpoint,
      client: ai, secure: secureConfig, current: authorized, stages: provider.stages,
    );
    final appraisalStarted = DateTime.now();
    final appraised = await appraiser.appraise(
      query: query,
      candidates: <PublicWebCandidateDraft>[reread],
      sourceIntent: DesireIntent(
        drive: drive,
        score: 1,
        reason: 'share_time_source_refresh',
        wantAction: 'wildcard_share',
        reasonSource: 'public_web_candidate',
      ),
      socialExcess: 0.2,
    );
    final current = appraised.single;
    final appraisalCalled = reread.isVerifiedRead;
    final appraisalFailed = appraisalCalled && current.semanticState == 'pending_appraisal' &&
        WebReadFailure.missingAppraisal(current.appraisalReason);
    if (!await authorized()) return false;
    await WebTrace.record(db, provider.stages, context: 'share_refresh');
    healthEvents.add(ProviderHealth.withWebStages(ProviderHealthEvent(
      lane: 'appraisal',
      context: 'share_refresh',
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
      resultCount: appraisalCalled && !appraisalFailed ? 1 : 0,
      latencyBucket: ProviderHealth.latencyBucket(
        DateTime.now().difference(appraisalStarted),
      ),
      createdAt: instant,
    ), provider.stages));
    final eligible = current.isVerifiedRead &&
        current.semanticState == 'valid' &&
        current.shareScore >= 0.68 &&
        current.appraisalState == PublicWebAppraisalPolicy.shareCandidate;
    return db.completePublicWebShareRefresh(
      claimed,
      refreshed: current,
      eligible: eligible,
      providerHealthEvents: healthEvents,
    ).then((owned) => owned && eligible);
  }

  Future<PublicWebShareStageResult> _readyStage(
    PublicWebShareCandidate candidate, {
    required String candidateSource,
  }) async {
    final thought = await db.thoughtBySource(
      PublicWebSharePolicy.source(candidate.id),
    );
    if (thought == null || !PublicWebSharePolicy.isCandidateThought(thought)) {
      return PublicWebShareStageResult(
        state: 'stale_ready',
        candidateId: candidate.id,
        candidateSource: candidateSource,
      );
    }
    return PublicWebShareStageResult(
      state: PublicWebSharePolicy.readyLifecycle,
      candidateId: candidate.id,
      thoughtId: thought.id,
      candidateSource: candidateSource,
    );
  }

  Future<PublicWebShareStageResult> seedDiagnosticCandidate({
    DateTime? now,
  }) async {
    final instant = now ?? DateTime.now();
    // A repeated tap must not leave synthetic candidates or orphan Thoughts.
    // Real ready candidates are preserved and tested before a fixture is made.
    await db.clearDiagnosticPublicWebShareFixture();
    final existing = await db.activeReadyPublicWebShareCandidate(now: instant);
    if (existing != null) {
      return _readyStage(
        existing,
        candidateSource: PublicWebShareTestPolicy.existingReadySource,
      );
    }

    await db.seedDiagnosticPublicWebShareCandidate(now: instant);
    final staged = await stageNextCandidate(now: instant);
    if (staged.ready) {
      return PublicWebShareStageResult(
        state: staged.state,
        candidateId: staged.candidateId,
        thoughtId: staged.thoughtId,
        candidateSource: PublicWebShareTestPolicy.diagnosticSeededSource,
      );
    }

    // A background heartbeat may win the tiny no-ready -> fixture claim race.
    // Reuse that real winner and remove the unclaimed synthetic fixture.
    final raced = await db.activeReadyPublicWebShareCandidate(now: instant);
    if (raced != null) {
      await db.clearDiagnosticPublicWebShareFixture();
      return _readyStage(
        raced,
        candidateSource: PublicWebShareTestPolicy.existingReadySource,
      );
    }
    return PublicWebShareStageResult(
      state: staged.state,
      candidateId: staged.candidateId,
      thoughtId: staged.thoughtId,
      candidateSource: PublicWebShareTestPolicy.diagnosticSeededSource,
    );
  }

  String? candidateIdForThought(CompanionThought? thought) =>
      PublicWebSharePolicy.isCandidateThought(thought)
          ? PublicWebSharePolicy.candidateIdFromTopic(thought!.topicKey)
          : null;

  Future<bool> markDeclined(ExpectedPublicWebShare expected, {
    required BrainWorkFence workFence, DateTime? now,
  }) => db.declinePublicWebShareIfCurrent(expected, workFence: workFence, now: now);
}
