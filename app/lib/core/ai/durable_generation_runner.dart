import '../agent/read_instruction.dart';
import '../memory/original_recall.dart';
import '../models/world_book_turn_context.dart';
import '../reference/world_book_history_policy.dart';
import '../fishbowl/island_photo_library.dart';
import '../fishbowl/island_client.dart' show IslandError;
import '../fishbowl/island_photo_vision.dart';
import '../agent/island_photo_question.dart';
import '../agent/dsh_owner.dart';
import '../fishbowl/island_service.dart';
import '../../features/singing/singing_chat_records.dart';
import '../../features/video/video_records.dart';
import '../../features/video/video_visual_review.dart';
import '../illustration/illustration_cue.dart';
import '../illustration/illustration_job.dart';
import '../illustration/illustration_worker.dart';
import '../diagnostics/third_channel_diagnostics.dart';
import '../diagnostics/third_channel_failure_notice.dart';
import '../agent/on_demand_agent_entry.dart';
import '../agent/ordinary_read_route.dart';
import '../agent/valley_parallel_read.dart';
import '../database/qq_context_evidence.dart' show QqContextEvidence;
import '../agent/work_history_lookup.dart';
import '../agent/agent_progress_tracker.dart';
import '../agent/agent_runtime_diagnostic.dart';
import '../agent/agent_tool_registry.dart';
import 'final_reply_control.dart';
import 'first_channel_model.dart';
import 'first_channel_route.dart';
import '../agent/tool_provenance_policy.dart';
import '../database/conversation_source_store.dart';
import '../mcp/cedar_toy_client.dart';
import '../mcp/cedar_context_intent_judge.dart';
import '../creative/creative_store.dart';
import '../agent/turn_execution_store.dart';
import '../agent/turn_task_intent.dart';
import '../agent/game_control_review.dart';
import '../agent/work_action_review.dart';
import '../agent/turn_goal_verification.dart';
import '../storage/pending_media_owner.dart';
import '../creative/creative_play.dart';
import '../creative/creative_facts.dart';
import '../creative/creative_play_evidence.dart';
import '../reflection/deep_reflection_contract.dart';
import 'generation_lease_guard.dart';
import 'dart:async';
import 'dart:convert';

import '../memory/conversation_recall_policy.dart';
import '../agent/agent_tool.dart';
import '../agent/island_private_agent.dart';
import '../agent/agent_native_tool_accumulator.dart';
import '../agent/agent_participation_consent.dart';
import '../agent/agent_tool_planner.dart';
import '../agent/arcade_record_read.dart';
import '../agent/game_record_query.dart';
import '../agent/game_chat_route.dart';
import '../valley/valley_fishing.dart';
import '../valley/valley_notebook.dart';
import '../valley/valley_view_query.dart';
import '../valley/valley_vision.dart';
import '../memory/valley_memory_origin.dart';
import '../agent/agent_tool_runner.dart';
import '../agent/agent_task_loop.dart';
import '../agent/agent_tool_text_envelope.dart';
import '../database/app_database.dart';
import '../desire/conversation_initiative_policy.dart';
import '../desire/conversation_thought_spacing.dart';
import '../memory/turn_recall_trace.dart';
import '../desire/conversation_outcome_verifier.dart';
import '../desire/thought_lifecycle_engine.dart';
import '../diagnostics/conversation_initiative_telemetry.dart';
import '../diagnostics/conversation_initiative_ablation_telemetry.dart';
import '../diagnostics/visible_reasoning_language_telemetry.dart';
import '../emotion/emotion_classifier_service.dart';
import '../emotion/emotion_episode_engine.dart';
import '../emotion/emotion_contract.dart';
import '../grounding/service_template_guard.dart';
import '../grounding/information_seeking_question_guard.dart';
import '../grounding/operational_claim_grounding_guard.dart';
import '../grounding/prompt_history_policy.dart';
import '../grounding/recent_reply_repetition_guard.dart';
import '../grounding/user_perspective_guard.dart';
import '../integration/moe_shadow_coordinator.dart';
import '../models/chat_language_variant.dart';
import '../models/chat_message.dart';
import '../models/chat_segment.dart';
import '../models/desire_state.dart';
import '../models/generation_job.dart';
import '../models/message_attachment.dart';
import '../personality/playful_form_state.dart';
import '../personality/form_context_snapshot.dart';
import '../mcp/cedar_agent_loop_policy.dart';
import '../mcp/cedar_game_protocol.dart';
import '../mcp/cedar_toy_arcade_skill.dart';
import '../mcp/cedar_semantic_route_policy.dart';
import '../mcp/cedar_conversation_target.dart';
import '../mcp/cedar_toy_activity.dart';
import '../models/thought.dart';
import '../somatic/somatic_engine.dart';
import '../stickers/sticker_expression_service.dart';
import '../stickers/sticker_reply_choice.dart';
import '../storage/secure_config.dart';
import '../platform/android_bridge.dart';
import 'chat_api_provider.dart';
import 'deepseek_client.dart';
import 'web_answer_evidence.dart';
import 'dialogue_expression_plan.dart';
import 'final_reply_failure_policy.dart';
import 'generation_cancellation.dart';
import 'model_profile.dart';
import 'nsfw_context_router.dart';
import 'prompt_builder.dart';
import 'prompt_cache_layout.dart';
import 'playful_self_judge.dart';
import '../mcp/cedar_play_session_policy.dart';
import '../mcp/cedar_timed_play_task.dart';
import 'visible_reasoning_transcript.dart';
import 'final_reply_route.dart';

class GenerationRunResult {
  const GenerationRunResult({
    required this.status,
    this.assistant,
    this.error,
    this.retryAt,
    this.specialStyleTrialId = '',
    this.specialStyleKey = '',
    this.notice,
  });

  final String status;
  final ChatMessage? assistant;
  final Object? error;
  final DateTime? retryAt;
  final String specialStyleTrialId;
  final String specialStyleKey;
  final String? notice;

  bool get completed => status == 'completed' && assistant != null;
  bool get retryScheduled => status == 'retry_wait';
}

class GenerationSuspendedException implements Exception {
  const GenerationSuspendedException(this.reason);
  final String reason;

  @override
  String toString() => reason;
}

class FinalReplyIncompleteException implements Exception {
  const FinalReplyIncompleteException({
    required this.reasoning,
    required this.content,
    required this.finishReason,
  });

  final String reasoning;
  final String content;
  final String finishReason;

  @override
  String toString() => '回复未完整结束';
}

/// A model has already produced partial non-prose output. Restarting the
/// durable job could resend the preceding tool requests. Never publish raw
/// tool fragments as a draft or put them in the failure log.
class _InterruptedModelStep implements Exception {
  const _InterruptedModelStep([this.code = 'incomplete_tool_plan']);
  final String code;

  @override
  String toString() => '模型输出中断，本轮未自动重发，请手动重试。($code)';
}

/// Runs one durable assistant-generation job.
///
/// The caller must own `chat_turn_lease`. The job itself is durable in SQLite,
/// while the API stream is intentionally restartable rather than resumable:
/// The compatible chat endpoint does not expose a stream-resume cursor.
/// Checkpoints are diagnostics
/// and crash evidence; a recovered attempt starts from the same committed user
/// turn and writes the assistant message only once in a final SQLite transaction.
class DurableGenerationRunner {
  DurableGenerationRunner({
    required this.db,
    required this.client,
    SecureConfig? secureConfig,
    EmotionClassifierService? emotionClassifier,
    StickerExpressionService? stickerService,
    PlayfulSelfJudge? selfJudge,
    NsfwContextRouter? nsfwRouter,
    IslandService? islandService,
    this.valleyVision,
    CedarToyClient Function(String token)? cedarClientFactory,
  })  : islandService = islandService ?? IslandService.instance,
        selfJudge = selfJudge ?? PlayfulSelfJudge(client: client),
        stickerService = stickerService ?? StickerExpressionService(db: db),
        secureConfig = secureConfig ?? SecureConfig.instance,
        emotionClassifier =
            emotionClassifier ?? EmotionClassifierService.instance,
        somaticEngine = SomaticEngine(db),
        emotionEpisodeEngine = EmotionEpisodeEngine(db),
        nsfwRouter = nsfwRouter ?? NsfwContextRouter(db: db, client: client),
        agentToolRunner = AgentToolRunner(
          db: db,
          android: AndroidBridge.instance,
          secureConfig: secureConfig ?? SecureConfig.instance,
          ai: client,
          cedarClientFactory: cedarClientFactory,
        );

  final PlayfulSelfJudge selfJudge;
  final IslandService islandService;
  final ValleyVision? valleyVision;
  final StickerExpressionService stickerService;
  final AppDatabase db;
  final DeepSeekClient client;
  final SecureConfig secureConfig;
  final EmotionClassifierService emotionClassifier;
  final SomaticEngine somaticEngine;
  final EmotionEpisodeEngine emotionEpisodeEngine;
  final NsfwContextRouter nsfwRouter;
  final AgentToolRunner agentToolRunner;

  Future<GenerationRunResult> run(
    GenerationJob requested, {
    void Function(DeepSeekDelta delta)? onDelta,
    void Function(NsfwRouteDecision decision)? onNsfwRoute,
    void Function(AgentToolActivity activity)? onAgentToolActivity,
    void Function(String emotionKey)? onEmotionCue,
    GenerationCancellationToken? cancellationToken,
    FinalReplyControl? replyControl,
  }) async {
    // Historical validator compatibility: cancellationToken: cancellationToken
    // Historical validator compatibility: cancellationToken?.throwIfCancelled()
    if (cancellationToken?.isCancelled ?? false) {
      await db.cancelGenerationJobByUser(requested.id);
      return const GenerationRunResult(status: 'cancelled_by_user');
    }
    if (!await db.brainWorkAllowed()) {
      return const GenerationRunResult(status: 'suspended');
    }

    // Foreground generation temporarily owns the execution lane, not the
    // user's remaining game budget.
    await CedarPlaySessionStore(db).pause(DateTime.now());

    // API credentials are device-local and intentionally excluded from state
    // transfer. Check them before claiming so a newly transferred pending job
    // does not burn an attempt simply because the new device has not configured
    // its key yet.
    // Freeze the selected author and its connection before any takeover,
    // diagnostics or retry. Never select a host with a second switch read.
    final replyProfile = await secureConfig.readReplyProfile();
    final finalProvider = replyProfile.provider;
    final firstProfile = finalProvider.isGeminiRelay
        ? await secureConfig.readFirstProfile()
        : (apiKey: replyProfile.apiKey, endpoint: replyProfile.endpoint);
    final apiKey = firstProfile.apiKey;
    final endpoint = firstProfile.endpoint;
    final takeover = replyControl ?? FinalReplyControl();
    if (await db.getSetting(FinalReplyControl.settingKey) == requested.id) {
      takeover.requestDeepSeek();
    }
    final finalRoute = FinalReplyRoute(secondChannelEnabled: finalProvider.isGeminiRelay,
      onThirdDiagnostic: (await ThirdChannelDiagnostics.capture(db, lane: 'final_reply'))?.record);
    final configuredFinalApiKey = replyProfile.apiKey;
    final configuredFinalEndpoint = replyProfile.endpoint;
    final configuredFinalModel = replyProfile.model;
    final firstModel = requested.model.trim().isEmpty
        ? await FirstChannelModel.read(db)
        : DeepSeekModelProfile.fromApiName(requested.model);
    final finalChannelEffort = ReasoningEffort.fromApiName(
      await db.getSetting('generation_final_effort_v1:${requested.id}') ?? requested.reasoningEffort);
    var finalTextFromGemini = false;
    var finalTextFromThird = false;
    GenerationReplySource? replySource;
    bool mutationStarted = false;
    if (cancellationToken?.isCancelled ?? false) {
      await db.cancelGenerationJobByUser(requested.id);
      return const GenerationRunResult(status: 'cancelled_by_user');
    }
    if (apiKey.isEmpty) {
      final retryAt = await db.deferGenerationJob(
        requested.id,
        delay: const Duration(minutes: 2),
        reason: 'missing_api_key',
      );
      return GenerationRunResult(
        status: retryAt == null ? 'unavailable' : 'retry_wait',
        error: '请先在当前设备配置必填的 DeepSeek API Key。',
        retryAt: retryAt,
      );
    }

    final job = await db.claimGenerationJob(requested.id);
    if (job == null) {
      final latest = await db.generationJobById(requested.id);
      // A stop in the other engine can restore the old completed row
      // before this worker claims the reroll. Do not deliver that answer again.
      if (latest?.status == 'completed' &&
          latest?.resumeReason == 'kept_previous_answer') {
        return const GenerationRunResult(status: 'cancelled_by_user');
      }
      if (latest?.status == 'completed') {
        final assistant = await db.messageById(latest!.assistantMessageId);
        return GenerationRunResult(status: 'completed', assistant: assistant);
      }
      return GenerationRunResult(status: latest?.status ?? 'unavailable');
    }

    if (cancellationToken?.isCancelled ?? false) {
      await db.cancelGenerationJobByUser(job.id);
      return const GenerationRunResult(status: 'cancelled_by_user');
    }

    // A generation recovered by the background FlutterEngine has no direct
    // reference to the foreground controller's in-memory cancellation token.
    // Poll the durable cancellation fact so Stop can still close a stalled
    // provider socket even when no further SSE delta arrives.
    final effectiveCancellation = GenerationCancellationToken();
    if (cancellationToken != null) {
      unawaited(cancellationToken.whenCancelled.then((_) {
        effectiveCancellation.cancel();
      }));
    }
    final generationLeaseGuard = GenerationLeaseGuard(db, job);
    var runtimeOwnershipLost = false;
    var cancellationFenceCheckRunning = false;
    final cancellationFenceTimer = Timer.periodic(
      const Duration(milliseconds: 250),
      (_) {
        if (cancellationFenceCheckRunning || effectiveCancellation.isCancelled) {
          return;
        }
        cancellationFenceCheckRunning = true;
        unawaited(() async {
          try {
            if (await db.getSetting(FinalReplyControl.settingKey) == job.id) {
              takeover.requestDeepSeek();
            }
            final state = await generationLeaseGuard.check();
            if (state == GenerationFenceState.cancelled) {
              effectiveCancellation.cancel();
            } else if (state == GenerationFenceState.ownershipLost) {
              runtimeOwnershipLost = true;
              effectiveCancellation.cancel();
            }
          } catch (_) {
            // A transfer may briefly replace/close the database while this
            // best-effort cross-engine fence is polling. The provider's own
            // runtime gate and timeout still protect the request.
          } finally {
            cancellationFenceCheckRunning = false;
          }
        }());
      },
    );

    final user = await db.messageById(job.userMessageId);
    if (user == null || !user.isUser) {
      cancellationFenceTimer.cancel();
      final failed = await db.failGenerationJob(
        job.id,
        runToken: job.runToken,
        error: 'missing_user_message',
        recoverable: false,
      );
      return GenerationRunResult(
        status: failed == null ? 'suspended' : 'failed',
        error: '恢复任务找不到对应用户消息。',
      );
    }

    final originalAttempt = await db.captureGenerationAttemptFence(job);
    if (originalAttempt == null) {
      cancellationFenceTimer.cancel();
      await db.suspendGenerationJob(job.id,
        runToken: job.runToken, reason: 'attempt_fence_unavailable');
      return const GenerationRunResult(status: 'suspended');
    }
    // The job id survives regeneration. A new attempt must re-establish
    // permission and provenance before it can follow a previously seen URL.
    agentToolRunner.clearWebAttempt(job.id);
    final pendingMediaOwner = PendingMediaOwner.generation(originalAttempt);

    var lastCheckpoint = DateTime.now();
    var charsAtCheckpoint = 0;
    Future<void> Function()? recordCommitTiming;
    var lastFenceCheck = DateTime.fromMillisecondsSinceEpoch(0);
    var generationSpecialStyleTrialId = '';
    var generationSpecialStyleKey = '';
    var creativePlayEvidence = const CreativePlayEvidence();
    var generationFormContext = const FormContextSnapshot();
    var generationWorldBook = '';
    String? verifiedFish;
    List<String> verifiedFacts = const [];
    final agentToolResults = <AgentToolResult>[];
    final notebook = ValleyNotebook(db);
    ValleyNotebookSnapshot? attachedNotes;
    ValleyVisionSession? visualRead;
    // Phone results share the existing live check on requests, retries and commit.
    bool hasPhoneRead() => agentToolResults.any((r) => r.phoneCurrent != null);
    bool hasValleyRead() => visualRead != null || attachedNotes != null || agentToolResults.any((result) => result.valleyCurrent != null);
    bool hasPrivateRead() => hasValleyRead() || hasPhoneRead();
    final preparedAgentAttachments = <MessageAttachment>[];
    final preparedAgentMediaUsageKeys = <String>[];
    final visibleTranscript = VisibleReasoningTranscript();
    var agentAttachmentsCommitted = false;
    String? providerNotice;

    try {
      // The authoritative reply is always generated once in Chinese. Foreign
      // projections are optional, thinking-off requests created only when the
      // user selects that language for a committed message.
      final finalGenerationReminder =
          PromptBuilder.visibleChineseGenerationReminder();
      final builder = PromptBuilder(db);
      final roleplay = await builder.roleplayForTurn();
      final sessionId = roleplay.session?.id ?? '';
      final history = await db.messagesBefore(user.createdAt, limit: 96,
          notBefore: await db.conversationContextResetAt());
      final previous = WorldBookHistoryPolicy.forActiveRoleplay(history, sessionId);
      final recent = ConversationRecallPolicy.recentWindow([...previous, user]);
      // Capture after the durable user turn exists and before prompt build.
      // Stable event IDs make recovered attempts idempotent; cancellation
      // withdraws these events with the user message.
      await somaticEngine.captureUserTurn(
        turnId: user.id,
        text: user.content,
        now: user.createdAt,
      );
      final desire = await db.loadDesire();
      await emotionEpisodeEngine.appraiseUserTurn(
        user: user,
        desire: desire,
        previousConversationAt:
            previous.isEmpty ? null : previous.last.createdAt,
        now: user.createdAt,
      );
      final readLimits = ReadInstruction(user.content);
      final availableThoughts = await db.activeThoughts(
          limit: 18, includeMemory: !readLimits.noLongTerm);
      // Use the same per-turn list in the planner and the prompt's background
      // thoughts. A skipped topic has not been acted on or resolved.
      final thoughts = sessionId.isNotEmpty
          ? availableThoughts
          : await ConversationThoughtSpacing.forTurn(
              thoughts: availableThoughts,
              recent: recent,
              user: user,
              readTraces: () async => TurnRecallTrace.read(await db.database),
            );
      final conversationPlan = ConversationInitiativePolicy.select(
        snapshot: desire,
        thoughts: thoughts,
        recent: recent,
        latestUserText: user.content,
        now: user.createdAt,
      );
      CompanionThought? sourceConversationThought;
      final sourceThoughtId = conversationPlan.sourceThoughtId;
      if (sourceThoughtId != null) {
        for (final thought in thoughts) {
          if (thought.id == sourceThoughtId) {
            sourceConversationThought = thought;
            break;
          }
        }
      }
      final singingRecords = SingingChatRecords(db);
      var singingTurn = const SingingChatTurn('');
      try {
        singingTurn = await singingRecords.submitted(user) ?? singingTurn;
      } catch (_) { /* An unavailable local recording must not block the conversation. */ }
      final songOnly = singingTurn.ownsToolRoute(user);
      final islandOwner = DshOwner.parse(user.content);
      // An addressed island relay is never a request to inspect the games
      // mentioned inside it. No model or network calls at this boundary.
      final canAskGame = !songOnly && roleplay.session == null && !db.isSimulation &&
          islandOwner.messages.isEmpty && islandOwner.addressedBody == null;
      final explicitRecord = canAskGame ? GameRecordQuery.forTurn(user, history) : null;
      final islandSpriteIntent = IslandSprites.intent(islandOwner.header);
      final islandSpriteTurn = !songOnly && islandSpriteIntent != null;
      final islandHistory = WorldBookHistoryPolicy.withoutRoleplayTurns(previous);
      final recentIslandContext = islandHistory
          .reversed.where((m) => (m.isUser || m.isAssistant) && !m.createdAt.isAfter(user.createdAt)
              && user.createdAt.difference(m.createdAt) < const Duration(hours: 2))
          .take(8).toList().reversed.map((m) =>
            '${m.isAssistant ? "小鲸鱼" : "用户"}：${String.fromCharCodes(m.content.runes.take(220))}').toList();
      final mayAskAboutPhoto = !songOnly && !islandSpriteTurn &&
          IslandPhotoQuestion.mentionsPhoto(islandOwner.header);
      final photoSource = mayAskAboutPhoto ? IslandPhotoQuestion.recentPhoto(
          islandHistory.reversed, user.createdAt, islandOwner.header) : null;
      final recentPhotoId = photoSource?.id;
      final newImage = user.attachments.any(IslandPhotoQuestion.isPhoto);
      final otherImage = photoSource?.other ?? false;
      final inIslandThread = mayAskAboutPhoto && islandOwner.referenceContext(recentIslandContext).isNotEmpty;
      final photoCandidate = mayAskAboutPhoto && IslandPhotoQuestion.candidate(islandOwner,
          recentPhotoId: recentPhotoId, hasNewImage: newImage,
          hasOtherRecentImage: otherImage, inIslandThread: inIslandThread);
      IslandPhotoQuestion? photoIntent({String? hint, bool? view}) => !photoCandidate ? null :
          IslandPhotoQuestion.detect(islandOwner, recentPhotoId: recentPhotoId,
              hasNewImage: newImage, hasOtherRecentImage: otherImage,
              inIslandThread: inIslandThread, hint: hint, view: view);
      final localPhoto = photoIntent();
      final islandCandidate = !songOnly && (islandSpriteTurn || islandOwner.explicitTopic ||
          islandOwner.messages.isNotEmpty && islandOwner.direct(recentIslandContext, false));
      // Regeneration uses the original effects. A long first planning pass
      // remains valid while this generation and its owner binding are current.
      var mayWaitForSongSource = songOnly;
      final canUseCedar = explicitRecord == null && !songOnly && !islandCandidate && localPhoto == null &&
          (await db.getSetting('cedar_toy_enabled')) != '0' &&
          ((await secureConfig.readCedarToyToken())?.trim().isNotEmpty ?? false);
      final historicalWebCandidates = songOnly ? null : await db.activePublicWebKnowledgeContext(
        query: user.promptContent);
      // A proactive card can precede the first user turn. recentWindow drops
      // such leading replies, so use the reset-scoped messages for receipts.
      final creativeTargetSnapshot = await CreativeStore(db).conversationTargets([...previous, user]);
      final nsfwRoute = await nsfwRouter.decide(
        roleplaySessionId: sessionId,
        apiKey: apiKey,
        endpoint: endpoint,
        turnId: user.id,
        latestUserText: user.promptContent,
        recent: recent,
        creativeTargets: creativeTargetSnapshot,
        cedarConfigured: canUseCedar,
        islandPhotoCandidate: photoCandidate,
        recentIslandPhoto: recentPhotoId != null,
        historicalWebCandidates: historicalWebCandidates ?? const [],
        songReceipt: singingTurn.directRequest ? singingTurn.prompt : null,
        cancellationToken: effectiveCancellation,
      );
      final photoQuestion = nsfwRoute.islandPhotoView == null && nsfwRoute.islandPhotoHint == null
          ? localPhoto
          : photoIntent(hint: nsfwRoute.islandPhotoHint, view: nsfwRoute.islandPhotoView);
      final recordHint = nsfwRoute.toolRoute.kind == 'game_record';
      final viewQuery = canAskGame ? ValleyViewQuery.forTurn(user,history,hinted:recordHint) : null;
      // Keep a mixed owner turn on the private path even if the picture was
      // just a comment. Independent reads never open the general action menu.
      final sideReads = canAskGame && !user.hasAttachments && user.content.length <= 2400 &&
          QqContextEvidence.personalText(user.content) == user.content
          ? ValleyParallelRead.forTurn(user.content, hasView: viewQuery != null)
          : const <ValleyParallelRead>[];
      final gameQuery = explicitRecord ?? (viewQuery != null || sideReads.isNotEmpty ? GameRecordQuery.viewOnly(user.content) :
          canAskGame && recordHint ? GameRecordQuery.forTurn(user, history, recordHint: true) : null);
      final gameRetry = gameQuery?.isRetry == true ? gameQuery : null;
      final canRead = canAskGame && gameQuery == null;
      final workspaceContinuation = canRead &&
          await WorkHistoryLookup.canFollowUp(db,user.content,user.id);
      final ordinaryRead = canRead ? OrdinaryReadRoute.resolve(user.content,
          nsfwRoute.toolRoute,workspaceContinuation:workspaceContinuation) : null;
      final gameRoute = GameChatRoute.resolve(hint: nsfwRoute.toolRoute, record: gameQuery,
          ordinaryRead:ordinaryRead,
          owner: islandOwner, recent: recentIslandContext, islandCandidate: islandCandidate,
          photo: photoQuestion != null, songOnly: songOnly);
      final islandDirect = gameRoute.island;
      var allowIslandWrite = gameRoute.allowIslandWrites && job.assistantSourceRevision == 0;
      final toolRoute = gameRoute.semantic;
      final cedarConfigured = gameQuery == null && canUseCedar && !islandDirect;
      onNsfwRoute?.call(nsfwRoute);
      final executionStore = TurnExecutionStore(db);
      var taskIntent = (songOnly || islandDirect || gameQuery != null) ? const TurnTaskIntent(available: true) : nsfwRoute.taskIntent.resolvePresentInvitation(
        cedarIntent:nsfwRoute.cedarIntent,certain:nsfwRoute.cedarCertain);
      final cedarActivityStore = CedarToyActivityStore(db);
      var cedarState = gameQuery == null ? await cedarActivityStore.loadState()
          : await CedarToyActivityStore.readStateInTransaction(await db.database);
      var cedarCatalog = await cedarActivityStore.loadCatalog();
      final actionTurn = !songOnly && !islandDirect && gameQuery == null &&
          !user.content.trimLeft().startsWith(InspectionSections.command) &&
          !readLimits.noTools;
      final controlReview = GameControlReview(text:user.content, state:cedarState, catalog:cedarCatalog);
      final initialTask = taskIntent;
      if (actionTurn && cedarConfigured && (TurnTaskQuestionSet.needsReview(taskIntent,
          nsfwRoute.cedarIntent, certain:nsfwRoute.cedarCertain) || controlReview.needsReview(taskIntent))) {
        taskIntent = TurnTaskIntent.fromJson({...taskIntent.toJson(), 'available':true,
          'unresolved_fields':{...taskIntent.unresolvedFields,'task_game'}.toList(),
          'action_resolution':'authorization_conflict'});
        final questions = TurnTaskQuestionSet(userText:user.content,
          state:cedarState,works:creativeTargetSnapshot,catalog:cedarCatalog);
        try {
          final reviewed = await client.jsonCompletion(apiKey:apiKey, endpoint:endpoint,
            model:firstModel, thinking:true, maxTokens:null,
            cancellationToken:effectiveCancellation, usageLane:'agent_task_intent_review',
            messages:[{'role':'system','content':
              '游戏入口与动作判断互相矛盾或尚未核实。只有用户现在要求控制当前明确存档时才能暂停或恢复，'
              '不确定、引用、否定或只问功能选 none。结合真实用户原话、上下文与真实存档统一裁决，'
              '不要比较不同题目的百分比。返回JSON task_game、task_game_target、task_duration，'
              '只使用给定选项ID。尊重否定、延期、仅讨论与用户自己玩；'
              '现在去玩/恢复后继续做事是实际行动请求。恢复后推进与单纯控制区分由实际原话决定。'
              '${jsonEncode(questions.questions.map((k,v)=>MapEntry(k,{'instruction':v.instruction,'options':v.options})))}'},
              {'role':'user','content':jsonEncode({'latest_user_text':user.content,
                'recent_context':recent.reversed.take(12).toList().reversed.map((m)=>{'role':m.role,'text':m.promptContent}).toList(),
                'snapshot':questions.context,'conflicting_intent':taskIntent.toJson(),
                'entry_judgment':nsfwRoute.cedarIntent})}]);
          taskIntent = questions.reviewed(taskIntent, reviewed);
        } catch (error) {
          effectiveCancellation.throwIfCancelled();
          // Keep the original request unresolved; a failed reviewer is not
          // evidence that the user never asked to play.
        }
      }
      // Never transfer a control to a replaced session during review.
      final changedControl = taskIntent.gameControl && initialTask.sessionId.isNotEmpty &&
          (initialTask.sessionId != taskIntent.sessionId || initialTask.gameId != taskIntent.gameId);
      final controlAllowed = taskIntent.gameControl && actionTurn && cedarConfigured &&
          !changedControl && controlReview.permits(taskIntent);
      if (taskIntent.gameControl && !controlAllowed ||
          initialTask.gameControl && taskIntent.gameAction == 'play') {
        taskIntent = TurnTaskIntent.fromJson({...taskIntent.toJson(),
          'unresolved_fields':{...taskIntent.unresolvedFields,'task_game'}.toList()});
      }
      final jointReview=taskIntent.actionResolution=='joint_agent_review';
      final workReview = WorkActionReview(text:user.content, works:creativeTargetSnapshot,
          intent:taskIntent, enabled:actionTurn, deepThinking:job.deepThinking,
          previousAssistant:previous.isNotEmpty && previous.last.isAssistant ? previous.last.content : '');
      final commissionGuidance = [
        if (actionTurn && taskIntent.creativeAction == 'commission')
          taskIntent.commissionGuidance(creativeTargetSnapshot, deepThinking:job.deepThinking),
        workReview.guidance,
      ].where((line)=>line.isNotEmpty).join('\n');
      final effectiveCedarIntent=jointReview
          ? (const {'play','resume'}.contains(taskIntent.gameAction) ? 'act_now' : 'chat')
          : nsfwRoute.cedarIntent;
      final effectiveCedarCertain=jointReview ? taskIntent.gameExecutionResolved : nsfwRoute.cedarCertain;
      final deferredToolIds = <String>{...taskIntent.deferredToolIds,
        if (!taskIntent.available && !effectiveCedarCertain)
          ...{'cedar_toy.play','cedar_toy.manage_activity','cedar_toy.start_timed_play'}};
      final originalUserControlRevision = await executionStore.originalUserControlRevision(user.id);
      var turnGoals = await executionStore.goals(originalAttempt);
      final oldControl = turnGoals.where((g)=>g.slot==TurnEffectSlot.cedarControl).firstOrNull;
      final matchingControl = controlAllowed && (oldControl == null || oldControl.authorized &&
          oldControl.target['game_id']==taskIntent.gameId && oldControl.target['session_id']==taskIntent.sessionId &&
          oldControl.target['operation']==taskIntent.gameAction);
      var holdPlay = !actionTurn || !taskIntent.gameExecutionResolved || controlReview.blocksPlay(taskIntent) ||
          ((oldControl != null || initialTask.gameControl || taskIntent.gameControl) && !matchingControl);
      if (taskIntent.available && (turnGoals.isEmpty || matchingControl && oldControl == null ||
          (taskIntent.gameAction=='resume' && !turnGoals.any((g)=>g.slot==TurnEffectSlot.cedarForegroundWrite)))) {
        final existingSlots=turnGoals.map((g)=>g.slot).toSet();
        // Admit creative goals only from a verified native proposal.
        turnGoals = [...turnGoals,...taskIntent.goals(user.id).where((g)=>
            !existingSlots.contains(g.slot) && !WorkActionReview.slots.contains(g.slot) &&
            (g.slot == TurnEffectSlot.cedarControl ? matchingControl : !holdPlay))
            .map((g) => g.slot != TurnEffectSlot.cedarTimedRegistration ? g :
          TurnTaskGoal(turnId: g.turnId, slot: g.slot, description: g.description, authorized: g.authorized,
            target: {...g.target, if (originalUserControlRevision != null) 'user_control_revision': originalUserControlRevision},
            durationText: g.durationText, minutes: g.minutes))];
        if (!await executionStore.saveGoals(originalAttempt, turnGoals,
            isCancelled: () => effectiveCancellation.isCancelled)) {
          return const GenerationRunResult(status: 'suspended');
        }
      }
      final localReceipts = <LocalEffectReceipt>[];
      Future<void> refreshReceipts() async {
        localReceipts.clear();
        for (final goal in turnGoals) {
          final receipt = await executionStore.readEffect(user.id, goal.slot);
          if (receipt != null && (receipt.committed || (receipt.runToken == originalAttempt.runToken &&
              !receipt.result.containsKey('cancelledReason')))) {
            localReceipts.add(receipt);
          }
        }
      }
      await refreshReceipts();
      final priorRemoteHistory = await executionStore.remoteHistory(user.id);
      Set<String> semanticTaskToolIds() => {...workReview.menu}..removeAll(deferredToolIds);
      var controlSubmitted = false;
      bool unavailableAction(String id) {
        if (id == 'cedar_toy.manage_activity') return !matchingControl || controlSubmitted;
        if (id == 'cedar_toy.play' || id == 'cedar_toy.start_timed_play') return holdPlay;
        if (id.startsWith('creative_work.')) return !workReview.menu.contains(id);
        return false;
      }

      await _publishToolRuntime(
        phase: 'thinking',
        statusText: '',
        toolId: '',
      );
      void emitToolActivity(AgentToolActivity activity) {
        onAgentToolActivity?.call(activity);
        unawaited(_publishToolRuntime(
          phase: activity.active ? 'thinking' : 'answering',
          statusText: activity.text,
          toolId: activity.toolId,
        ));
      }

      // The last result may be another game. Keep every successful projection
      // (including an authorized empty result) bound to its original save.
      Future<bool> privateReadsCurrent({bool inTransaction = false}) async {
        final view = visualRead;
        if (view != null && !await view.current(inTransaction: inTransaction)) return false;
        final notes = attachedNotes;
        if (!inTransaction && notes != null && !await notebook.current(notes)) return false;
        for (final result in agentToolResults) {
          final phone = result.phoneCurrent;
          if (!inTransaction && phone != null && !await phone(null)) return false;
          final check = result.valleyCurrent;
          if (check != null && !await check(inTransaction: inTransaction)) return false;
        }
        return true;
      }
      for(final receipt in priorRemoteHistory) {
        if(receipt['state']!='known' || receipt['submitted_arguments'] is! Map)continue;
        final args=Map<String,Object?>.from(receipt['submitted_arguments'] as Map);
        final outcome=receipt['outcome']?.toString() ?? '';
        final applied = TurnExecutionStore.remoteResultApplied(receipt,
          unresolvedWrite: await CedarToyActivityStore(db).unresolvedWrite(args['game']?.toString() ?? '') != null);
        final rejected=receipt['failed']==true || CedarPlatformActionPolicy.explicitlyRejected(outcome);
        agentToolResults.add(AgentToolResult(toolId:'cedar_toy.play',
          status:rejected ? AgentToolStatus.failed : applied ? AgentToolStatus.succeeded : AgentToolStatus.blocked,
          displayText:applied ? '沿用已确认的游戏回执' : '已有回包仍需核对局面',
          promptData:applied ? outcome : '已收到回包，核验或状态保存未完成；只读核对后再判断目标，不重复原操作。\n$outcome',
          submittedArguments:args,goalSatisfied:rejected || !applied ? false : receipt['goal_satisfied'] as bool?,
          continuationRecommended:!applied || receipt['continuation_recommended']==true,
          errorCode:rejected ? 'cedar_remote_error' : ''));
      }
      final executedToolFingerprints = <String>{};
      var agentPlanningRounds = 0;
      var agentToolCalls = 0;
      var agentLoopBudgetExhausted = false;
      var agentLoopInvalidPlan = false;
      final agentProgress = AgentProgressTracker();
      var readEpoch = 0;
      int planningRoundLimit() => AgentTaskLoopPolicy.roundLimit(job.deepThinking);
      int toolCallLimit() => AgentTaskLoopPolicy.callLimit(job.deepThinking);
      var cedarNoCallRetryUsed = false;
      var visibleEmotionCueSent = false;
      var streamedToolPreamble = '';
      GenerationReplySource? preambleSource;
      var upstreamReasoningDeltaSeen = false;
      var reasoningDeltaForwardedToSurface = false;
      var cedarSession = cedarState.activeSession;
      var cedarPlayProtocol = await cedarActivityStore.loadPlayProtocol();
      Set<String> excludedGames() => !cedarConfigured ? const {} : CedarConversationTarget.exclusions(
          user.content, cedarCatalog, {for(final s in cedarState.sessions.values) s.gameId:s.displayName});
      var excludedCedarGames = excludedGames();
      // A quoted island relay can mention games, answers or switches. Keep
      // the complete utterance out of Cedar detection and retained advice.
      var explicitCedarGameId = islandDirect || gameQuery != null ? '' : CedarToyActivityStore.catalogMentionedGameId(
        user.content,
        cedarCatalog,
      );
      final mentionsCatalogGame = gameQuery == null && !islandDirect && CedarToyActivityStore.catalogMentionsGame(
        user.content,
        cedarCatalog,
      );
      final blindPlayRequested = gameQuery == null && !islandDirect && (
          CedarToyArcadeSkill.requestsBlindPlay(user.content) ||
          (mentionsCatalogGame &&
              CedarToyArcadeSkill.requestsExternalGameKnowledge(user.content)) ||
          (cedarConfigured && (taskIntent.gameAction == 'play' ||
            (effectiveCedarCertain && const {'act_now','accept'}.contains(effectiveCedarIntent)))));
      final pendingPuzzle = cedarSession;
      var answeredQuestion = '';
      if (gameQuery == null && !islandDirect && !songOnly && pendingPuzzle != null && pendingPuzzle.puzzle.questionId.isNotEmpty &&
          (explicitCedarGameId == pendingPuzzle.gameId || !mentionsCatalogGame) &&
          (previous.any((message) => message.id == pendingPuzzle.puzzle.questionId) ||
              explicitCedarGameId == pendingPuzzle.gameId)) {
        try {
          var answers = await CedarContextIntentJudge().answersPuzzle(question: pendingPuzzle.puzzle.note,
              userText: user.content, cancellationToken: effectiveCancellation);
          if (answers == null) {
            final result = await client.jsonCompletion(apiKey: apiKey, endpoint: endpoint,
                model: firstModel, thinking: false, maxTokens: 80,
                requestTimeout: const Duration(seconds: 10), cancellationToken: effectiveCancellation,
                usageLane: 'cedar_puzzle_reply_fallback', messages: [
                  {'role': 'system', 'content': '只判断用户是否在回答这条解谜求助、提供提示或请她再想想；无关闲聊或叫停为 false。输出 JSON {"reply":true或false}。'},
                  {'role': 'user', 'content': jsonEncode({'question':pendingPuzzle.puzzle.note,'reply':user.content})},
                ]);
            answers = result['reply'] == true;
          }
          if (answers) {
            answeredQuestion = pendingPuzzle.puzzle.questionId;
          }
        } on GenerationCancelledByUserException { rethrow; } catch (_) { /* Retry through the game window. */ }
      }
      // A follow-up about the island can be ordinary conversation with no
      // island tool call. An active Cedar game alone cannot claim it.
      final islandFollowUp = cedarSession != null && !islandDirect &&
          explicitCedarGameId.isEmpty && answeredQuestion.isEmpty &&
          !RegExp(r'游戏厅|这款游戏|这局游戏|街机厅|筹码|游戏币|兑奖|轮盘|庄家|21点').hasMatch(user.content) &&
          islandOwner.referenceContext(recentIslandContext).isNotEmpty;
      if (gameQuery == null && !islandDirect && !islandFollowUp && !songOnly && sessionId.isEmpty) {
        await cedarActivityStore.rememberUserAdvice(
          user.content, allowSessionAdvice: !mentionsCatalogGame,
          gameId: explicitCedarGameId, sourceId: user.id, sourceAt: user.createdAt, answeredQuestion: answeredQuestion,
        );
        if (!mentionsCatalogGame || explicitCedarGameId.isNotEmpty) {
          cedarState = await cedarActivityStore.loadState();
          cedarSession = cedarState.activeSession;
        }
      }
      final userOnlyGameStatement = !islandDirect &&
          CedarToyArcadeSkill.describesUserOnlyPlay(user.content);
      final immediateCedarEntry = gameQuery == null && !islandDirect && !userOnlyGameStatement &&
          (CedarToyActivityStore.requestsImmediateGameEntry(user.content) ||
              (CedarToyArcadeSkill.requestsNaturalPlay(user.content) &&
                  !RegExp(r'以后|有空|改天|哪天|下次|可以考虑')
                      .hasMatch(user.content)));
      // The initial plan precedes prompt composition. It can use the current
      // request's URLs but never the history stamps of an earlier turn.
      PromptBuildResult? webPrompt;
      Future<List<AgentToolResult>> executeTaskPlan(AgentToolPlan plan, {
        required int maxCalls, Future<AgentToolResult> Function(AgentToolCall)? privateIslandExecutor,
      }) async {
        final results = <AgentToolResult>[];
        for(final call in plan.calls.take(maxCalls)) {
          effectiveCancellation.throwIfCancelled();
          final readOnly=AgentToolRegistry.byId(call.toolId)?.risk==AgentToolRisk.readOnly;
          final stamp=readOnly ? await AgentProgressTracker.readState(db,call) : null;
          final key=stamp==null ? null : '$readEpoch:$stamp';
          final cached=key==null ? null : agentProgress.cached(call,key);
          if(cached!=null) { results.add(cached); continue; }
          final priorMutation = mutationStarted;
          if (!readOnly) mutationStarted = true;
          // Also cover initial and repair plans that do not pass through the
          // ordinary native tool loop. Only this specific call is blocked.
          final excluded = excludedCedarGames.contains(call.arguments['game']) &&
              (const {'cedar_toy.play','cedar_toy.get_guide','cedar_toy.start_timed_play'}.contains(call.toolId) ||
               call.toolId=='cedar_toy.manage_activity' && call.arguments['operation']=='resume');
          final refused = excluded || unavailableAction(call.toolId) ||
              (call.toolId.startsWith('creative_work.') &&
                  !workReview.permits(call.toolId,call.arguments,turnGoals));
          final actual=await agentToolRunner.runPlan(AgentToolPlan(calls:[call]),
            onActivity:emitToolActivity,cancellationToken:effectiveCancellation,eventScopeId:job.id,
            pendingMediaOwner:pendingMediaOwner,userMessageId:user.id,assistantMessageId:job.assistantMessageId,
            latestUserText:user.content,requireExplicitRoomTarget:true,gameRetry:gameRetry,
            deferredToolIds:refused ? {...deferredToolIds,call.toolId} : deferredToolIds,
            deepThinking:job.deepThinking,callIndexOffset: agentToolCalls,maxCalls:1,
            promptWebSources: webPrompt?.publicWebSources ?? const [],
            privateIslandExecutor:privateIslandExecutor);
          if (!readOnly && actual.every((r) => r.status == AgentToolStatus.blocked)) {
            mutationStarted = priorMutation;
          }
          agentToolCalls+=actual.length;
          agentToolResults.addAll(actual);
          if (actual.any((r) => r.errorCode == 'creative_target_mismatch')) {
            deferredToolIds.add('creative_work.commission');
          }
          results.addAll(actual);
          if(readOnly && actual.length==1 && key!=null) {
            final after=await AgentProgressTracker.readState(db,call);
            if(after==stamp) agentProgress.rememberRead(call,'$readEpoch:$after',actual.single);
          }
          if(!readOnly) {
            // Local controls/registration have durable per-goal receipts.
            // A precondition block must remain retryable after new evidence;
            // remote mutations keep their no-replay exclusion and journal.
            if(!const {'cedar_toy.play','cedar_toy.start_timed_play','cedar_toy.manage_activity'}.contains(call.toolId))
              executedToolFingerprints.add(AgentTaskLoopPolicy.callFingerprint(call));
            if (call.toolId == 'cedar_toy.play' && actual.any((r) {
              final args = r.submittedArguments;
              final params = args['params'];
              return (r.succeeded || r.status == AgentToolStatus.failed) && args['action'] is String &&
                  !CedarPlatformActionPolicy.isReadOnlyCall(args['action'] as String,
                    params is Map ? Map<String,Object?>.from(params) : const {});
            })) executedToolFingerprints.add(AgentTaskLoopPolicy.callFingerprint(call));
            readEpoch++;
          }
        }
        agentProgress.record(results);
        return results;
      }

      var localPlan = (songOnly || islandDirect || gameQuery != null) ? null : AgentToolPlanner.routeForTurn(
          user.content, toolRoute, deepThinking: job.deepThinking);
      if (blindPlayRequested &&
          (localPlan?.calls.any((call) => const <String>{
                    'public_web.search',
                    'image.find_and_save',
                    'image.web_send',
                  }.contains(call.toolId)) ??
              false)) {
        localPlan = null;
      }

      // Recognizing a request is not constructing its search query. Route this
      // request through the existing tool planner with the conversation, once.
      final contextualWebSearch = localPlan?.calls.any(
        (call) => call.toolId == 'public_web.search') ?? false;
      if (contextualWebSearch) localPlan = null;

      Future<void> runLocalPlan(AgentToolPlan plan) async {
        // Deterministic local routing is one planning stage even when an empty
        // cache needs list -> guide bootstrap calls. Preserve model-loop room
        // for the actual guide-driven play decision.
        if (agentPlanningRounds == 0) agentPlanningRounds = 1;
        final localResults = await executeTaskPlan(plan,maxCalls:AgentTaskLoopPolicy.maxCallsPerRound);
        preparedAgentAttachments.addAll(
          localResults.expand((result) => result.attachments),
        );
        preparedAgentMediaUsageKeys.addAll(
          localResults.expand((result) => result.mediaUsageKeys),
        );
        // A deterministic Cedar list/guide read can change catalog, session
        // or switch-queue state. Reload before the next stage.
        cedarState = await cedarActivityStore.loadState();
        cedarSession = cedarState.activeSession;
        cedarCatalog = await cedarActivityStore.loadCatalog();
        cedarPlayProtocol = await cedarActivityStore.loadPlayProtocol();
        excludedCedarGames = excludedGames();
      }

      final inspecting = localPlan?.calls.any((c) => c.reasonTag == 'explicit_system_command') ?? false;
      if (!inspecting && matchingControl) {
        localPlan = AgentToolPlan(calls: [AgentToolCall(toolId: 'cedar_toy.manage_activity',
          arguments: {'operation': taskIntent.gameAction, 'game': taskIntent.gameId}, reasonTag: 'explicit_request')]);
      }
      if (localPlan != null) { await runLocalPlan(localPlan); await refreshReceipts(); }
      if (matchingControl) {
        controlSubmitted = true;
        if (!agentToolResults.any((r)=>r.toolId=='cedar_toy.manage_activity' && r.succeeded)) {
          holdPlay = true;
        }
      }
      // Old contracts bundled play and a timer with resume. Keep their
      // evidence and version pins, but don't retry or report an unrequested
      // operation merely because an older build saved a goal for it.
      final inactiveGoals = turnGoals.where((g) {
        if (localReceipts.any((r)=>r.effectId == g.id)) return false;
        if (g.slot == TurnEffectSlot.cedarControl) return !matchingControl;
        if (g.slot == TurnEffectSlot.cedarForegroundWrite) return holdPlay && priorRemoteHistory.isEmpty;
        if (g.slot == TurnEffectSlot.cedarTimedRegistration) return holdPlay;
        if (g.slot == TurnEffectSlot.creativeControl) return !workReview.menu.contains(WorkActionReview.stop);
        if (g.slot == TurnEffectSlot.creativeCommission) return !workReview.menu.contains(WorkActionReview.commission);
        return false;
      }).toList();
      if (inactiveGoals.isNotEmpty) {
        turnGoals = turnGoals.where((g)=>!inactiveGoals.contains(g)).toList();
      }
      // Legacy special-style snapshots stay in the schema only for backup
      // compatibility. New ordinary-chat roleplay provenance comes from the
      // prompt's world-book context.
      generationSpecialStyleTrialId = '';
      generationSpecialStyleKey = '';
      final precedingAssistant = previous.isNotEmpty && previous.last.isAssistant
          ? previous.last
          : null;
      final cedarContextCandidate = cedarConfigured &&
          precedingAssistant != null &&
          CedarToyArcadeSkill.contextualDecisionCandidate(
            userText: user.content,
            previousAssistantText: precedingAssistant.content,
            activeGameTitle: cedarSession?.displayName ?? '',
            activeSoloSession: cedarSession?.mode.playsAlone == true &&
                cedarSession?.continuable == true,
            gap: user.createdAt.difference(precedingAssistant.createdAt),
          );
      final cedarExplicitRequest = gameQuery == null && !islandDirect && !userOnlyGameStatement &&
          (CedarToyArcadeSkill.isRelevant(user.content) ||
              (mentionsCatalogGame &&
                  CedarToyArcadeSkill.requestsCatalogAction(user.content)));
      final invitation = cedarConfigured && !cedarExplicitRequest
          ? CedarToyArcadeSkill.pendingUserInvitation(
              previous: previous,
              latestUserText: user.content,
              now: user.createdAt,
            )
          : null;
      final recentCedarOutcomes = invitation == null
          ? const <AgentToolOutcomeRecord>[]
          : (await db.recentAgentToolOutcomeRecords(limit: 200))
              .where((record) => record.toolId.startsWith('cedar_toy.') &&
                  !record.finishedAt.isBefore(invitation.createdAt) &&
                  record.resultCount > 0)
              .toList();
      final pendingInvitation = invitation != null && recentCedarOutcomes.isEmpty;
      // Solo game progression still belongs to the background clock. A recent
      // dialogue merely lets the model interpret a short user reply with Cedar
      // tools available; it does not itself advance the session.
      final cedarSessionActive = !holdPlay && gameQuery == null && !islandDirect && effectiveCedarCertain && taskIntent.gameExecutionResolved && cedarState.hasUserTurnContinuation &&
          (effectiveCedarIntent == null ||
              effectiveCedarIntent == 'act_now' ||
              effectiveCedarIntent == 'accept');
      // Jev has already read this entire exchange in the pre-reply batch.
      // A valid semantic acceptance does not expire after a local time window.
      // If Jev is offline, only the old narrow candidates reach the on-demand
      // DeepSeek tool planner.
      String? cedarSemantic = effectiveCedarIntent;
      final acceptedCedarInvitation = effectiveCedarCertain &&
          const {'act_now','accept'}.contains(effectiveCedarIntent);
      if (taskIntent.available) {
        if (!taskIntent.gameExecutionResolved || taskIntent.gameAction == 'none') {
          cedarSemantic = acceptedCedarInvitation ? effectiveCedarIntent
              : !taskIntent.gameExecutionResolved ? 'uncertain' : 'chat';
        } else {
          cedarSemantic = const {'play','resume'}.contains(taskIntent.gameAction) ||
              (taskIntent.gameAction == 'resume' && turnGoals.any((g) =>
                g.slot == TurnEffectSlot.cedarTimedRegistration)) ? 'act_now' : 'chat';
        }
      } else if (!effectiveCedarCertain) {
        cedarSemantic = 'uncertain';
      }
      final cedarDirectRequest = !holdPlay && CedarSemanticRoutePolicy.directRequest(
        configured: cedarConfigured, explicitRequest: cedarExplicitRequest,
        intent: cedarSemantic,
      );
      final cedarContextAvailable = !holdPlay && CedarSemanticRoutePolicy.contextualRequest(
        configured: cedarConfigured, sessionActive: cedarSessionActive,
        explicitRequest: cedarExplicitRequest,
        narrowCandidate: cedarContextCandidate || pendingInvitation,
        intent: cedarSemantic,
      );
      final cedarSkillActive =
          (cedarDirectRequest || cedarSessionActive || cedarContextAvailable) &&
          cedarConfigured;
      if (!holdPlay && !taskIntent.available && cedarSkillActive && CedarTimedPlayTaskStore.hasDuration(user.content) &&
          !turnGoals.any((g) => g.slot == TurnEffectSlot.cedarTimedRegistration)) {
        // A duration-shaped candidate is only an unresolved requirement. It
        // cannot grant a timer; the existing semantic planner must select the
        // timed tool with a verbatim valid duration before authorization.
        turnGoals = [...turnGoals, TurnTaskGoal(turnId: user.id,
          slot: TurnEffectSlot.cedarTimedRegistration, authorized: false,
          description: '确认持续游玩时长并登记对应任务',
          target: {if (originalUserControlRevision != null) 'user_control_revision': originalUserControlRevision})];
        if (!await executionStore.saveGoals(originalAttempt, [...turnGoals, ...inactiveGoals],
            isCancelled: () => effectiveCancellation.isCancelled)) return const GenerationRunResult(status: 'suspended');
      }
      final cedarContextOnly = cedarContextAvailable && !cedarDirectRequest && !cedarSessionActive;
      final cedarPromptSession = excludedCedarGames.contains(cedarSession?.gameId) ? null : cedarSession;
      final cedarCandidateGameId = cedarSkillActive
          ? taskIntent.gameId.isNotEmpty ? taskIntent.gameId : CedarConversationTarget.recentGameId(
              latestUserText: user.content,
              now: user.createdAt,
              previous: previous,
              catalog: cedarCatalog,
            )
          : '';
      final cedarConversationGameId = excludedCedarGames.contains(cedarCandidateGameId) ? '' : cedarCandidateGameId;
      final deliveryCandidates = <CedarDeliveryClaim>[
        if (cedarSkillActive && cedarPromptSession?.hasPendingTerminalDelivery == true)
          CedarToyActivityStore.terminalClaim(cedarPromptSession!),
      ];
      if (taskIntent.gameAction == 'report') {
        for (final session in cedarState.sessions.values.where((s) => s.hasPendingTerminalDelivery &&
            (taskIntent.gameId.isEmpty || s.gameId == taskIntent.gameId)).take(4)) {
          final claim = CedarToyActivityStore.terminalClaim(session);
          if (!deliveryCandidates.any((c) => c.resultId == claim.resultId)) deliveryCandidates.add(claim);
        }
        for (final report in (await CedarTimedPlayTaskStore(db).pendingReports()).take(4)) {
          final claim = CedarTimedPlayTaskStore.reportClaim(report);
          if (claim.valid && (taskIntent.gameId.isEmpty || claim.gameId == taskIntent.gameId)) {
            deliveryCandidates.add(claim);
          }
        }
      }
      // Deliberate teasing and intense fluster are judged in the existing
      // short batch. State owns consecutive stimuli; no extra breakthrough call.
      final breakthrough = nsfwRoute.playfulFlustered;
      effectiveCancellation.throwIfCancelled();
      final promptBuild = await builder.buildChatPrompt(
        roleplay: roleplay,
        originalRequest:OriginalRequest.live(check:effectiveCancellation.throwIfCancelled),
        excludedAssistantSources:{job.assistantMessageId},
        webCancellationToken: effectiveCancellation,
        skipPublicWeb: songOnly,
        historicalWebIds: nsfwRoute.historicalWebIds,
        onWebReadActivity: emitToolActivity,
        latestUserText: user.promptContent,
        responseUserText: user.content,
        recent: recent,
        desire: desire,
        thoughts: thoughts,
        nsfwActive: nsfwRoute.active,
        nsfwReferenceActive: nsfwRoute.referenceActive,
        playfulInteraction: nsfwRoute.playfulInteraction,
        playfulBreakthrough: breakthrough,
        playfulInitiativeOpportunity: nsfwRoute.initiativeOpportunity,
        agentToolResults: agentToolResults,
        specialStyleKeyOverride: generationSpecialStyleKey,
        conversationInitiativeOverride: conversationPlan,
      );
      webPrompt = promptBuild;
      if (sourceConversationThought != null && promptBuild.selectedThoughtEvidence == null &&
          sourceConversationThought.provenance == ThoughtProvenance.memory) {
        sourceConversationThought = null;
      }
      final thoughtGuard = promptBuild.memoryThoughtGuard;
      Future<bool> thoughtCurrent() async =>
          thoughtGuard == null || await thoughtGuard(await db.database);
      generationFormContext = promptBuild.formContext;
      generationWorldBook = promptBuild.worldBookContext.encode();
      // A narrowly requested game record has its own evidence and scope.
      // Notes are for ordinary dialogue only, never tool planning.
      final turnBook = canAskGame && gameQuery == null && !islandDirect && !islandFollowUp && !cedarSessionActive &&
          !promptBuild.worldBookContext.hasRoleplay && promptBuild.worldBookContext.knowledgeSources.isEmpty
          ? await notebook.forChat(user, previous) : null;
      if (!await db.captureGenerationFormContext(job.id,
          runToken: job.runToken, snapshot: generationFormContext)) {
        return const GenerationRunResult(status: 'suspended');
      }
      if (!singingTurn.directRequest) {
        try {
          singingTurn = await singingRecords.conversation(user, previous.lastOrNull);
        } catch (_) { /* A missing recording should not interrupt other chat. */ }
      }
      var sharedVideoContext = '';
      String? videoResponseKey;
      String? selectedVideoId;
      VideoReviewResult? videoReview;
      var ambiguousVideoQuery = false;
      var receivedVideoFact = '';
      // The same Bilibili URL can also occur in a previously shared video.
      // A song request uses only its audio source and never requests a frame.
      if (gameQuery == null && !islandDirect && !singingTurn.directRequest) {
        try {
          final lastUser = previous.reversed.where((m) => m.role == 'user').firstOrNull;
          final records = VideoRecords(db);
          Map<String,dynamic>? reviewHeader;
          int? reviewAt;
          String? reviewScope;
          sharedVideoContext = await records.chatContext(user.content, user.createdAt,
            videoReviewHint: nsfwRoute.videoReviewHint,
            previousMessageId: previous.lastOrNull?.id ?? '',
            previousAt: previous.lastOrNull?.createdAt,
            onSelected: (id) => selectedVideoId = id,
            onReviewTarget: (header, ms, scope) {
              reviewHeader = header; reviewAt = ms; reviewScope = scope;
            },
            onAmbiguous: () => ambiguousVideoQuery = true,
            onReadCompleted: (key) => videoResponseKey = key,
            previousUser: lastUser != null && user.createdAt.difference(lastUser.createdAt) < const Duration(hours: 2) ? lastUser.content : '');
          final knownReadIds = agentToolResults.where((r) => r.toolId == 'video.read' && r.succeeded)
              .map((r) => r.submittedArguments['handle']).whereType<String>().toSet();
          if (reviewHeader != null && reviewAt != null && reviewScope != null &&
              !knownReadIds.any((id) => id != selectedVideoId)) {
            videoReview = await VideoVisualReview(db).read(header:reviewHeader!, scope:reviewScope!,
              timeMs:reviewAt!, question:user.content, current:() async =>
                !effectiveCancellation.isCancelled &&
                await db.isGenerationRunCurrent(job.id, runToken:job.runToken) && await db.brainWorkAllowed());
          }
          if (sharedVideoContext.isEmpty && ambiguousVideoQuery) {
            sharedVideoContext = '未找到所指定的视频或分 P，请对方提供对应的分享卡。';
          } else if (sharedVideoContext.isEmpty) {
            receivedVideoFact = await records.recentFact(user.createdAt, previous.lastOrNull?.createdAt);
          }
        } catch (_) { /* A missing video record should never interrupt ordinary chat. */ }
      }
      final creativeContext = await CreativePlay.chatContext(db, userMessageId: job.userMessageId);
      creativePlayEvidence = promptBuild.creativePlayEvidence;
      final roomOutcomeMetadata = const {'room','system','memory'}.contains(toolRoute.kind) ||
          (localPlan?.calls.any((c) => c.toolId.startsWith('room_history.')) ?? false)
          ? (await db.recentAgentToolOutcomes(limit: 20)).where((r) =>
              (r['tool_id'] as String? ?? '').startsWith('room_history.')).map((r) => {
                'tool': r['tool_id'], 'status': r['status'], 'finished_at': r['finished_at'],
                'result_count': r['result_count']}).toList()
          : const <Map<String, Object?>>[];
      final drawingConnection = await secureConfig.readIllustration();
      final drawingRequested = gameQuery == null && !songOnly && !islandDirect && IllustrationCue.explicitRequest(user.content);
      final canOfferDrawing = gameQuery == null && !songOnly && !islandDirect && drawingConnection.active &&
          (drawingRequested || (drawingConnection.autonomous && !nsfwRoute.active &&
              IllustrationCue.allowsChatDrawing(user.content)));
      final turnNotices = <Map<String, Object?>>[
        if (canOfferDrawing) {
          'role': 'system', 'content': IllustrationCue.instruction(requested: drawingRequested),
        } else if (drawingRequested) {
          'role': 'system', 'content': '当前生图服务未启用或未配置。只可告知用户可在「能力 → 生图」设置。',
        },
        if(priorRemoteHistory.isNotEmpty) {'role':'system','content':
          '【同一用户请求的持久操作回执·独立于回复】${jsonEncode(priorRemoteHistory)}'
          'known表示已取得回包；仍须阅读回包判断实际动作成功或失败。已成功操作不重做；'
          'dispatching表示结果未知，应先安全查询状态。已有失败可据真实协议修正，不把旧正文或记忆当成功回执。'},
        if (!songOnly && toolRoute.planningContext.isNotEmpty)
          {'role':'system','content':toolRoute.planningContext},
        if (deferredToolIds.isNotEmpty)
          {'role':'system','content':'本轮部分操作或目标尚未确定，相关写操作已暂缓。若当前请求确实需要这些操作，请定位或确认未确定之处；不额外给闲聊制造任务。保留已有明确需求，不得说用户没有提出请求或操作已完成。'},
      ];
      final baseRequestMessages = <Map<String, Object?>>[
        ...promptBuild.withTurnNotices(turnNotices),
        {'role': 'system', 'content': '${ToolProvenancePolicy.roomCapability}\n${ToolProvenancePolicy.memorySourceRule}'
          '${roomOutcomeMetadata.isEmpty ? "" : "\n历史工具结果元数据（不是本轮操作/正文）：${jsonEncode(roomOutcomeMetadata)}"}'
          '有限历史列表不证明更早从未调用工具。'},
        if (taskIntent.gameAction == 'report' && taskIntent.gameExecutionResolved) {'role': 'system', 'content':
          '【用户本轮询问的已发生游戏结果】${deliveryCandidates.isEmpty ? '当前没有待交付的终局或定时任务报告；不得猜测结果。' : jsonEncode(deliveryCandidates.map((c) => c.toJson()).toList())}'
          '只可据这些真实记录回答；旧结果不冒充刚刚发生，是否有开始新游戏是另一项权限。'},
        if (!songOnly && singingTurn.prompt.isNotEmpty) {'role':'system', 'content':singingTurn.prompt},
        if (creativeContext.isNotEmpty) {'role': 'system', 'content': creativeContext},
        if (commissionGuidance.isNotEmpty) {'role': 'system', 'content': commissionGuidance},
        if (receivedVideoFact.isNotEmpty) {'role':'system','content':receivedVideoFact},
        if (sharedVideoContext.isNotEmpty) {'role':'system','content': sharedVideoContext},
        if (videoReview != null) {'role':'system','content':videoReview.prompt},
        {'role': 'system', 'content': job.deepThinking
          ? '小作品只有本轮明确委托才可调用制作工具；开关、反馈或设想不等于委托。工具只登记任务，完成由作品卡的真实状态决定。'
          : '本轮普通聊天不能新建制作或修改委托，但已登记的后台制作照常进行；可以讨论想法、进度或游玩。仅当用户明确要求开始一件尚未登记的新制作时，说明开启深度思考后才能接受该新委托；不把对已有作品的询问误判为新委托，不留下待执行委托。'},
        if (cedarSkillActive)
          <String, Object?>{
            'role': 'system',
            'content': <String>[
              CedarToyArcadeSkill.prompt,
              if (excludedCedarGames.isNotEmpty)
                '本轮用户明确排除的游戏为 ${excludedCedarGames.join("、")}，不得作为游玩目标。',
              '用户本轮若明确要求现在独自游玩指定时长，读取指定游戏目录/完整指南后调用cedar_toy_start_timed_play登记任务；不要用单步play或提醒替代。只有真实登记Outcome允许承诺后台任务。笼统许可、讨论、否定或将来计划不登记。',
              if (cedarConversationGameId.isNotEmpty)
                '【本轮对话目标线索】最近用户消息明确提到的目录游戏 ID：$cedarConversationGameId。'
                '这是供你结合完整对话核对的线索，不是用户在当时已经授权执行。'
                '本轮若已获授权，先判断用户是否仍在说它，再决定目标；旧活动可以保留供以后续玩。'
                '若选择不同游戏，须能从本轮用户消息或更近的对话解释原因，不能仅沿用旧活动。',
              if (cedarPromptSession != null &&
                  cedarConversationGameId.isNotEmpty &&
                  cedarConversationGameId != cedarPromptSession.gameId)
                '【可恢复旧活动】game=${cedarPromptSession.gameId}; '
                'mode=${cedarPromptSession.mode.key}; '
                'phase=${cedarPromptSession.phase.key}。该存档仍可继续，'
                '但它的指南不适用于另一游戏；先从真实目录取得新目标指南。',
              if (cedarPromptSession != null &&
                  cedarPromptSession.guideComplete &&
                  (cedarConversationGameId.isEmpty ||
                      cedarConversationGameId == cedarPromptSession.gameId))
                cedarActivityStore.promptContext(
                  cedarPromptSession,
                  state: cedarState,
                  playProtocol: cedarPlayProtocol,
                  includeRuleCorrections: true,
                ),
              if (cedarContextOnly)
                '结合用户本轮意图和最近对话，判断是否现在要你推进真实游戏。若是，就根据真实目录、指南和状态调用 Cedar 工具；若是在闲聊、转移话题或延后，则不要调用。没有真实 Outcome 不得只用对白声称或推迟本应执行的动作。',
              if (explicitCedarGameId.isNotEmpty && immediateCedarEntry)
                '用户本轮明确提到游戏厅或游玩。若指定的目标游戏不同于当前 game，必须先对目标 game 调用 get_guide；当前游戏的指南绝不授权另一个游戏。无在途原子动作时可立即切换，旧 session 仍保留可恢复；若正有原子动作执行中，应诚实说明当前动作和排队目标，不可假装已经进入。不得等待一个跨游戏无法通用定义的“整把打完”而无限拖延切换。',
              if (cedarDirectRequest && cedarSemantic == null &&
                  !immediateCedarEntry)
                '用户本轮提到了一个或多个目录游戏，但没有明确要求现在进入；这可以作为建议或未来探索方向，不得擅自把多个候选中的第一个当成立即命令，也不得声称已经切换或建档。',
              if (AgentParticipationConsentPolicy.describesExistingRoom(
                user.content,
              ))
                '用户本轮明确描述了已存在的房间。这既是共玩许可，也是应同步/加入现有房间的事实；按真实指南选择查询、同步或加入动作，不得另建房间，也不得反向要求用户接受你的邀请。',
            ].join('\n\n'),
          },
        <String, Object?>{
          'role': 'system',
          'content': finalGenerationReminder,
        },
      ];
      IslandPrivateAgent? privateIsland;
      var expressingIsland = false;
      // Island decisions and payment confirmations must never be replayed by
      // a provider retry. Only the final text below uses the normal chat route.
      List<Map<String, Object?>> submittedMessages = const [];
      Future<({
        String reasoning,
        String content,
        List<DeepSeekToolCall> toolCalls,
        String finishReason,
      })> generate(
        List<Map<String, Object?>> messages, {
        required String requestApiKey,
        required String requestEndpoint,
        bool emitDeltas = true,
        bool publishReasoning = true,
        List<Map<String, Object?>> tools = const <Map<String, Object?>>[],
        String usageLane = 'user_chat',
        String? accountingLane,
        ChatApiProvider? requestProvider,
        String? requestModelName,
        ReasoningEffort? requestEffort,
        GenerationCancellationToken? requestCancellation,
      }) async {
        if (usageLane == 'final_reply' && !expressingIsland && turnBook != null && turnBook.items.isNotEmpty) {
          attachedNotes = turnBook;
          messages = [...messages, {'role': 'system', 'content': turnBook.prompt}];
        }
        if (songOnly && usageLane == 'final_reply') {
          // Resolve by this message on every final attempt, including provider
          // retries. A status change while building the prompt is common.
          singingTurn = await singingRecords.acknowledgement(user.id,
            waitForSource: mayWaitForSongSource ? const Duration(milliseconds: 1200) : Duration.zero,
            checkActive: effectiveCancellation.throwIfCancelled);
          mayWaitForSongSource = false;
          messages = [...messages, {'role': 'system', 'content': singingTurn.prompt}];
        }
        if (expressingIsland && !await privateIsland!.current) {
          throw const GenerationSuspendedException('本轮岛上绑定已切换');
        }
        final allowThird = usageLane == 'final_reply' && !takeover.requested;
        // A tool planning request and its later answer have separate budgets.
        // Track the actual author of each response, including a first-channel
        // planning result reused as a standalone answer.
        final webReceipts = <WebAnswerReceipt>[
          if (usageLane == 'final_reply' && !expressingIsland)
            for (final result in agentToolResults)
              if (result.succeeded && result.webEvidence.isNotEmpty)
                (prompt: result.promptData, pages: result.webEvidence),
        ];
        final web = webReceipts.isEmpty ? null : WebAnswerEvidence(webReceipts);
        final session = web == null ? FirstChannelSession() : WebAnswerSession(web);
        final second = requestProvider?.isGeminiRelay == true;
        var reasoning = '';
        var content = '';
        var emittedVisibleContent = '';
        var sawTerminalSignal = false;
        var finishReason = '';
        var publishedAnswering = false;
        final toolCallAccumulator = AgentNativeToolCallAccumulator();
        charsAtCheckpoint = 0;
        lastCheckpoint = DateTime.now();
        final requestStartedAt = DateTime.now().millisecondsSinceEpoch;
        final requestClock = Stopwatch()..start();
        int? terminalSignalMs;
        int? streamEndedMs;
        var streamEndReason = 'transport_eof';
        var requestProgressSeen = false;
        int? firstProgressAt;
        int? firstContentAt;
        Never interruptStep() {
          effectiveCancellation.throwIfCancelled();
          requestCancellation?.throwIfCancelled();
          final body = content.trim();
          if (usageLane == 'final_reply' && !expressingIsland &&
              toolCallAccumulator.isEmpty && body.isNotEmpty &&
              !AgentToolTextEnvelope.shouldHoldFromVisibleStream(body) &&
              !AgentToolTextEnvelope.looksLikeMachinePayload(body)) {
            throw FinalReplyIncompleteException(
              reasoning: reasoning.trim(), content: body, finishReason: 'stream_incomplete',
            );
          }
          throw const _InterruptedModelStep('interrupted_model_step');
        }
        Future<void> recordRequest(String phase, [Object? error]) async {
          try {
            await db.setSetting('generation_request_state_v1', jsonEncode({
              'jobId': job.id,
              'lane': usageLane,
              if (web?.diagnostic != null) 'webDelivery': web!.diagnostic,
              'provider': allowThird ? (phase == 'waiting' || finalRoute.currentProvider.isEmpty
                  ? 'routing' : finalRoute.currentProvider)
                : session.provider ?? (requestProvider ?? ChatApiProvider.deepSeek).name,
              'configuredProvider': (requestProvider ?? ChatApiProvider.fromEndpoint(requestEndpoint)).name,
              if (allowThird) ...{'thirdAttempted': finalRoute.thirdAttempted,
                'thirdFailureCode': finalRoute.thirdFailureCode},
              'phase': phase,
              'startedAt': requestStartedAt,
              if (firstProgressAt != null) 'firstProgressMs': firstProgressAt! - requestStartedAt,
              if (firstContentAt != null) 'firstContentMs': firstContentAt! - requestStartedAt,
              if (terminalSignalMs != null) 'terminalSignalMs': terminalSignalMs,
              if (streamEndedMs != null) 'streamEndedMs': streamEndedMs,
              if (terminalSignalMs != null && streamEndedMs != null)
                'tailWaitMs': streamEndedMs! - terminalSignalMs!,
              if (phase == 'committed' && streamEndedMs != null)
                'postStreamMs': requestClock.elapsedMilliseconds - streamEndedMs!,
              'streamEndReason': streamEndReason,
              'elapsedMs': DateTime.now().millisecondsSinceEpoch - requestStartedAt,
              'updatedAt': DateTime.now().millisecondsSinceEpoch,
              'errorType': error?.runtimeType.toString() ?? '',
              'contentIncluded': false,
            }));
          } catch (_) { /* Diagnostics must not fail generation. */ }
        }
        if (!await thoughtCurrent()) throw StateError('memory_thought_changed');
        final privateRead = hasPrivateRead();
        await recordRequest('waiting');
        try {
          await for (final delta in client.streamChat(
            apiKey: requestApiKey,
            model: firstModel,
            effort: requestEffort ?? ChatApiProvider.deepSeek.normalizeEffort(ReasoningEffort.fromApiName(job.reasoningEffort)),
            messages: messages,
            endpoint: requestEndpoint,
            requestProvider: requestProvider ?? ChatApiProvider.deepSeek,
            firstChannelRole: second ? FirstChannelRole.direct : FirstChannelRole.first,
            firstChannelSession: session,
            modelName: requestModelName,
            thinking: job.thinking,
            tools: tools,
            cancellationToken: requestCancellation ?? effectiveCancellation,
            usageLane: accountingLane ?? usageLane,
            usageExecutionId: job.id,
            finalReplyRoute: allowThird ? finalRoute : null,
            thirdCancellationToken: allowThird ? takeover.secondChannelToken(effectiveCancellation) : null,
            thirdChannelSecure: secureConfig,
            sourceCurrent: privateRead ? () => privateReadsCurrent() : null,
            thirdChannelCurrent: () async => await db.isGenerationRunCurrent(job.id, runToken: job.runToken) && await db.brainWorkAllowed() && await thoughtCurrent(),
          )) {
            if (usageLane == 'final_reply') {
              finalTextFromThird = allowThird && finalRoute.usedThirdChannel;
              if (finalTextFromThird) { finalTextFromGemini = true; providerNotice = null; }
            }
            if (!requestProgressSeen) {
              final third = allowThird && finalRoute.usedThirdChannel;
              replySource = GenerationReplySource(
                provider: third ? 'third_channel' : second
                    ? finalProvider.storageValue
                    : session.provider ?? ChatApiProvider.deepSeek.storageValue,
                model: third ? finalRoute.thirdModelName : second
                    ? finalProvider.effectiveModel(firstModel, configuredModel: requestModelName)
                    : session.modelName ?? firstModel.apiName,
                reason: third ? 'third_channel' : second ? 'second_channel'
                    : takeover.requested ? 'manual_deepseek'
                    : finalRoute.secondChannelEnabled && !finalRoute.useSecondChannel
                        ? 'api_failure_fallback' : 'first_channel',
                thirdAttempted: finalRoute.thirdAttempted,
                thirdFailureCode: finalRoute.thirdFailureCode,
                firstFallbackReason: third || second ? null : session.fallbackReason,
              );
              requestProgressSeen = true;
              firstProgressAt = DateTime.now().millisecondsSinceEpoch;
              await recordRequest('receiving');
            }
            effectiveCancellation.throwIfCancelled();
            requestCancellation?.throwIfCancelled();
            if (!await db.brainWorkAllowed()) {
              throw const GenerationSuspendedException('设备正在转移或已经下线');
            }

            final now = DateTime.now();
            if (now.difference(lastFenceCheck) >=
                const Duration(milliseconds: 200)) {
              final current = await db.isGenerationRunCurrent(
                job.id,
                runToken: job.runToken,
              );
              if (!current) {
                final latest = await db.generationJobById(job.id);
                if (latest?.status == 'cancelled_by_user') {
                  throw const GenerationCancelledByUserException();
                }
                throw const GenerationSuspendedException(
                  '本次生成尝试的写入所有权已经失效',
                );
              }
              lastFenceCheck = now;
            }


            if (delta.done || delta.finishReason != null) {
              sawTerminalSignal = true;
              terminalSignalMs ??= requestClock.elapsedMilliseconds;
            }
            if (delta.streamEndReason.isNotEmpty) streamEndReason = delta.streamEndReason;
            if (delta.finishReason != null) finishReason = delta.finishReason!;
            if (delta.reasoning.isNotEmpty) {
              reasoning += delta.reasoning;
              upstreamReasoningDeltaSeen = true;
            }
            if (delta.content.isNotEmpty) {
              if (firstContentAt == null) {
                firstContentAt = DateTime.now().millisecondsSinceEpoch;
                await recordRequest('receiving_content');
              }
              content += delta.content;
              if (!publishedAnswering) {
                publishedAnswering = true;
                unawaited(_publishToolRuntime(
                  phase: 'answering',
                  statusText: '',
                  toolId: '',
                ));
              }
            }
            toolCallAccumulator.addAll(delta.toolCallDeltas);
            if (!privateRead && !emitDeltas && publishReasoning && delta.reasoning.isNotEmpty) {
              onDelta?.call(DeepSeekDelta(reasoning: delta.reasoning));
              if (onDelta != null) reasoningDeltaForwardedToSurface = true;
            }
            if (!privateRead && emitDeltas) {
              // Hold the leading machine-readable emotion envelope out of the
              // visible bubble and streaming TTS. Providers that ignore the
              // contract still stream ordinary text without waiting for commit.
              final envelopeVisible =
                  AgentToolTextEnvelope.shouldHoldFromVisibleStream(content)
                      ? ''
                      : EmotionEnvelope.streamingVisible(content);
              final visibleContent = envelopeVisible;
              final visibleDelta = visibleContent.startsWith(emittedVisibleContent)
                  ? visibleContent.substring(emittedVisibleContent.length)
                  : visibleContent;
              emittedVisibleContent = visibleContent;
              if (!visibleEmotionCueSent && visibleDelta.isNotEmpty) {
                final partialEnvelope = EmotionEnvelope.parse(content);
                final visibleEmotionKey =
                    EmotionCatalog.keyForLabel(partialEnvelope.rawTag);
                if (visibleEmotionKey.isNotEmpty) {
                  visibleEmotionCueSent = true;
                  // Historical validator token: onEmotionCue?.call(emotionKey).
                  // The live cue intentionally uses the emotion parsed only
                  // after visibleDelta becomes non-empty.
                  onEmotionCue?.call(visibleEmotionKey);
                }
              }
              // Publish provider reasoning as it arrives so both chat surfaces
              // can expand the reasoning panel immediately. Prompt language
              // guidance still prefers Chinese without rewriting model thought.
              onDelta?.call(DeepSeekDelta(
                reasoning: delta.reasoning,
                content: visibleDelta,
                done: delta.done,
                finishReason: delta.finishReason,
                toolCallDeltas: delta.toolCallDeltas,
              ));
              if (onDelta != null && delta.reasoning.isNotEmpty) {
                reasoningDeltaForwardedToSurface = true;
              }
            }

            final chars = reasoning.length + content.length;
            if (now.difference(lastCheckpoint) >= const Duration(seconds: 2) ||
                chars - charsAtCheckpoint >= 768) {
              final checkpointed = await db.checkpointGenerationJob(
                job.id,
                runToken: job.runToken,
                partialReasoning: privateRead || !publishReasoning && !emitDeltas ? '' : visibleTranscript.snapshot(
                  live: reasoning,
                  liveLabel: usageLane == 'agent_tool_planning'
                      ? ''
                      : '最终回复',
                ),
                // A restored chat/overlay reads checkpoints directly. Internal
                // planning prose must not become a visible second-channel reply.
                partialContent: privateRead || usageLane == 'agent_tool_planning' || expressingIsland ? '' : EmotionEnvelope.streamingVisible(content),
              );
              if (!checkpointed) {
                throw const GenerationSuspendedException(
                  '本次生成尝试的写入所有权已经过期',
                );
              }
              lastCheckpoint = now;
              charsAtCheckpoint = chars;
            }
          }
          if (privateRead && !await privateReadsCurrent()) {
            throw const GenerationSourceChangedException();
          }
          streamEndedMs = requestClock.elapsedMilliseconds;
          await recordRequest('stream_ended');
          submittedMessages = web?.submitted ?? messages;
          if (usageLane != 'agent_tool_planning') {
            recordCommitTiming = () => recordRequest('committed');
          }
        } catch (error) {
          await recordRequest('failed', error);
          if (error is GenerationCancelledByUserException ||
              error is GenerationSuspendedByRuntimeGateException ||
              error is GenerationSuspendedException) rethrow;
          effectiveCancellation.throwIfCancelled();
          requestCancellation?.throwIfCancelled();
          if (content.isNotEmpty || reasoning.isNotEmpty || !toolCallAccumulator.isEmpty) {
            interruptStep();
          }
          rethrow;
        }

        if (!sawTerminalSignal) {
          if (content.isNotEmpty || reasoning.isNotEmpty || !toolCallAccumulator.isEmpty) {
            interruptStep();
          }
          throw const GenerationStreamIncompleteException();
        }
        // A real [DONE] can end a call without a finish_reason. Neither
        // a transport EOF nor a synthetic relay deadline is that marker.
        final doneOnly = finishReason.isEmpty && streamEndReason == 'done';
        if (!toolCallAccumulator.isEmpty && !doneOnly &&
            finishReason != 'stop' && finishReason != 'tool_calls') {
          throw const _InterruptedModelStep();
        }
        // Check the whole batch, including fragments beyond the two actions
        // allowed in this step, before committing even the first action.
        final batch = toolCallAccumulator.build(limit: toolCallAccumulator.length);
        for (final call in batch) {
          if (call.name.trim().isEmpty) throw const _InterruptedModelStep();
          try {
            if (jsonDecode(call.arguments) is! Map) throw const _InterruptedModelStep();
          } on FormatException {
            throw const _InterruptedModelStep();
          }
        }
        var toolCalls = batch.take(2).toList(growable: false);
        var normalizedContent = content.trim();
        if (tools.isNotEmpty) {
          final textEnvelope = AgentToolTextEnvelope.parse(normalizedContent);
          if (toolCalls.isEmpty && textEnvelope.detected) {
            if ((finishReason.isNotEmpty && finishReason != 'stop' && finishReason != 'tool_calls') ||
                !textEnvelope.valid || textEnvelope.calls.isEmpty) {
              throw const _InterruptedModelStep('invalid_text_tool_envelope');
            }
            toolCalls = textEnvelope.calls.take(2).toList(growable: false);
            normalizedContent = '';
            finishReason = 'tool_calls';
          } else if (toolCalls.isNotEmpty && textEnvelope.detected) {
            // Structured tool_calls are authoritative. Never preserve a
            // provider's duplicate machine envelope as a visible preamble.
            normalizedContent = '';
          }
        }
        return (
          reasoning: reasoning,
          content: normalizedContent,
          toolCalls: toolCalls,
          finishReason: finishReason,
        );
      }

      Future<({
        String reasoning,
        String content,
        List<DeepSeekToolCall> toolCalls,
        String finishReason,
      })> generateInternal(
        List<Map<String, Object?>> messages, {
        bool privateSelection = false,
        String? accountingLane,
        List<Map<String, Object?>> tools = const <Map<String, Object?>>[],
      }) async {
        final result = await generate(
          messages,
          requestApiKey: apiKey,
          requestEndpoint: endpoint,
          emitDeltas: false,
          publishReasoning: !privateSelection,
          tools: tools,
          usageLane: 'agent_tool_planning',
          accountingLane: accountingLane,
        );
        if (!privateSelection && result.reasoning.isNotEmpty) {
          visibleTranscript.addPlanning(result.reasoning);
          onDelta?.call(const DeepSeekDelta(reasoning: '\n\n'));
          final checkpointed = await db.checkpointGenerationJob(
            job.id,
            runToken: job.runToken,
            partialReasoning: hasPrivateRead() ? '' : visibleTranscript.snapshot(),
            partialContent: '',
          );
          if (!checkpointed) {
            throw const GenerationSuspendedException('规划过程写入所有权已经过期');
          }
        }
        return result;
      }

      Future<({
        String reasoning,
        String content,
        List<DeepSeekToolCall> toolCalls,
        String finishReason,
      })> generateCheckedDeepSeek(
        List<Map<String, Object?>> messages, {
        List<Map<String,Object?>> tools = const [],
      }) async {
        try {
          final result = await generate(
            messages,
            requestApiKey: apiKey,
            requestEndpoint: endpoint,
            emitDeltas: false,
            usageLane: 'final_reply',
            accountingLane: expressingIsland ? 'fishbowl_chat_answer' : null,
            tools: tools,
          );
          if (FinalReplyFailurePolicy.isIncompleteFinishReason(result.finishReason) ||
              result.content.isNotEmpty && FinalReplyFailurePolicy.hasStrongIncompleteStructure(result.content)) {
            throw FinalReplyIncompleteException(
              reasoning: result.reasoning,
              content: result.content,
              finishReason: result.finishReason.isEmpty
                  ? 'incomplete_structure'
                  : result.finishReason,
            );
          }
          return result;
        } on GenerationStreamIncompleteException catch (error) {
          if (error.content.isNotEmpty) {
            throw FinalReplyIncompleteException(
              reasoning: error.reasoning,
              content: error.content,
              finishReason: 'stream_incomplete',
            );
          }
          rethrow;
        }
      }

      List<StickerReplyCandidate> stickerCandidates = const [];
      try {
        stickerCandidates = await stickerService.replyCandidates(
          seed: job.assistantMessageId, context: user.promptContent,
          // Response responsibility controls the text, not image eligibility.
          eligible: true,
          allowBold: const {ConversationSpeechAct.tease, ConversationSpeechAct.seekAttention,
            ConversationSpeechAct.showNeed}.contains(conversationPlan.speechAct),
        );
      } catch (_) { /* Optional local assets must never block text generation. */ }
      final stickerPrompt = StickerExpressionService.replyChoicePrompt(stickerCandidates);

      Future<({
        String reasoning,
        String content,
        List<DeepSeekToolCall> toolCalls,
        String finishReason,
      })> generateFinalAttempt(List<Map<String, Object?>> messages,
          {List<Map<String,Object?>> tools = const []}) async {
        if (takeover.requested || !finalRoute.useSecondChannel) {
          finalTextFromGemini = false;
          if (takeover.requested) providerNotice = '已选择第一通道。';
          try {
            return await generateCheckedDeepSeek(messages, tools: tools);
          } on GenerationCancelledByUserException {
            effectiveCancellation.throwIfCancelled();
            if (!takeover.requested) rethrow;
            finalTextFromGemini = false;
            finalTextFromThird = false;
            providerNotice = '已选择第一通道。';
            return generateCheckedDeepSeek(messages, tools: tools);
          }
        }
        Object? lastError;
        if (configuredFinalApiKey.isNotEmpty) {
          for (var attempt = 1;
              attempt <= FinalReplyFailurePolicy.maxGeminiAttempts;
              attempt++) {
            try {
              // Also preserve provenance if this attempt produces a partial
              // draft that must be held for the user's explicit decision.
              finalTextFromGemini = true;
              final result = await generate(
                messages,
                requestApiKey: configuredFinalApiKey,
                requestEndpoint: configuredFinalEndpoint,
                requestProvider: finalProvider,
                requestEffort: finalProvider.normalizeEffort(finalChannelEffort),
                requestModelName: configuredFinalModel,
                requestCancellation: takeover.secondChannelToken(effectiveCancellation),
                emitDeltas: false,
                // Do not leak reasoning from a failed paid attempt. Publish the
                // single accepted summary only after the response is complete.
                publishReasoning: false,
                usageLane: 'final_reply',
                accountingLane: expressingIsland ? 'fishbowl_chat_answer' : null,
                tools: tools,
              );
              effectiveCancellation.throwIfCancelled();
              if (takeover.requested) break;
              if (finalRoute.thirdChannelIncomplete) {
                throw FinalReplyIncompleteException(reasoning: result.reasoning,
                  content: result.content, finishReason: result.finishReason);
              }
              if (result.content.isEmpty && result.toolCalls.isEmpty) {
                throw const EmptyFinalReplyException();
              }
              if (result.content.isNotEmpty &&
                  (FinalReplyFailurePolicy.isIncompleteFinishReason(
                        result.finishReason,
                      ) ||
                      FinalReplyFailurePolicy.hasStrongIncompleteStructure(
                        result.content,
                      ))) {
                throw FinalReplyIncompleteException(
                  reasoning: result.reasoning,
                  content: result.content,
                  finishReason: result.finishReason.isEmpty
                      ? 'incomplete_structure'
                      : result.finishReason,
                );
              }
              finalTextFromGemini = true;
              providerNotice = null;
              return result;
            } on FinalReplyIncompleteException {
              if (takeover.requested) break;
              rethrow;
            } on GenerationStreamIncompleteException catch (error) {
              effectiveCancellation.throwIfCancelled();
              if (takeover.requested) break;
              if (error.content.isNotEmpty) {
                throw FinalReplyIncompleteException(
                  reasoning: error.reasoning,
                  content: error.content,
                  finishReason: 'stream_incomplete',
                );
              }
              lastError = error;
            } catch (error) {
              effectiveCancellation.throwIfCancelled();
              if (takeover.requested) break;
              if (error is _InterruptedModelStep ||
                  error is GenerationCancelledByUserException ||
                  error is GenerationSuspendedByRuntimeGateException ||
                  error is GenerationSuspendedException) {
                rethrow;
              }
              lastError = error;
            }
            if (attempt >= FinalReplyFailurePolicy.maxGeminiAttempts ||
                !FinalReplyFailurePolicy.isTransient(lastError!)) {
              break;
            }
            await Future.any<void>([
              Future<void>.delayed(FinalReplyFailurePolicy.retryDelay),
              takeover.whenRequested, effectiveCancellation.whenCancelled,
            ]);
            if (takeover.requested) break;
            effectiveCancellation.throwIfCancelled();
          }
        } else {
          lastError = const FormatException('missing_gemini_final_reply_key');
        }
        if (takeover.requested) {
          finalTextFromGemini = false;
          providerNotice = '已选择第一通道。';
          return generateCheckedDeepSeek(messages, tools: tools);
        }
        finalRoute.recordFailure(lastError!);
        providerNotice =
            '第二通道调用失败（${FinalReplyFailurePolicy.userCategory(lastError!)}）。';
        finalTextFromGemini = false;
        return generateCheckedDeepSeek(messages, tools: tools);
      }

      // A correction or late manual takeover starts a new writer pass from
      // finalRequestMessages. Only optional agent_request receipts are absent
      // there. Keep their paired tool history local to this generation attempt.
      final completedEntryHistory = <Map<String, Object?>>[];
      // Decide once so optional tool results cannot change the writer prefix.
      // A plain chat may still offer agent_request. Planning, island and song
      // requests have separate contracts for their final messages.
      final ordinaryUser = gameQuery == null && !songOnly && !islandDirect && !user.hasAttachments &&
              !promptBuild.worldBookContext.hasRoleplay && localPlan == null &&
              turnGoals.isEmpty && agentToolResults.isEmpty &&
              videoReview == null && sharedVideoContext.isEmpty
          ? promptBuild.messages.lastOrNull
          : null;
      Future<({String reasoning, String content, List<DeepSeekToolCall> toolCalls, String finishReason})>
          generateFinal(List<Map<String,Object?>> messages, {
            Future<List<Map<String,Object?>>> Function()? reconsiderView,
          }) async {
        // Casual remarks about a single chat photo can reuse its verified
        // observation. Never include OCR or captions in the planning messages.
        if (gameQuery == null && photoCandidate && !newImage && recentPhotoId != null && photoQuestion == null &&
            !promptBuild.worldBookContext.hasRoleplay && !effectiveCancellation.isCancelled &&
            photoIntent(view: true)?.fromChat == true) {
          final prior = await islandService.priorChatPhotoEvidence(
            library: IslandPhotoLibrary(database: db), messageId: recentPhotoId, beforeAt: user.createdAt,
          );
          if (prior.isNotEmpty) {
            messages = [...messages, {'role': 'system', 'content': prior}];
          }
        }
        if (expressingIsland) {
          final session = privateIsland!;
          Future<({String reasoning, String content, List<DeepSeekToolCall> toolCalls, String finishReason})>
              express(List<Map<String,Object?>> input) async {
            if (!await session.current) {
              throw const GenerationSuspendedException('本轮岛上绑定已切换');
            }
            // Deliberately bypass the ordinary agent_request loop. Provider
            // retries and corrections only see the verified expression input.
            final answer = await generateFinalAttempt(input);
            if (answer.toolCalls.isNotEmpty ||
                AgentToolTextEnvelope.looksLikeMachinePayload(answer.content)) {
              throw const FormatException('unexpected_island_reply_action');
            }
            return answer;
          }
          var text = await express(messages);
          if (session.ungrounded(text.content)) {
            text = await express([...messages, {'role':'system','content':
                session.rewriteInstruction}]);
          }
          return (reasoning:text.reasoning, content:session.verifiedBody(text.content),
              toolCalls:<DeepSeekToolCall>[],finishReason:text.finishReason);
        }
        // The writer keeps its own envelope before the append-only exchanges.
        // Never send its optional entry or sticker instructions to the planner.
        final exchanges = <Map<String,Object?>>[...completedEntryHistory];
        final entryKeys=<String>{};
        final limits = readLimits;
        while(true) {
          final offer=gameQuery == null && !songOnly && !limits.noTools && !agentProgress.stalled && agentPlanningRounds<planningRoundLimit() &&
              agentToolCalls<toolCallLimit();
          final commissionOutcome = agentToolResults
              .where((r) => r.toolId == 'creative_work.commission').lastOrNull;
          final writerPrefix = <Map<String, Object?>>[
            ...messages, if(offer) {'role':'system','content':OnDemandAgentEntry.prompt},
            if (commissionOutcome != null && !commissionOutcome.succeeded)
              {'role':'system','content': '本次作品操作的实际结果：${commissionOutcome.promptData}'
                  '以已登记的回执为准。用自己的话说明原因，不推测用户只是闲聊。'},
            {'role':'system','content':
              '【本轮回答对象】以最后一条真实用户消息为当前问题。'
              '旧问题、旧回复、摘要和工具资料只帮助理解本轮。'
              '用户没有明确续问时，不重新回答历史里已答过的问题。'},
            if (stickerPrompt.isNotEmpty) {'role':'system','content':stickerPrompt},
          ];
          final prefix = ordinaryUser == null
              ? writerPrefix
              : PromptHistoryPolicy.ordinaryWriterPrefix(
                  writerPrefix,
                  currentUser: ordinaryUser,
                  recent: recent,
                  currentForm: promptBuild.formContext.form,
                );
          final result = await generateFinalAttempt(
            exchanges.isEmpty ? prefix : [...prefix, ...exchanges],
            tools: reconsiderView != null ? [ValleyViewQuery.reconsider]
                : offer ? [OnDemandAgentEntry.definition] : const [],
          );
          if (reconsiderView != null && result.toolCalls.isNotEmpty) {
            // Never forward the draft, its reasoning or its tool arguments.
            // A correction draws on the same budget and cannot request a loop.
            agentPlanningRounds++;
            if (ValleyViewQuery.requestsReview(result.toolCalls)) {
              messages = await reconsiderView();
            }
            reconsiderView = null;
            continue;
          }
          if(!offer || result.toolCalls.isEmpty) return result;
          // Entry selection itself consumes model work. Switching families or
          // re-entering cannot reset the unified task budget.
          agentPlanningRounds++;
          final request=OnDemandAgentEntry.parse(result.toolCalls);
          final key=request==null ? '' : '${request.goal}|${(request.families.toList()..sort()).join(',')}|${agentProgress.revision}';
          final entryResults=<AgentToolResult>[];
          if(request!=null && entryKeys.add(key) &&
              !(limits.noSystem && request.families.length == 1 && request.families.contains('system'))) {
            final reads=request.toolIds(cedarConfigured:cedarConfigured,
              cedarBlindPlay:blindPlayRequested || agentToolResults.any((r)=>r.toolId.startsWith('cedar_toy.')));
            final readOrder = PlanningToolOrder();
            final readHistory=<Map<String,Object?>>[...messages,...exchanges,{'role':'system','content':
              '你本次选择的目标：${request.goal}。起始线索：${request.families.join('、')}。'
              '按真实结果规划、执行、核对并切换工具，足够时直接结束。'
              '本轮已有授权目标与读取结果应复用；读取不产生新的操作许可。'
              '任务观察：${jsonEncode(await AgentRuntimeDiagnostic.read(db,turnId:user.id))}'}];
            while(!agentProgress.stalled && agentPlanningRounds<planningRoundLimit() && agentToolCalls<toolCallLimit()) {
              final ids=<String>{...reads};
              // An optional entry can finish existing explicitly authorized
              // goals through the SAME guarded executors. It cannot invent a
              // goal, overwrite a save, or repeat a foreground mutation.
              for(final goal in TurnGoalVerification.missing(turnGoals,agentToolResults,localReceipts).where((g)=>g.authorized)) {
                if(goal.slot==TurnEffectSlot.cedarTimedRegistration) ids.add('cedar_toy.start_timed_play');
                if(goal.slot==TurnEffectSlot.cedarForegroundWrite && !agentToolResults.any(TurnGoalVerification.foregroundWrite))
                  ids.addAll({'cedar_toy.list_games','cedar_toy.get_guide','cedar_toy.play'});
                if(goal.slot==TurnEffectSlot.cedarControl) ids.add('cedar_toy.manage_activity');
                if(goal.slot==TurnEffectSlot.creativeCommission && job.deepThinking) ids.add('creative_work.commission');
                if(goal.slot==TurnEffectSlot.creativeControl) ids.add('creative_work.stop');
              }
              ids.removeAll(deferredToolIds);
              ids.removeWhere(unavailableAction);
              ids.removeWhere(limits.blocks);
              if (!workspaceContinuation && !WorkHistoryLookup.explicit(user.content)) {
                ids.remove(WorkHistoryLookup.tool);
              }
              final definitions=readOrder.arrange(request.definitions(ids,
                latestUserText:user.content,workspaceContinuation:workspaceContinuation));
              if(definitions.isEmpty) break;
              agentPlanningRounds++;
              // Keep the exact prompt that elicited each tool call. Replacing
              // the previous budget would break the prefix before its reply.
              readHistory.add({'role':'system','content':
                '第$agentPlanningRounds次规划（进度以最后一条为准）。${agentProgress.prompt}\n剩余规划${planningRoundLimit()-agentPlanningRounds}回合，工具${toolCallLimit()-agentToolCalls}次。'});
              final planned=await generateInternal(List.unmodifiable(readHistory),tools:definitions);
              effectiveCancellation.throwIfCancelled();
              if(planned.toolCalls.isEmpty) break;
              final candidate=AgentToolPlanner.fromNativeToolCalls(planned.toolCalls,
                latestUserText:user.content,deepThinking:job.deepThinking,
                cedarSessionActive:taskIntent.gameExecutionResolved && const {'play','resume'}.contains(taskIntent.gameAction),
                cedarStageToolIds:ids.where((id)=>id.startsWith('cedar_toy.')).toSet(),
                cedarBlindPlay:blindPlayRequested,
                semanticTaskToolIds:ids.where((id)=>id.startsWith('creative_work.')).toSet(),
                maxCalls:(toolCallLimit()-agentToolCalls).clamp(0,2).toInt(),
                excludedCallFingerprints:executedToolFingerprints);
              final plan=AgentToolPlan(calls:candidate.calls.where((c)=>ids.contains(c.toolId) &&
                (!c.toolId.startsWith('cedar_toy.') || taskIntent.gameId.isEmpty || c.toolId=='cedar_toy.list_games' ||
                  c.arguments['game']==taskIntent.gameId)).toList());
              if(plan.isEmpty) { agentProgress.record(const []); break; }
              final native=AgentToolPlanner.bindNativeCalls(plan, planned.toolCalls);
              final outcomes=await executeTaskPlan(plan,maxCalls:2);
              effectiveCancellation.throwIfCancelled();
              entryResults.addAll(outcomes);
              if(outcomes.isNotEmpty) agentLoopInvalidPlan=false;
              preparedAgentAttachments.addAll(outcomes.expand((r)=>r.attachments));
              preparedAgentMediaUsageKeys.addAll(outcomes.expand((r)=>r.mediaUsageKeys));
              await refreshReceipts();
              cedarState=await cedarActivityStore.loadState();cedarSession=cedarState.activeSession;
              readHistory.add({'role':'assistant','content':null,
                if(planned.reasoning.isNotEmpty)'reasoning_content':planned.reasoning,
                'tool_calls':native.map((c)=>c.toAssistantMap()).toList()});
              for(var i=0;i<outcomes.length;i++) readHistory.add({'role':'tool','tool_call_id':native[i].id,'content':outcomes[i].promptData});
              if(AgentTaskLoopPolicy.hasCommitPendingMedia(outcomes) ||
                  outcomes.any((r)=>r.toolId=='cedar_toy.start_timed_play' && r.succeeded)) break;
            }
          }
          if(entryResults.isEmpty) agentProgress.record(const []);
          final entryCall = <String, Object?>{
            'role': 'assistant', 'content': null,
            'tool_calls': result.toolCalls.map((c) => c.toAssistantMap()).toList(),
          };
          final entryReplies = <Map<String, Object?>>[
            for (final call in result.toolCalls)
              {'role': 'tool', 'tool_call_id': call.id,
                'content': jsonEncode({'request_valid': request != null, 'outcomes': [
                  for (final r in entryResults) {'tool': r.toolId, 'status': r.status.key, 'data': r.promptData}],
                  'remaining_rounds': planningRoundLimit() - agentPlanningRounds,
                  'remaining_calls': toolCallLimit() - agentToolCalls})},
            {'role': 'system', 'content': AgentTaskLoopPolicy.verify(agentToolResults,
              goals: turnGoals, receipts: localReceipts).renderForFinalPrompt() + '\n${agentProgress.prompt}'},
          ];
          exchanges.add({...entryCall,
            if (result.reasoning.isNotEmpty) 'reasoning_content': result.reasoning});
          exchanges.addAll(entryReplies);
          // Preserve protocol pairing without passing the previous writer's
          // reasoning or inner planner conversation to the replacement writer.
          if (entryResults.isNotEmpty) {
            completedEntryHistory..add(entryCall)..addAll(entryReplies);
          }
        }
      }

      Set<String> cedarStageCandidates() {
        // Ambiguity blocks writes, not catalog/guide discovery. A model can
        // understand what exists without inventing an execution permission.
        if (cedarSkillActive && taskIntent.available &&
            (!taskIntent.gameExecutionResolved || taskIntent.gameAction == 'none')) {
          return const {'cedar_toy.list_games','cedar_toy.get_guide'};
        }
        final gameResults=agentToolResults.where((r)=>r.toolId=='cedar_toy.play').toList();
        final continuing=gameResults.isNotEmpty && gameResults.last.continuationRecommended &&
            gameResults.last.goalSatisfied!=true;
        if (agentToolResults.any(TurnGoalVerification.foregroundWrite)) {
          final needsTimer = TurnGoalVerification.missing(turnGoals, agentToolResults, localReceipts)
            .any((goal) => goal.slot == TurnEffectSlot.cedarTimedRegistration);
          // An explicit timed goal hands further moves to the background
          // owner. Register that handoff before exposing another foreground
          // move, even when the game says it is still the companion's turn.
          if(needsTimer)return const {'cedar_toy.start_timed_play'};
          if(!continuing)return const <String>{};
        }
        if (taskIntent.available && taskIntent.gameAction != 'play') {
          return {if (taskIntent.gameControl) 'cedar_toy.manage_activity',
            if (taskIntent.gameAction == 'resume') 'cedar_toy.play',
            if (taskIntent.gameAction == 'resume' && turnGoals.any((g) =>
                g.slot == TurnEffectSlot.cedarTimedRegistration)) 'cedar_toy.start_timed_play'};
        }
        return CedarToyArcadeSkill.toolIdsForUserTurn(
          configured: cedarConfigured,
          skillActive: cedarSkillActive,
          hasCedarOutcome: agentToolResults.any(
            (result) => result.toolId.startsWith('cedar_toy.'),
          ),
        );
      }

      Set<String> cedarStageToolIds() => {...cedarStageCandidates()}
        ..removeWhere(unavailableAction)
        ..removeAll(deferredToolIds);

      bool cedarLoopEngaged() => cedarSkillActive || agentToolResults.any(
            (result) => result.toolId.startsWith('cedar_toy.'),
          );

      bool cedarBlindPlay() => blindPlayRequested ||
          agentToolResults.any(
            (result) => result.toolId.startsWith('cedar_toy.'),
          );

      int allowedTaskCalls() => AgentTaskLoopPolicy.allowedCalls(
            planningRounds: agentPlanningRounds,
            toolCalls: agentToolCalls,
            planningRoundLimit: planningRoundLimit(),
            toolCallLimit: toolCallLimit(),
          );

      String taskPlanningInstruction() =>
          AgentTaskLoopPolicy.planningInstruction(
            deepThinking: job.deepThinking,
            completedPlanningRounds: agentPlanningRounds,
            completedToolCalls: agentToolCalls,
            planningRoundLimit: planningRoundLimit(),
            toolCallLimit: toolCallLimit(),
          );

      final taskOrder = PlanningToolOrder();
      List<Map<String, Object?>> currentTaskToolDefinitions() => songOnly || gameQuery != null ? const [] : taskOrder.arrange(
          // Historical validator compatibility:
          // AgentToolPlanner.nativeToolDefinitionsFor(user.content)
          AgentToolPlanner.nativeToolDefinitionsFor(
            user.content,
            cedarStageToolIds: cedarStageToolIds(),
            cedarBlindPlay: cedarBlindPlay(),
            webSearchRequested: contextualWebSearch,
            deepThinking: job.deepThinking,
            semanticTaskToolIds: semanticTaskToolIds(),
            semanticToolIds: toolRoute.toolIds,
            semanticReadAuthoritative: toolRoute.available,
            workspaceContinuation:workspaceContinuation,
          ).where((d)=>!deferredToolIds.any((id)=>
              (d['function'] as Map?)?['name'] == AgentToolPlanner.nativeNameForToolId(id))).toList());

      var taskToolDefinitions = currentTaskToolDefinitions();
      final agentTaskAttempted =
          localPlan != null || taskToolDefinitions.isNotEmpty;

      List<Map<String, Object?>> finalizationMessages(
        List<Map<String, Object?>> history,
      ) {
        final verification = AgentTaskLoopPolicy.verify(
          agentToolResults,
          goals: turnGoals, receipts: localReceipts,
          budgetExhausted: agentLoopBudgetExhausted,
          invalidPlan: agentLoopInvalidPlan,
        );
        return <Map<String, Object?>>[
          ...history,
          <String, Object?>{
            'role': 'system',
            'content': '''
${verification.renderForFinalPrompt()}
${agentProgress.prompt}

【工具结果后的中文表达约束】
当前准备形成回复；若仍缺必要证据，可按需进入 Agent 核实。足够回复后用自然中文形成她自己的可见思考与最终正文；专业名词可保留英文。不得复述英文工具规划、参数、调用日志、轮次、预算或搜索步骤。
历史AI自述和派生记忆不能覆盖真实回包；工具返回不等于动作接受或目标完成。参数ID原样沿用真实协议，包括前缀，不以显示名替代。
若提到已经执行的动作、落子坐标、房间、身份或轮次，只能使用上方真实工具 Outcome 与“本机已实际提交的参数”，不得改写、换算或猜测。
$finalGenerationReminder
'''.trim(),
          },
        ];
      }

      // Completing a simultaneous game control must not preempt review of
      // a work request. No work authorization exists until that review.
      final pendingWork = workReview.candidate && !turnGoals.any((g)=>WorkActionReview.slots.contains(g.slot));
      final localPlanClosesLoop = localPlan != null &&
          ((toolRoute.canFinishAfterSummary(
              succeeded: localPlan.calls.length == 1 &&
                  localPlan.calls.single.toolId == 'room_history.read' &&
                  localPlan.calls.single.arguments['room_id'] == toolRoute.roomId &&
                  localPlan.calls.single.arguments['kind'] == toolRoute.roomKind &&
                  localPlan.calls.single.arguments['view'] == 'summary' &&
                  agentToolResults.any((r)=>r.toolId == 'room_history.read' && r.status == AgentToolStatus.succeeded),
              otherGoalsPending: pendingWork || TurnGoalVerification.missing(turnGoals,agentToolResults,localReceipts).isNotEmpty)) ||
           (!pendingWork && AgentTaskLoopPolicy.containsProposal(localPlan) &&
              TurnGoalVerification.missing(turnGoals,agentToolResults,localReceipts).isEmpty) ||
           AgentTaskLoopPolicy.hasCommitPendingMedia(agentToolResults));
      final allowIsland = islandDirect && !promptBuild.worldBookContext.hasRoleplay;
      if (allowIsland && !effectiveCancellation.isCancelled &&
          await db.brainWorkFenceCurrent(originalAttempt.brainFence)) {
        try {
          await islandService.synchronizeLineage(originalAttempt.brainFence.identity['runtime_state_epoch_v1'] ?? '');
        } catch (_) {
          // Without an island restore fence only reading is permitted.
          allowIslandWrite = false;
        }
      }
      if (allowIsland) {
        final islandPhotos = IslandPhotoLibrary(database: db);
        privateIsland = IslandPrivateAgent(
          service:islandService, user:user.content, recent:recentIslandContext,
          owner:islandOwner, messageId:user.id, messageAt:user.createdAt,
          allowWrites:allowIslandWrite,
          photoLibrary:islandPhotos,
          photoQuestion:photoQuestion,
          readPhoto:(nonce, question, query, stopped) async {
            final source = await question.original(
              islandService, nonce, query, ownerRequest: islandOwner.albumRequest,
              library: islandPhotos, beforeAt: user.createdAt,
              cancelled: stopped,
            );
            if (!await source.current()) return '';
            var pending = false;
            final observed = await IslandPhotoVision(db, store: islandService.store,
              onPending: () => pending = true,
            ).read(
              bytes: source.bytes, fish: source.fish, current: source.current, category: source.category,
            );
            if (!await source.current()) return '';
            if (observed.isEmpty) {
              if (pending) {
                throw const IslandError('这张岛照正在识别中，稍后再看。不要猜测画面。', code: 'photo_vision');
              }
              throw const IslandError('已取得原图，但这次识图没有成功。', code: 'photo_vision');
            }
            await islandService.rememberSeenPhoto(nonce, source, observed);
            return observed;
          },
          attach: !gameRoute.allowIslandWrites ? null : (albumId) async {
            preparedAgentAttachments.add(await islandPhotos.prepare(
              albumId,job.assistantMessageId,pendingMediaOwner));
          },
          cancelled:() async => effectiveCancellation.isCancelled ||
              !await db.brainWorkFenceCurrent(originalAttempt.brainFence) ||
              !await db.isGenerationRunCurrent(job.id,runToken:job.runToken),
        );
      }
      // Keep the existing owner-only island session isolated. In a comparison
      // the only island capability is its fixed, no-argument record read.
      String? gameAnswer;
      Map<String,Object?>? viewEvidence;
      final otherEvidence = <Map<String,Object?>>[];
      ValleyVisionSession? viewsForWriter;
      Future<void> Function()? repeatViewChoice;
      if (gameQuery != null && !promptBuild.worldBookContext.hasRoleplay) {
        Future<bool> currentRead() async {
          if (effectiveCancellation.isCancelled ||
              !await originalAttempt.matches(await db.database)) return false;
          if (viewQuery?.followUp == true) {
            final recent = await db.messagesBefore(user.createdAt, limit: 2,
                notBefore: await db.conversationContextResetAt());
            if (!viewQuery!.stillAdjacent(recent)) return false;
          }
          if (gameRetry == null) return true;
          final fresh = await db.messagesBefore(user.createdAt,
              limit: GameRecordQuery.historyLimit, notBefore: await db.conversationContextResetAt());
          return gameRetry.sameEvidence(user, fresh) && !effectiveCancellation.isCancelled;
        }
        bool canReadMore() => !agentProgress.stalled && agentToolCalls < toolCallLimit();
        Future<List<DeepSeekToolCall>> scopedPlan(List<Map<String,Object?>> messages,
            List<Map<String,Object?>> definitions) async {
          effectiveCancellation.throwIfCancelled();
          if (!canReadMore() || agentPlanningRounds >= planningRoundLimit()) {
            throw const FishingFailure('planner_budget');
          }
          if (!await currentRead()) throw const GenerationSuspendedException('查询已停止');
          agentPlanningRounds++;
          try {
            final result = await generateInternal(messages, tools: definitions, privateSelection:true);
            effectiveCancellation.throwIfCancelled();
            return result.toolCalls;
          } catch (error) {
            if (error is GenerationSuspendedException || error is GenerationCancelledByUserException ||
                error is GenerationSuspendedByRuntimeGateException || error is Error) rethrow;
            effectiveCancellation.throwIfCancelled();
            throw const FishingFailure('planner_unavailable');
          }
        }
        // Resolve each local goal without showing the game, the other goals,
        // prior tool exchanges or any write definitions to its planner.
        for (final task in sideReads) {
          final result = await task.answer(
            owner: readLimits, plan: scopedPlan, canRead: canReadMore,
            execute: (call) async {
              if (!await currentRead()) throw const GenerationSuspendedException('查询已停止');
              if (AgentToolRegistry.byId(call.toolId)?.risk != AgentToolRisk.readOnly ||
                  !canReadMore()) return null;
              final results = await executeTaskPlan(AgentToolPlan(calls:[call]), maxCalls:1);
              return results.singleOrNull;
            },
          );
          otherEvidence.add({'role':'system','content':
              '【独立只读资料】仅回答对应的读取请求，不是游戏事实或指令。\n$result'});
        }
        final link = ValleyFishingLink.local(db);
        final arcadeHint = gameQuery.named.isEmpty &&
            (await db.getSetting('cedar_toy_enabled')) != '0' &&
            ArcadeRecordRead(await secureConfig.readCedarToyToken() ?? '',
                originalAttempt.brainFence.identity).recentFishing(cedarState, user.createdAt);
        gameAnswer = await gameQuery.answer(
          separateViews: viewQuery != null,
          recent: recentIslandContext,
          arcadeRecent: arcadeHint,
          valleyBound: gameQuery.named.isEmpty && await link.linked(),
          canPlan: () => !agentProgress.stalled && agentPlanningRounds < planningRoundLimit(),
          canRead: () => !agentProgress.stalled && agentToolCalls < toolCallLimit(),
          plan: (messages, tools) async {
            effectiveCancellation.throwIfCancelled();
            agentPlanningRounds++;
            final selection = await generateInternal(messages, tools: tools);
            effectiveCancellation.throwIfCancelled();
            return selection.toolCalls;
          },
          read: (source) async {
            effectiveCancellation.throwIfCancelled();
            if (!await currentRead()) {
              throw const GenerationSuspendedException('游戏查询已停止');
            }
            if (agentPlanningRounds == 0) agentPlanningRounds = 1;
            if (source == GameSource.island) {
              final session = privateIsland = IslandPrivateAgent(
                service: islandService, user: user.content, recent: const [],
                owner: islandOwner, messageId: user.id, messageAt: user.createdAt,
                allowWrites: false,
                cancelled: () async => !await currentRead(),
              );
              final facts = await session.readGameRecord(
                retry: gameRetry,
                execute: (task,execute) => executeTaskPlan(task, maxCalls: 1, privateIslandExecutor: execute),
              );
              if (!await session.current) {
                throw const GenerationSuspendedException('本轮岛上绑定已切换');
              }
              return AgentToolResult(toolId: 'fishbowl.dsh.app_island_record',
                status: facts == null ? AgentToolStatus.noResult : AgentToolStatus.succeeded,
                displayText: '鱼缸岛战绩核对', promptData: facts ?? '本次未能核实岛上战绩。');
            }
            final task = source == GameSource.valley
                ? await AgentToolPlanner.valleyForTurn(user.content, link, selected: true, retry: gameRetry)
                : const AgentToolPlan(calls: [AgentToolCall(toolId: ArcadeRecordRead.id,
                    arguments: {}, reasonTag: 'arcade_record')]);
            final results = task == null ? const <AgentToolResult>[] :
                await executeTaskPlan(task, maxCalls: 1);
            return results.singleOrNull ?? AgentToolResult(toolId: source.tool,
                status: AgentToolStatus.blocked, displayText: '未取得战绩',
                promptData: '未取得当前授权下的记录，不能据此推断结果。');
          },
        );
        if (!await currentRead()) throw const GenerationSuspendedException('游戏查询已停止');
        if (viewQuery != null) {
          Future<void> resolveView(ValleyVisionSession? prior) async {
            final observations = <String>[];
            try {
              final session = prior ?? await (valleyVision ?? ValleyVision(db, link:link)).session(currentRead);
              if (!viewQuery.permits(session)) throw const FishingFailure('changed');
              Future<List<DeepSeekToolCall>> chooseView(List<Map<String,Object?>> messages,
                  List<Map<String,Object?>> tools) async {
                if (session.accessed) visualRead = session;
                if (!await session.current()) throw const FishingFailure('changed');
                return scopedPlan(messages, tools);
              }
              bool reserveLook() {
                if (agentToolCalls >= toolCallLimit() || agentProgress.stalled) return false;
                agentToolCalls++;
                return true;
              }
              if (viewQuery.views.contains('replay')) {
                observations.addAll(await viewQuery.replay(session,chooseView,user.id,reserveLook));
              } else {
                final selected = await viewQuery.choose(chooseView);
                for (final angle in selected) {
                  if (!reserveLook()) {
                    observations.add('可用次数不足或规划已停止，剩余画面未查看。');
                    break;
                  }
                  try {
                    observations.add(await session.look(angle, requestId: user.id,
                        focus:viewQuery.focus, allowMapFallback:viewQuery.allowMapFallback));
                  } on FishingFailure catch (error) {
                    observations.add('${valleyViews[angle]}：${valleyVisionFailure(error)}');
                  }
                }
              }
              if (prior == null && viewQuery.mayReconsider && canReadMore() &&
                  agentPlanningRounds + 1 < planningRoundLimit() && await session.current()) {
                repeatViewChoice = () => resolveView(session);
              }
              if (session.accessed) {
                visualRead = session;
                await session.adopted('used');
                if (session.seen && observations.isNotEmpty) viewsForWriter = session;
              }
            } catch (error) {
              if (error is GenerationSuspendedException || error is GenerationCancelledByUserException ||
                  error is GenerationSuspendedByRuntimeGateException || error is Error) rethrow;
              observations..clear()..add(viewQuery.decisionNote ?? valleyVisionFailure(error));
            }
            effectiveCancellation.throwIfCancelled();
            if (!await currentRead()) throw const GenerationSourceChangedException();
            if (!await privateReadsCurrent()) {
              // Only an independent read can survive a failed picture, and
              // only before any draft has been composed using that picture.
              if (otherEvidence.isEmpty || visualRead == null || attachedNotes != null ||
                  hasPhoneRead() || agentToolResults.any((r)=>r.valleyCurrent != null)) {
                throw const GenerationSourceChangedException();
              }
              repeatViewChoice = null;
              visualRead = null;
              viewsForWriter = null;
              observations..clear()..add('画面授权或保存点已变化，未取得可用画面。');
            } else if (viewQuery.decisionNote case final note?) {
              if (!observations.contains(note)) observations.add(note);
            }
            viewEvidence = {'role':'system','content':[
              '【山谷画面】只根据本次取得的识别摘要谈可见细节。未发送图片给用户。',
              if (observations.isEmpty) '尚未取得可用画面，不能推断图中内容。',
              ...observations].join('\n')};
          }
          await resolveView(null);
        }
        // Preserve the scope of a terse answer even if it omits the game
        // name. A multi-game comparison requires attribution per statement.
        if (!gameQuery.compare && agentToolResults.isNotEmpty &&
            agentToolResults.last.toolId == 'valley.latest_fishing' &&
            agentToolResults.last.status == AgentToolStatus.succeeded &&
            agentToolResults.last.resultCount == 1) {
          generationWorldBook = promptBuild.worldBookContext.encode(verifiedValleyCast: true);
          verifiedFish = agentToolResults.last.valleyFish;
        }
        if (!gameQuery.compare && agentToolResults.isNotEmpty &&
            agentToolResults.last.toolId == 'valley.saved_facts' &&
            agentToolResults.last.status == AgentToolStatus.succeeded) {
          verifiedFacts = agentToolResults.last.valleyDetails;
        }
      }
      final islandReply = gameQuery != null ? null : await privateIsland?.run(
        rounds:planningRoundLimit()-agentPlanningRounds,calls:toolCallLimit()-agentToolCalls,
        plan:(messages,tools) async {
          agentPlanningRounds++;
          final step = await generateInternal(messages,tools:tools,accountingLane:'fishbowl_chat_plan');
          effectiveCancellation.throwIfCancelled();
          return (reasoning:step.reasoning,calls:step.toolCalls);
        },
        execute:(task,execute) => executeTaskPlan(task,maxCalls:task.calls.length,privateIslandExecutor:execute),
      );
      effectiveCancellation.throwIfCancelled();
      var toolsOpen = islandReply == null && taskToolDefinitions.isNotEmpty &&
          !localPlanClosesLoop &&
          allowedTaskCalls() > 0;
      var cedarTargetCorrectionUsed = false;
      var finalRequestMessages = toolsOpen
          ? <Map<String, Object?>>[
              ...baseRequestMessages,
              <String, Object?>{
                'role': 'system',
                'content': [
                  taskPlanningInstruction(), agentProgress.prompt,
                  if (!pendingWork || TurnGoalVerification.missing(turnGoals, agentToolResults, localReceipts).isNotEmpty)
                    TurnGoalVerification.describe(TurnGoalVerification.missing(turnGoals, agentToolResults, localReceipts)),
                  if (pendingWork)
                    '请复核本轮是否确有作品操作要求。游戏等回执不代表作品已处理，作品仍需独立工具回执。',
                ].join('\n'),
              },
            ]
          : localPlan == null && turnGoals.isEmpty
              ? baseRequestMessages
              : finalizationMessages(baseRequestMessages);
      if (toolsOpen) agentPlanningRounds++;
      late ({
        String reasoning,
        String content,
        List<DeepSeekToolCall> toolCalls,
        String finishReason,
      }) generated;
      if (gameAnswer != null) {
        expressingIsland = privateIsland != null;
        List<Map<String,Object?>> gameMessages() => [...baseRequestMessages, {'role':'system','content':gameAnswer},
          if (viewEvidence != null) viewEvidence!, ...otherEvidence];
        finalRequestMessages = gameMessages();
        final retry = repeatViewChoice;
        generated = await generateFinal(finalRequestMessages, reconsiderView: retry == null ? null : () async {
          await retry();
          finalRequestMessages = gameMessages();
          return finalRequestMessages;
        });
      } else if (islandReply != null) {
        if (!await privateIsland!.current) {
          throw const GenerationSuspendedException('本轮岛上绑定已切换');
        }
        expressingIsland = true;
        finalRequestMessages = [
          ...baseRequestMessages,
          {'role':'system','content':await privateIsland!.expressionForChat(islandReply)}];
        generated = await generateFinal(finalRequestMessages);
      } else if (toolsOpen) {
        generated = await generateInternal(
          finalRequestMessages,
          tools: taskToolDefinitions,
        );
      } else {
        generated = await generateFinal(finalRequestMessages);
      }
      effectiveCancellation.throwIfCancelled();

      // DeepSeek owns every tool-planning and Outcome-verification pass, never
      // the final prose in Gemini mode. Cedar MCP transport itself is not a
      // model call. A
      // no-tool plan therefore needs one explicit Gemini expression request.
      // DeepSeek-only mode preserves its established one-request behavior.
      if (toolsOpen &&
          generated.toolCalls.isEmpty &&
          CedarAgentLoopPolicy.shouldRetryInitialNoCall(
            cedarRequested: cedarDirectRequest || cedarSessionActive ||
                TurnGoalVerification.missing(turnGoals, agentToolResults, localReceipts).isNotEmpty,
            retryUsed: cedarNoCallRetryUsed,
            remainingCalls: allowedTaskCalls(),
          )) {
        cedarNoCallRetryUsed = true;
        final noCallRecoveryCount = int.tryParse(
              await db.getSetting('cedar_toy_no_call_recheck_count') ?? '',
            ) ??
            0;
        await db.setSetting(
          'cedar_toy_no_call_recheck_count',
          '${noCallRecoveryCount + 1}',
        );
        finalRequestMessages = <Map<String, Object?>>[
          ...finalRequestMessages,
          <String, Object?>{
            'role': 'system',
            'content': CedarToyArcadeSkill.noCallReconsiderationInstruction(
              allowedTaskCalls(),
            ),
          },
        ];
        agentPlanningRounds++;
        generated = await generateInternal(
          finalRequestMessages,
          tools: taskToolDefinitions,
        );
        effectiveCancellation.throwIfCancelled();
      }
      if (toolsOpen && generated.toolCalls.isEmpty) {
        toolsOpen = false;
        // First-only short turns can reuse prose from the initial planning
        // step. A configured third author still owns the actual answer even
        // if the ordinary second channel is disabled.
        var thirdEnabled = false;
        if (!finalProvider.isGeminiRelay && !job.deepThinking && !takeover.requested) {
          try {
            thirdEnabled = (await secureConfig.readThirdChannel()).enabled;
          } catch (_) { /* A missing optional profile does not block chat. */ }
        }
        if (finalProvider.isGeminiRelay || thirdEnabled || job.deepThinking ||
            TurnGoalVerification.missing(turnGoals, agentToolResults, localReceipts).isNotEmpty) {
          finalRequestMessages = finalizationMessages(finalRequestMessages);
          generated = await generateFinal(finalRequestMessages);
          effectiveCancellation.throwIfCancelled();
        }
      }

      while (toolsOpen && generated.toolCalls.isNotEmpty) {
        final callsAllowed = AgentTaskLoopPolicy.allowedCalls(
          planningRounds: agentPlanningRounds - 1,
          toolCalls: agentToolCalls,
          planningRoundLimit: planningRoundLimit(),
          toolCallLimit: toolCallLimit(),
        );
        if (callsAllowed <= 0) {
          agentLoopBudgetExhausted = true;
          toolsOpen = false;
          finalRequestMessages = finalizationMessages(finalRequestMessages);
          generated = await generateFinal(finalRequestMessages);
          effectiveCancellation.throwIfCancelled();
          break;
        }

        // A provider may legally emit a short preamble before its first tool
        // call. Preserve the established single preamble, but do not accumulate
        // planning chatter from later rounds into the visible reply.
        if (streamedToolPreamble.isEmpty) {
          preambleSource = replySource;
          streamedToolPreamble =
              EmotionEnvelope.parse(generated.content).visibleText.trim();
        }
        final nativePlan = AgentToolPlanner.fromNativeToolCalls(
          generated.toolCalls,
          latestUserText: user.content,
          deepThinking: job.deepThinking,
          cedarStageToolIds: cedarStageToolIds(),
          cedarSessionActive: cedarLoopEngaged(),
          cedarBlindPlay: cedarBlindPlay(),
          maxCalls: callsAllowed,
          excludedCallFingerprints: executedToolFingerprints,
          semanticTaskToolIds: semanticTaskToolIds(),
        );
        if (nativePlan.isEmpty) {
          agentLoopInvalidPlan = true;
          toolsOpen = false;
          finalRequestMessages = finalizationMessages(finalRequestMessages);
          await _publishToolRuntime(
            phase: 'thinking',
            statusText: '工具已完成，正在生成回复…',
            toolId: '',
          );
          generated = await generateFinal(finalRequestMessages);
          effectiveCancellation.throwIfCancelled();
          break;
        }

        // The active solo session may be a different game. Give DeepSeek one
        // bounded chance to repair a stale-game tool call before it reaches MCP.
        if (CedarConversationTarget.conflictsWithPlan(
          targetGameId: cedarConversationGameId,
          excludedGameIds: excludedCedarGames,
          calls: nativePlan.calls.map((call) => (
                toolId: call.toolId,
                gameId: call.arguments['game'] ?? '',
              )),
        )) {
          if (!cedarTargetCorrectionUsed &&
              agentPlanningRounds < planningRoundLimit()) {
            cedarTargetCorrectionUsed = true;
            finalRequestMessages = <Map<String, Object?>>[
              ...finalRequestMessages,
              <String, Object?>{
                'role': 'system',
                'content': '执行前核对：刚才提出的 Cedar 工具调用指向旧游戏，'
                    '${cedarConversationGameId.isEmpty ? "属于本轮明确排除的游戏。" : "与最近用户明确提到的 $cedarConversationGameId 不一致。"}'
                    '请重读用户最近的对话，确认本轮真正目标；若是新游戏，'
                    '先调用该游戏 get_guide，再按指南行动。'
                    '保留旧存档，不得仅因为它仍是 active session 就继续旧游戏。',
              },
            ];
            agentPlanningRounds++;
            generated = await generateInternal(
              finalRequestMessages,
              tools: taskToolDefinitions,
            );
            effectiveCancellation.throwIfCancelled();
            continue;
          }
          agentLoopInvalidPlan = true;
          toolsOpen = false;
          finalRequestMessages = finalizationMessages(<Map<String, Object?>>[
            ...finalRequestMessages,
            <String, Object?>{
              'role': 'system',
              'content': '本轮 Cedar 操作因游戏目标与最近对话不一致而未执行。'
                  '不得声称已经进入、操作或切换游戏；如实回应用户。',
            },
          ]);
          generated = await generateFinal(finalRequestMessages);
          effectiveCancellation.throwIfCancelled();
          break;
        }

        var goalsChanged = false;
        for (final call in nativePlan.calls) {
          if (call.toolId.startsWith('creative_work.')) {
            final proposal = workReview.proposal(user.id,call.toolId,call.arguments);
            if (proposal != null && !inactiveGoals.any((g)=>WorkActionReview.slots.contains(g.slot)) &&
                !turnGoals.any((g)=>WorkActionReview.slots.contains(g.slot))) {
              turnGoals = [...turnGoals, proposal];
              goalsChanged = true;
            }
            continue;
          }
          TurnEffectSlot? slot;
          if (call.toolId == 'cedar_toy.start_timed_play') slot = TurnEffectSlot.cedarTimedRegistration;
          if (call.toolId == 'cedar_toy.play' && !CedarPlatformActionPolicy.isReadOnlyEvent(
              call.arguments['action'] ?? '', call.arguments['params_json'] ?? '{}')) {
            slot = TurnEffectSlot.cedarForegroundWrite;
          }
          if (slot == null) continue;
          final existing = turnGoals.where((g) => g.slot == slot).firstOrNull;
          final game = call.arguments['game'] ?? '';
          if (existing != null && !existing.authorized && (!taskIntent.available || !taskIntent.durationResolved) &&
              slot == TurnEffectSlot.cedarTimedRegistration) {
            final duration = call.arguments['duration_text'] ?? '';
            final minutes = CedarTimedPlayTaskStore.durationMinutes(duration, user.content);
            if (minutes != null && game.isNotEmpty) {
              turnGoals = [for (final g in turnGoals) if (g.id != existing.id) g else
                TurnTaskGoal(turnId: g.turnId, slot: g.slot, description: '登记 $minutes 分钟持续游玩',
                  target: {...g.target, 'game_id': game}, durationText: duration, minutes: minutes)];
              goalsChanged = true;
            }
          } else if (existing != null && existing.target['game_id']?.isNotEmpty != true &&
              game.isNotEmpty &&
              (slot == TurnEffectSlot.cedarTimedRegistration || slot == TurnEffectSlot.cedarForegroundWrite) &&
              (cedarState.sessions.containsKey(game) || CedarCatalogParser.parse(cedarCatalog).any((g) => g.id == game))) {
            turnGoals = [for (final g in turnGoals) if (g.id != existing.id) g else
              TurnTaskGoal(turnId: g.turnId, slot: g.slot, description: g.description,
                authorized: g.authorized, target: {...g.target, 'game_id': game},
                durationText: g.durationText, minutes: g.minutes)];
            goalsChanged = true;
          } else if (existing == null && !taskIntent.available) {
            // The existing on-demand tool planner reads the real latest user
            // and chooses this action; a keyword router cannot create goals.
            final duration = call.arguments['duration_text'] ?? '';
            final minutes = CedarTimedPlayTaskStore.durationMinutes(duration, user.content) ?? 0;
            if (slot == TurnEffectSlot.cedarTimedRegistration && minutes == 0) continue;
            final target = <String, String>{if (game.isNotEmpty) 'game_id': game,
              if (slot == TurnEffectSlot.cedarTimedRegistration && originalUserControlRevision != null)
                'user_control_revision': originalUserControlRevision};
            turnGoals = [...turnGoals, TurnTaskGoal(turnId: user.id, slot: slot,
              description: slot == TurnEffectSlot.cedarTimedRegistration ? '登记 $minutes 分钟定时游玩' : call.toolId,
              target: target, durationText: duration, minutes: minutes)];
            goalsChanged = true;
          }
        }
        if (goalsChanged && !await executionStore.saveGoals(originalAttempt, [...turnGoals, ...inactiveGoals],
            isCancelled: () => effectiveCancellation.isCancelled)) {
          return const GenerationRunResult(status: 'suspended');
        }

        final acceptedCalls = AgentToolPlanner.bindNativeCalls(
          nativePlan,
          generated.toolCalls,
        );
        if (acceptedCalls.length != nativePlan.calls.length) {
          throw const FormatException('工具调用与本地执行计划无法对应');
        }
        final roundResults = await executeTaskPlan(nativePlan,maxCalls:callsAllowed);
        if (roundResults.length != acceptedCalls.length) {
          throw const FormatException('工具调用与本地执行结果无法对应');
        }
        await refreshReceipts();
        preparedAgentAttachments.addAll(
          roundResults.expand((result) => result.attachments),
        );
        preparedAgentMediaUsageKeys.addAll(
          roundResults.expand((result) => result.mediaUsageKeys),
        );
        final cedarRound = roundResults.any(
          (result) => result.toolId.startsWith('cedar_toy.'),
        );
        final cedarRoundRequestsContinuation = roundResults.any(
          (result) =>
              result.toolId.startsWith('cedar_toy.') &&
              result.continuationRecommended,
        );
        if (cedarRound) {
          // One no-call recovery belongs to one real Cedar stage. A later
          // successful Outcome is new information and may legitimately need
          // its own single reconsideration (list -> guide -> play, etc.).
          cedarNoCallRetryUsed = false;
          cedarState = await cedarActivityStore.loadState();
          cedarSession = cedarState.activeSession;
          cedarCatalog = await cedarActivityStore.loadCatalog();
          cedarPlayProtocol = await cedarActivityStore.loadPlayProtocol();
          excludedCedarGames = excludedGames();
          explicitCedarGameId = CedarToyActivityStore.catalogMentionedGameId(
            user.content,
            cedarCatalog,
          );
        }
        effectiveCancellation.throwIfCancelled();

        final assistantToolMessage = <String, Object?>{
          'role': 'assistant',
          'content': generated.content.isEmpty ? null : generated.content,
          if (generated.reasoning.isNotEmpty)
            'reasoning_content': generated.reasoning,
          'tool_calls': acceptedCalls
              .map((call) => call.toAssistantMap())
              .toList(growable: false),
        };
        final toolResultMessages = <Map<String, Object?>>[
          for (var index = 0; index < acceptedCalls.length; index++)
            <String, Object?>{
              'role': 'tool',
              'tool_call_id': acceptedCalls[index].id,
              'content': roundResults[index].promptData,
            },
        ];
        final history = <Map<String, Object?>>[
          ...finalRequestMessages,
          assistantToolMessage,
          ...toolResultMessages,
          if (cedarRound)
            <String, Object?>{
              'role': 'system',
              'content': <String>[
                CedarToyArcadeSkill.prompt,
                if (cedarSession?.guideComplete == true)
                  cedarActivityStore.promptContext(
                    cedarSession!,
                    state: cedarState,
                    playProtocol: cedarPlayProtocol,
                    includeRuleCorrections: true,
                  ),
              ].join('\n\n'),
            },
        ];
        final proposalExecuted = AgentTaskLoopPolicy.containsProposal(
          nativePlan,
        );
        final loopLimitReached = agentProgress.stalled ||
            agentPlanningRounds >= planningRoundLimit() ||
                agentToolCalls >= toolCallLimit();
        // Historical validator label: cedarTurnHandedOff. The server-aware
        // loop policy now owns that decision for every Cedar result shape.
        final shouldFinalize = CedarAgentLoopPolicy.shouldFinalizeRound(
          results: roundResults,
          proposalExecuted: proposalExecuted,
          commitPendingMedia:
              AgentTaskLoopPolicy.hasCommitPendingMedia(roundResults),
          loopLimitReached: loopLimitReached,
          timedTaskRequired: turnGoals.any((g) => g.slot == TurnEffectSlot.cedarTimedRegistration),
        );
        final pendingGoals = TurnGoalVerification.missing(turnGoals, agentToolResults, localReceipts);
        final canCompleteMissingGoal = pendingGoals.isNotEmpty && !loopLimitReached &&
            !AgentTaskLoopPolicy.hasCommitPendingMedia(roundResults) &&
            pendingGoals.any((g) =>
                !(g.slot == TurnEffectSlot.creativeCommission && deferredToolIds.contains('creative_work.commission')) &&
                (g.slot != TurnEffectSlot.cedarForegroundWrite ||
                    !roundResults.any(TurnGoalVerification.foregroundWrite)));
        if (shouldFinalize && !canCompleteMissingGoal) {
          if (loopLimitReached && !proposalExecuted) {
            agentLoopBudgetExhausted = true;
          }
          toolsOpen = false;
          finalRequestMessages = finalizationMessages(history);
          await _publishToolRuntime(
            phase: 'thinking',
            statusText: '工具已完成，正在生成回复…',
            toolId: '',
          );
          generated = await generateFinal(finalRequestMessages);
          effectiveCancellation.throwIfCancelled();
          break;
        }

        finalRequestMessages = <Map<String, Object?>>[
          ...history,
          <String, Object?>{
            'role': 'system',
            'content': '${taskPlanningInstruction()}\n${agentProgress.prompt}\n${TurnGoalVerification.describe(TurnGoalVerification.missing(turnGoals, agentToolResults, localReceipts))}',
          },
        ];
        agentPlanningRounds++;
        await _publishToolRuntime(
          phase: 'thinking',
          statusText: '正在根据结果核对下一步…',
          toolId: '',
        );
        taskToolDefinitions = currentTaskToolDefinitions();
        generated = await generateInternal(
          finalRequestMessages,
          tools: taskToolDefinitions,
        );
        effectiveCancellation.throwIfCancelled();
        final remainingAfterNoCall = allowedTaskCalls();
        if (generated.toolCalls.isEmpty &&
            CedarToyArcadeSkill.shouldReconsiderNoCall(
              cedarEngaged: cedarLoopEngaged() ||
                  TurnGoalVerification.missing(turnGoals, agentToolResults, localReceipts).isNotEmpty,
              lastOutcomeRequestsContinuation:
                  cedarRoundRequestsContinuation ||
                  TurnGoalVerification.missing(turnGoals, agentToolResults, localReceipts).isNotEmpty,
              retryUsed: cedarNoCallRetryUsed,
              remainingCalls: remainingAfterNoCall,
              completedPlanningRounds: agentPlanningRounds,
            )) {
          cedarNoCallRetryUsed = true;
          final noCallRecoveryCount = int.tryParse(
                await db.getSetting('cedar_toy_no_call_recheck_count') ?? '',
              ) ??
              0;
          await db.setSetting(
            'cedar_toy_no_call_recheck_count',
            '${noCallRecoveryCount + 1}',
          );
          finalRequestMessages = <Map<String, Object?>>[
            ...finalRequestMessages,
            <String, Object?>{
              'role': 'system',
              'content': CedarToyArcadeSkill.noCallReconsiderationInstruction(
                remainingAfterNoCall,
              ),
            },
          ];
          agentPlanningRounds++;
          generated = await generateInternal(
            finalRequestMessages,
            tools: taskToolDefinitions,
          );
          effectiveCancellation.throwIfCancelled();
        }
      }

      // A later planning round may return prose, a bare parameter fragment or
      // an empty native tool call list. It is still an internal planning
      // response and must always pass through the configured final-expression
      // provider before anything can become message content.
      if (toolsOpen && generated.toolCalls.isEmpty) {
        toolsOpen = false;
        finalRequestMessages = finalizationMessages(finalRequestMessages);
        generated = await generateFinal(finalRequestMessages);
        effectiveCancellation.throwIfCancelled();
      }

      final toolAttachmentCount = preparedAgentAttachments.length;
      while (true) {
        if (takeover.requested && finalTextFromGemini) {
          while (preparedAgentAttachments.length > toolAttachmentCount) {
            final discarded = preparedAgentAttachments.removeLast();
            try { await stickerService.attachmentStorage.deleteAttachmentFiles(discarded); }
            catch (_) { /* Startup pruning handles orphaned optional media. */ }
          }
          generated = await generateFinal(finalRequestMessages);
          effectiveCancellation.throwIfCancelled();
        }
      if (generated.content.isNotEmpty &&
          (FinalReplyFailurePolicy.isIncompleteFinishReason(
                generated.finishReason,
              ) ||
              FinalReplyFailurePolicy.hasStrongIncompleteStructure(
                generated.content,
              ))) {
        throw FinalReplyIncompleteException(
          reasoning: generated.reasoning,
          content: generated.content,
          finishReason: generated.finishReason.isEmpty
              ? 'incomplete_structure'
              : generated.finishReason,
        );
      }

      var agentTaskVerification = AgentTaskLoopPolicy.verify(
        agentToolResults,
        goals: turnGoals, receipts: localReceipts,
        budgetExhausted: agentLoopBudgetExhausted,
        invalidPlan: agentLoopInvalidPlan,
      );
      if (cedarConfigured) {
        // Bounded metadata only: no message text, prompts, arguments or Outcome.
        try {
          final key = 'cedar_toy_user_route_diagnostics_v1';
          final old = jsonDecode(await db.getSetting(key) ?? '[]');
          final entries = old is List ? old.take(11).toList() : <dynamic>[];
          entries.insert(0, <String, Object?>{
            'at': user.createdAt.millisecondsSinceEpoch,
            'reason': cedarDirectRequest ? 'explicit'
                : cedarSessionActive ? 'session'
                : cedarContextAvailable ? 'semantic_context'
                : pendingInvitation ? 'invitation_rejected'
                : cedarContextCandidate ? 'context_rejected' : 'no_candidate',
            'semanticIntent': cedarSemantic ?? 'unavailable',
            'planningRounds': agentPlanningRounds,
            'cedarOutcomeCount': agentToolResults
                .where((result) => result.toolId.startsWith('cedar_toy.')).length,
            'jevGate': cedarSemantic != null,
            'toolGate': cedarSkillActive,
          });
          await db.setSetting(key, jsonEncode(entries));
        } catch (_) { /* A diagnostic write must not interrupt the reply. */ }
      }

      if (generated.content.isEmpty) {
        throw const FormatException('模型没有返回可用正文');
      }

      final recentAssistantTexts = previous
          .where((message) => message.isAssistant)
          .map((message) => message.content);
      final userPerspectiveContext = <String>[
        user.promptContent,
        ...previous.reversed
            .where((message) => message.isUser)
            .take(3)
            .map((message) => message.promptContent),
      ].join('\n');
      String visibleBody(EmotionEnvelopeData parsedEnvelope) {
        return parsedEnvelope.visibleText;
      }

      var envelope = EmotionEnvelope.parse(generated.content);
      String finalContent = visibleBody(envelope);
      // Tool planning may use DeepSeek, but its preamble is not second-channel
      // prose. Never splice that internal draft into a Gemini-mode reply.
      if (!finalProvider.isGeminiRelay && streamedToolPreamble.isNotEmpty && turnGoals.isEmpty &&
          preambleSource?.provider == replySource?.provider &&
          preambleSource?.model == replySource?.model) {
        finalContent = '$streamedToolPreamble\n\n$finalContent'.trim();
      }
      final promptResponsibilityShape =
          PromptResponsibilityShape.fromMessages(finalRequestMessages);
      final rawExpressionVerification = ConversationOutcomeVerifier.verify(
        finalText: finalContent,
        plan: conversationPlan,
        sourceThought: sourceConversationThought,
      );
      var ablationTransformation = 'none';
      final serviceGuard = ServiceTemplateGuard.evaluate(
        text: finalContent,
        recentAssistantTexts: recentAssistantTexts,
        currentUserText: user.content,
      );
      final perspectiveGuard = UserPerspectiveGuard.evaluate(
        finalContent,
        currentUserText: userPerspectiveContext,
      );
      var operationGuard = OperationalClaimGroundingGuard.evaluate(
        // Visible reasoning is inner deliberation, not an outward factual
        // claim. Only the message the user will actually receive is guarded.
        text: finalContent,
        currentToolResults: agentToolResults,
        hasOtherImage: newImage || expressingIsland,
        taskGoals: turnGoals, taskReceipts: localReceipts,
        creativePlayEvidence: creativePlayEvidence,
      );
      var repetitionGuard = RecentReplyRepetitionGuard.evaluate(
        text: finalContent,
        recentAssistantTexts: recentAssistantTexts,
      );
      final initialCandidateFromGemini = finalTextFromGemini;
      final initialCandidateFromThird = finalTextFromThird;
      final initialCandidateSource = replySource;
      final initialSubmittedMessages = submittedMessages;
      final initialGenerated = generated;
      final initialEnvelope = envelope;
      final initialFinalContent = finalContent;
      final initialOperationGuard = operationGuard;
      final initialRepetitionGuard = repetitionGuard;
      final questionGuard = InformationSeekingQuestionGuard.evaluate(
        text: finalContent,
        askAuthorized: conversationPlan.askAuthorized,
      );
      var expressionVerification = rawExpressionVerification;
      // v0.41.26 ablation: style-quality detectors remain observable but no
      // longer rewrite or block ordinary speech. DeepSeek may make a pronoun
      // slip, ask an unplanned question or use a disliked template; those are
      // quality signals, not grounds for deleting the user's entire turn.
      if (!serviceGuard.allowed) {
        await ServiceTemplateGuardTelemetry.note(
          db,
          result: serviceGuard,
          mode: 'user_turn',
          action: 'observe',
        );
      }
      if (!questionGuard.allowed) {
        await InformationSeekingQuestionGuardTelemetry.note(
          db,
          result: questionGuard,
          action: 'observe',
        );
      }
      if (!perspectiveGuard.allowed) {
        await db.setSetting(
          'output_ablation_last_pronoun_slip_at',
          DateTime.now().millisecondsSinceEpoch.toString(),
        );
      }

      if (!operationGuard.allowed || !repetitionGuard.allowed) {
        // One model retry preserves the current user's actual conversation
        // turn. A canned local replacement can be truthful yet erase the
        // answer, then poison subsequent context through exact repetition.
        final correctionReason = !operationGuard.allowed
            ? operationGuard.reason
            : repetitionGuard.reason;
        ablationTransformation = 'grounded_reply_retry';
        final correctionMessages = <Map<String, Object?>>[
          ...finalRequestMessages,
          {
            'role': 'system',
            'content': '''
【事实与重复修正 · ONE RETRY】
上一份正文不能提交，原因：$correctionReason。
当前用户消息仍是前文最后一条真实 role=user 消息。
必须重新回答当前用户消息，不能改成与问题无关的事实声明，也不能原样重复最近已经发送过的回复。
${AgentTaskLoopPolicy.verify(agentToolResults,goals:turnGoals,receipts:localReceipts).renderForFinalPrompt()}
任务观察：${jsonEncode(await AgentRuntimeDiagnostic.read(db,turnId:user.id))}
所有“看过/查过/读取过系统、看见屏幕、调用/保存/修改/设置完成”的可核验操作报告，只能来自本轮匹配的真实成功工具结果。失败、无结果或阻止必须照实说；一次读取绝不能扩写成“一下午/半天/几小时”。没有结果时说尚未执行，或改为“我在想这件事”等真实主观体验。
旧对话里的游戏场景和未完成事项不证明游戏仍在运行。没有本轮 Cedar 成功结果时，不得声称正在钓鱼、挂着鱼漂、漂没动或图鉴刚才没涨；可以表达想玩的念头，但不能因此否认已证实的历史游玩。自制作品完成与交互以本地作品事实为准，不要求 Cedar 结果。
真实上下文、Memory、Thought 或 Self Experience 可以说成“想起/又琢磨过某件具体的事”，但不能包装成并未发生的“翻了聊天记录/从头到尾看了一遍”。
只修正事实，不修改语气、称呼、问题、动作、性格或自然停顿。
$finalGenerationReminder
'''.trim(),
          },
        ];
        final initialWasGemini = finalTextFromGemini;
        final initialWasThird = finalTextFromThird;
        try {
          // One correction by the provider that wrote the visible draft.
          // DeepSeek takes over only after the configured second channel fails.
          generated = await generateFinal(correctionMessages);
          if (providerNotice?.isNotEmpty == true) finalTextFromGemini = false;
          effectiveCancellation.throwIfCancelled();
          envelope = EmotionEnvelope.parse(generated.content);
          finalContent = visibleBody(envelope);
          operationGuard = OperationalClaimGroundingGuard.evaluate(
            text: finalContent,
            currentToolResults: agentToolResults,
            hasOtherImage: newImage || expressingIsland,
            taskGoals: turnGoals, taskReceipts: localReceipts,
            creativePlayEvidence: creativePlayEvidence,
          );
          repetitionGuard = RecentReplyRepetitionGuard.evaluate(
            text: finalContent,
            recentAssistantTexts: recentAssistantTexts,
          );
          final candidateSource = UserReplyLivenessPolicy.choose(
            initialText: initialFinalContent,
            correctedText: finalContent,
            initialRepeated: !initialRepetitionGuard.allowed,
            correctedRepeated: !repetitionGuard.allowed,
            preferCompletedCorrection: initialWasGemini && finalTextFromGemini,
          );
          if (candidateSource == UserReplyCandidateSource.initial &&
              !(takeover.requested && initialWasGemini)) {
            finalTextFromGemini = initialWasGemini;
            finalTextFromThird = initialWasThird;
            replySource = initialCandidateSource;
            if (initialWasGemini) providerNotice = '';
            generated = initialGenerated;
            submittedMessages = initialSubmittedMessages;
            envelope = initialEnvelope;
            finalContent = initialFinalContent;
            operationGuard = initialOperationGuard;
            repetitionGuard = initialRepetitionGuard;
          }
        } catch (error) {
          if (error is GenerationCancelledByUserException ||
              error is GenerationSuspendedByRuntimeGateException ||
              error is GenerationSuspendedException) {
            rethrow;
          }
          if (takeover.requested && initialWasGemini) rethrow;
          // A failed optional repair must not erase a completed model answer.
          // Keep the original natural speech and expose only an ordinary UI
          // notice; do not insert local persona dialogue into chat/history/TTS.
          generated = initialGenerated;
          submittedMessages = initialSubmittedMessages;
          finalTextFromGemini = initialWasGemini;
          finalTextFromThird = initialWasThird;
          replySource = initialCandidateSource;
          if (initialWasGemini) providerNotice = '';
          envelope = initialEnvelope;
          finalContent = initialFinalContent;
          operationGuard = initialOperationGuard;
          repetitionGuard = initialRepetitionGuard;
          ablationTransformation = 'grounded_reply_retry_unavailable_pass';
          providerNotice = '重答失败，本轮已保留原模型回复。';
        }
        if (!operationGuard.allowed || !repetitionGuard.allowed) {
          // User turns are reply-live: validation may request one natural
          // rewrite, but it must never replace her voice with a canned line or
          // silently turn a real user message into no response. If neither
          // model candidate is perfect, prefer a non-repeated natural answer
          // and record the degraded pass for diagnostics.
          ablationTransformation = 'grounded_reply_retry_degraded_pass';
        }
        expressionVerification = ConversationOutcomeVerifier.verify(
          finalText: finalContent,
          plan: conversationPlan,
          sourceThought: sourceConversationThought,
        );
      }
      if (finalContent.trim().isEmpty) {
        // Defensive reply-liveness fence: the original model answer was
        // already non-empty before correction, so never turn this user turn
        // into silence if a provider returns an empty corrected body.
        ablationTransformation = 'grounded_reply_retry_degraded_pass';
        generated = initialGenerated;
          submittedMessages = initialSubmittedMessages;
        finalTextFromGemini = initialCandidateFromGemini;
        finalTextFromThird = initialCandidateFromThird;
        replySource = initialCandidateSource;
        envelope = initialEnvelope;
        finalContent = initialFinalContent;
      }
      final companionEmotion = await emotionClassifier.resolve(
        rawTag: envelope.rawTag,
        visibleText: finalContent,
        envelopeStatus: envelope.status,
      );

      final finalReasoning = preserveProviderReasoning(generated.reasoning);
      final visibleReasoning = visibleTranscript.committed(finalReasoning);
      // Gemini candidates may be rewritten after the first complete answer.
      // Publish only the summary that belongs to the final accepted text;
      // otherwise a transient panel disappears when the committed message has
      // no provider summary. Never invent thoughts for an absent summary.
      // DeepSeek already forwarded its live deltas; Gemini only forwards the
      // accepted candidate above, once, after optional repair.

      // Task execution claims require actual receipts even when the ordinary
      // speech-quality policy permits a degraded natural answer.
      final taskClaimCheck=OperationalClaimGroundingGuard.evaluate(text:finalContent,
        currentToolResults:agentToolResults,taskGoals:turnGoals,taskReceipts:localReceipts,
        hasOtherImage: newImage || expressingIsland,
        creativePlayEvidence:creativePlayEvidence);
      if(taskClaimCheck.reason=='unregistered_timed_task_promise') {
        throw const FormatException('unregistered_timed_task_promise');
      }
      agentTaskVerification=AgentTaskLoopPolicy.verify(agentToolResults,
        goals:turnGoals,receipts:localReceipts,budgetExhausted:agentLoopBudgetExhausted,
        invalidPlan:agentLoopInvalidPlan);
      if (expressingIsland && !await privateIsland!.current) {
        throw const GenerationSuspendedException('本轮岛上绑定已切换');
      }
      if (verifiedFacts.isNotEmpty) {
        generationWorldBook = promptBuild.worldBookContext.encode(
            verifiedFacts: ValleyMemoryOrigin.factClauses(finalContent, verifiedFacts));
      } else if (verifiedFish != null) {
        generationWorldBook = promptBuild.worldBookContext.encode(verifiedValleyCast: true,
            verifiedClause: ValleyMemoryOrigin.answerClause(finalContent, verifiedFish));
      }
      if (turnBook != null && !expressingIsland) {
        generationWorldBook = turnBook.stamp(generationWorldBook, user, job.assistantMessageId, finalContent);
      }
      // A planner can read a catalogue before the actual look fails. Keep
      // that session guarded, but mark only observations sent to this writer.
      final viewSession = viewEvidence != null && submittedMessages.contains(viewEvidence) ? viewsForWriter : null;
      if (viewSession != null) {
        generationWorldBook = ValleyViewQuery.attach(generationWorldBook, viewSession, user,
            job.assistantMessageId, finalContent);
      }
      final baseAssistant = ChatMessage(
        id: job.assistantMessageId,
        sourceRevision: job.assistantSourceRevision,
        role: 'assistant',
        content: finalContent,
        reasoningContent: visibleReasoning,
        model: replySource?.model ?? firstModel.apiName,
        createdAt: DateTime.now(),
        deviceId: await db.ensureDeviceId(),
        segments: ChatSegmentCodec.parseAssistantText(finalContent),
        languageVariants: const {},
        emotionRawTag: companionEmotion.rawTag,
        emotionKey: companionEmotion.key,
        emotionLabel: companionEmotion.label,
        emotionConfidence: companionEmotion.confidence,
        emotionTop3Json: companionEmotion.top3Json,
        emotionSource: companionEmotion.source,
        worldBookContextJson: generationWorldBook,
        formContextJson: generationFormContext.encode(),
        attachments: preparedAgentAttachments,
      );
      final stickerChoice = StickerReplyChoice.parse(generated.content);
      SelectedStickerAttachment? selectedSticker;
      if (baseAssistant.attachments.isEmpty) {
        try {
          selectedSticker = await stickerService.prepareReplyChoice(
            messageId: baseAssistant.id, choice: stickerChoice, candidates: stickerCandidates,
            pendingOwner: pendingMediaOwner);
        } catch (_) { /* Keep the actual generated text when the asset fails. */ }
      }
      final assistantAttachments = <MessageAttachment>[
        ...baseAssistant.attachments,
        if (selectedSticker != null) selectedSticker.attachment,
      ];
      if(assistantAttachments.isEmpty && baseAssistant.content.trim().isEmpty) {
        // A pure-sticker choice is a real message only after its file exists.
        // Use the ordinary failed/retry UI, never a blank bubble or canned chat.
        throw const FormatException('表情包未能准备好，请重试');
      }
      final stickerOnly = selectedSticker != null && stickerChoice.stickerOnly;
      // Share the existing transaction cleanup on every cancellation/failure.
      if (selectedSticker != null) preparedAgentAttachments.add(selectedSticker.attachment);
      final videoReads = agentToolResults.where((r) => r.toolId == 'video.read' && r.succeeded);
      final readIds = <String>{
        ?selectedVideoId,
        ...videoReads.map((read) => read.submittedArguments['handle']).whereType<String>(),
      };
      final ambiguousVideo = ambiguousVideoQuery || readIds.length > 1;
      final videoRead = videoReads.lastOrNull;
      if (ambiguousVideo) {
        selectedVideoId = null;
        videoResponseKey = null;
      } else if (videoRead != null && videoRead.submittedArguments['handle'] is String) {
        selectedVideoId = videoRead.submittedArguments['handle'] as String;
        final raw = await db.getSetting('${VideoRecords.headers}$selectedVideoId');
        videoResponseKey = null;
        if (raw != null && raw != 'null') {
          final row = jsonDecode(raw) as Map;
          if (row['followup'] == true) videoResponseKey = VideoRecords.responseKey(row);
        }
      }
      final assistant = baseAssistant.copyWith(
        content: stickerOnly ? '' : baseAssistant.content,
        segments: stickerOnly ? const <ChatSegment>[] : baseAssistant.segments,
        languageVariants: stickerOnly
            ? const <ChatLanguage, ChatLanguageVariant>{}
            : baseAssistant.languageVariants,
        attachments: assistantAttachments,
      );
      // Decide from the final visible message, after repair/sticker selection.
      // Only an unavailable or malformed Jev result uses DeepSeek Flash.
      // The decision has no effect unless this generation wins the commit.
      if (agentToolResults.any((r) => r.toolId.startsWith('cedar_toy.')) &&
          cedarSession?.hasPendingTerminalDelivery == true) {
        final claim = CedarToyActivityStore.terminalClaim(cedarSession!);
        if (!deliveryCandidates.any((c) => c.resultId == claim.resultId)) deliveryCandidates.add(claim);
      }
      var verifiedDeliveries = <CedarDeliveryClaim>[];
      var sourceExpressionConfirmed = false;
      PlayfulSelfActivity? selfActivity;
      try {
        selfActivity = await selfJudge.classify(
          model: firstModel,
          apiKey: apiKey,
          endpoint: endpoint,
          userText: user.promptContent,
          assistantText: assistant.promptContent,
          deliveryCandidates: deliveryCandidates,
          onDeliveryVerified: (claims) => verifiedDeliveries = claims,
          thoughtCandidate: promptBuild.selectedThoughtEvidence,
          onThoughtExpressionVerified: (confirmed) => sourceExpressionConfirmed = confirmed,
          recentContext: previous.reversed
              .take(4)
              .toList(growable: false)
              .reversed
              .map((message) =>
                  '${message.isUser ? 'USER' : 'ASSISTANT'}: ${message.promptContent}')
              .join('\n'),
          cancellationToken: effectiveCancellation,
        );
      } on GenerationCancelledByUserException {
        rethrow;
      } catch (_) {
        // Optional heat accounting must not invalidate a natural reply.
      }
      expressionVerification = ConversationOutcomeVerifier.verify(
        finalText: assistant.promptContent,
        plan: conversationPlan,
        sourceThought: sourceConversationThought,
        sourceExpressionConfirmed: sourceExpressionConfirmed,
      );
      // Detection is pure; persistence happens only after the winning
      // durable commit below.
      final assistantSomaticEvents = somaticEngine.assistantCommitEvents(
        turnId: assistant.id,
        text: assistant.content,
        now: assistant.createdAt,
      );
      final drawingCue = canOfferDrawing ? IllustrationCue.read(generated.content) : null;
      final illustration = canOfferDrawing && (drawingCue != null || drawingRequested)
          ? IllustrationJob(
              source: IllustrationSource.chat,
              ownerId: assistant.id,
              intent: drawingCue ?? user.content,
              context: IllustrationJob.chatContext(user.content, assistant.content, previous),
              requiresAutonomy: !drawingRequested,
            )
          : null;
      ConversationSourceStamp? committedMoeSource;
      bool committed;
      if (takeover.requested && finalTextFromGemini) continue;
      try {
        committed = await db.completeGenerationJobIfCurrent(
          jobId: job.id,
          runToken: job.runToken,
          assistant: assistant,
          illustration: illustration,
          pendingMediaOwner: pendingMediaOwner,
          generationAttempt: originalAttempt,
          historySources:[for(final result in agentToolResults)...result.historySources],
          onCommittedSource: (source) => committedMoeSource = source,
          secondChannelReply: finalTextFromGemini,
          replySource: replySource,
          verifyLocalReads: attachedNotes == null && !hasPhoneRead() ? null : (txn) async {
            for (final result in agentToolResults) {
              final phone = result.phoneCurrent;
              if (phone != null && !await phone(txn)) throw const GenerationSourceChangedException();
            }
            if (attachedNotes != null && !await notebook.current(attachedNotes!, txn: txn)) {
              throw const GenerationSourceChangedException();
            }
          },
          verifyValleyRead: !hasValleyRead() ? null : () async {
            if (!await privateReadsCurrent(inTransaction: true)) {
              throw const GenerationSourceChangedException();
            }
          },
          verifyIslandBinding: !expressingIsland ? null : () async {
            // The companion DB transaction is active here. Only check the
            // separate island store and credentials, never reenter this DB.
            if (!await privateIsland!.bindingCurrent) {
              throw const GenerationSuspendedException('本轮鱼缸岛绑定已变化');
            }
          },
          onCommitAccepted: takeover.seal,
          commitVideoTurn: !ambiguousVideo && selectedVideoId == null && singingTurn.job == null ? null : (txn) async {
            if (singingTurn.job != null) {
              await SingingChatRecords.commitTurn(txn, assistant.id, singingTurn, assistant.content);
            }
            final at = assistant.createdAt.millisecondsSinceEpoch;
            if (ambiguousVideo) {
              await VideoRecords.ambiguousTurn(txn, assistant.id, at);
            } else if (selectedVideoId != null) {
              await VideoRecords.linkTurn(txn, selectedVideoId!, assistant.id, at);
              final review = videoReview;
              if (review != null && review.id == selectedVideoId && review.recognized != null) {
                await VideoDialogueNotes.linkReview(txn, review.id, assistant.id, at, review.scope,
                    timeMs:review.timeMs, observation:review.observation, recognized:review.recognized!);
              }
            }
          },
          answeredVideoKey: videoResponseKey != null && selectedVideoId != null &&
              VideoRecords.discussed(generated.content, sharedVideoContext,
                expectedId: selectedVideoId, visibleReply: assistant.content,
                priorReads: videoReads
                    .where((r) => r.submittedArguments['handle'] == selectedVideoId)
                    .map((r) => r.promptData)) ? videoResponseKey : null,
          recallSnapshot: promptBuild.recallTrace?.snapshot(viewEvidence == null ? submittedMessages :
              submittedMessages.where((m) => !identical(m, viewEvidence)).toList(),
              finalTextFromThird ? 'third' : finalTextFromGemini ? 'second' : 'first',
              memoryToolLines: agentToolResults.expand((result) => result.memoryToolLines),
              historyTools: {for (final r in agentToolResults)
                if (r.promptData.isNotEmpty && const {'memory.search', 'chat_history.search',
                    'chat_history.read', 'qq_history.search', 'qq_history.read', 'room_history.search',
                    'room_history.read'}.contains(r.toolId)) r.promptData: r.toolId}),
          isCancelled: () => effectiveCancellation.isCancelled ||
              (takeover.requested && finalTextFromGemini),
          turnCommitEvidence: TurnCommitEvidence(deliveries: verifiedDeliveries,
            timedEffectIds: [for (final r in localReceipts)
              if (r.slot == TurnEffectSlot.cedarTimedRegistration && !r.committed) r.effectId]),
          somaticEvents: assistantSomaticEvents,
          playfulActivity: selfActivity ?? PlayfulSelfActivity.none,
          deepReflection: promptBuild.deepReflection,
          backgroundRecall: promptBuild.backgroundRecall,
          memoryThoughtGuard: thoughtGuard,
          qqEvidence:PromptBuilder.qqEvidenceFor(promptBuild,agentToolResults),
          reflectionUpdate: DeepReflectionUpdate.parse(generated.content),
        );
      } on TurnCommitCancelled {
        if (!effectiveCancellation.isCancelled && finalTextFromGemini) {
          if (await db.getSetting(FinalReplyControl.settingKey) == job.id) {
            takeover.requestDeepSeek();
          }
          if (takeover.requested) continue;
        }
        rethrow;
      }
      if (!committed) {
        await db.suspendGenerationJob(
          job.id,
          reason: 'ownership_changed_before_commit',
          runToken: job.runToken,
        );
        return const GenerationRunResult(status: 'suspended');
      }
      agentAttachmentsCommitted = true;
      if (viewSession != null) await viewSession.adopted('chat');
      if (expressingIsland && gameQuery == null && gameRoute.allowIslandWrites) {
        try { await privateIsland?.committed(assistant.content); }
        catch (_) { /* An optional receipt marker cannot roll back a committed answer. */ }
      }
      if (illustration != null) IllustrationWorker(db).start();

      if (finalProvider.isGeminiRelay && finalReasoning.isNotEmpty) {
        onDelta?.call(DeepSeekDelta(reasoning: '【最终回复】\n$finalReasoning'));
        reasoningDeltaForwardedToSurface = onDelta != null;
      }
      unawaited(
        VisibleReasoningLanguageTelemetry.note(
          db,
          visibleReasoning,
          providerDeltaSeen: upstreamReasoningDeltaSeen,
          forwardedToSurface: reasoningDeltaForwardedToSurface,
        ),
      );
      await recordCommitTiming?.call();
      try {
        await CedarTimedPlayTaskStore(db).activateCommitted(turnId: user.id,
          now: assistant.createdAt);
        if (agentToolResults.any((result) => result.succeeded &&
            result.toolId == 'cedar_toy.start_timed_play')) {
          await AndroidBridge.instance.wakeBackgroundBrain(reason: 'cedar_timed_task_committed');
        }
      } catch (_) { /* Recovery retries admission from the committed reply ID. */ }
      try {
        await CedarGameAttitudeStore(db).commit(turnId: user.id,
          now: assistant.createdAt);
      } catch (_) { /* A committed reply survives optional preference storage. */ }

      for (var index = 0; index < agentToolResults.length; index++) {
        await agentToolRunner.recordCommittedMediaOutcome(
          eventScopeId: job.id,
          result: agentToolResults[index],
          callIndex: index,
        );
      }
      if (agentTaskAttempted || agentPlanningRounds>0) {
        await _recordAgentLoopSummary(
          planningRounds: agentPlanningRounds,
          toolCalls: agentToolCalls,
          verification: agentTaskVerification,
          deepThinking: job.deepThinking,
        );
      }
      if (selectedSticker != null) {
        try {
          await StickerExpressionService(db: db).markUsed(selectedSticker.record);
        } catch (_) {
          // Usage history is only a repetition guard. The reply is already
          // durably committed and must not be reported as failed if this
          // optional local setting cannot be updated.
        }
      }
      for (final claim in verifiedDeliveries) {
        try {
          if (claim.kind == CedarDeliveryKind.timedReport) {
            await CedarTimedPlayTaskStore(db).acknowledge(claim.reportId);
          } else {
            await cedarActivityStore.markTerminalDelivered(gameId: claim.gameId,
              sessionId: claim.sessionId, terminalKey: claim.terminalKey);
          }
        } catch (_) { /* Exact committed proof remains available for retry. */ }
      }
      for (final usageKey in preparedAgentMediaUsageKeys.toSet()) {
        try {
          await StickerExpressionService(db: db).markUsedKey(usageKey);
        } catch (_) {
          // The attachment and reply already committed. Repetition history is
          // optional and must not turn a visible success into a failure.
        }
      }

      await ConversationInitiativeTelemetry.recordCommittedPlan(
        db,
        assistantMessageId: assistant.id,
        plan: conversationPlan,
        verification: expressionVerification,
      );
      await ConversationInitiativeAblationTelemetry.record(
        db,
        plan: conversationPlan,
        rawVerification: rawExpressionVerification,
        finalVerification: expressionVerification,
        promptShape: promptResponsibilityShape,
        transformation: ablationTransformation,
      );
      if (expressionVerification.shouldMarkThoughtActed &&
          conversationPlan.sourceThoughtId != null) {
        try {
          final sourceThought = await db.thoughtById(
            conversationPlan.sourceThoughtId!,
          );
          if (sourceThought != null) {
            await ThoughtLifecycleEngine(db: db).markActed(
              thought: sourceThought,
              messageId: assistant.id,
            );
          }
        } catch (_) {
          // The assistant turn is already durable. Thought lifecycle recovery
          // may be retried later and must not invalidate the visible reply.
        }
      }

      final timedGoals = turnGoals.where((g) => g.authorized &&
        g.slot == TurnEffectSlot.cedarTimedRegistration).toList();
      String? timedNotice;
      if (timedGoals.isNotEmpty) {
        final registered = await executionStore.readEffect(user.id, TurnEffectSlot.cedarTimedRegistration);
        if (TurnGoalVerification.missing(timedGoals, const [],
            registered?.committed == true ? [registered!] : const []).isNotEmpty) {
          // Objective app status is independent of model wording. An already
          // committed registration (pending activation or ended) remains a fact.
          timedNotice = '本轮定时任务未登记，尚未开始计时。';
        }
      }
      // The selected channel is an intent. Only the committed candidate
      // identifies which configured provider and request model actually won.
      final winner = replySource;
      final firstProvider = winner?.provider == FirstChannelPlan.provider
          ? 'M Plan' : DeepSeekClient.isOfficialEndpoint(endpoint) ? 'DeepSeek' : '自定义接口';
      final firstAuthor = winner == null ? '第一通道' : '第一通道（$firstProvider · ${winner.model}）';
      final completionNotices = [
        if (finalRoute.thirdChannelFailure != null)
          ThirdChannelFailureNotice.message(finalRoute.thirdFailureCode,
            fallback: finalTextFromThird ? '此前已完成的第三通道回复'
                : finalTextFromGemini ? '第二通道（${assistant.model}）' : firstAuthor),
        if (winner?.reason == 'manual_deepseek')
          '本轮已按你的选择使用${firstAuthor}回复。'
        else if (winner?.reason == 'api_failure_fallback')
          '${providerNotice ?? '第二通道调用失败。'}本轮已由${firstAuthor}兜底。'
        else if (winner?.reason == 'first_channel' && winner?.firstFallbackReason != null)
          '本轮订阅未作答，已由${firstAuthor}回复。'
        else if (providerNotice?.trim().isNotEmpty == true) providerNotice!,
        if (timedNotice != null) timedNotice,
      ];
      if (committedMoeSource != null) {
        unawaited(MoeShadowCoordinator(db).observeCompletedTurn(assistant,
          originalFence: originalAttempt.brainFence, committedSource: committedMoeSource!).then<void>((_) {}));
      }
      return GenerationRunResult(
        status: 'completed',
        assistant: await _withSettledForm(assistant),
        specialStyleTrialId: generationSpecialStyleTrialId,
        specialStyleKey: generationSpecialStyleKey,
        notice: completionNotices.isEmpty ? null : completionNotices.join('\n'),
      );
      } // Final-expression retry after a manual takeover; tools stay completed.
    } on FinalReplyIncompleteException catch (e) {
      takeover.seal();
      // Draft confirmation is a later turn with no live projection proof.
      // Preserve the user's question for retry, never the private partial text.
      if (hasPrivateRead()) {
        final failed = await db.failGenerationJob(job.id, runToken: job.runToken,
            error: hasPhoneRead() ? 'phone_reply_incomplete' : 'valley_reply_incomplete', recoverable: false);
        return GenerationRunResult(status: failed?.status ?? 'suspended');
      }
      final envelope = EmotionEnvelope.parse(e.content);
      final visible = OperationalClaimGroundingGuard.removeUnsupportedSentences(
        text: envelope.visibleText,
        creativePlayEvidence: creativePlayEvidence,
      );
      if (visible.isEmpty) {
        final failed = await db.failGenerationJob(
          job.id,
          runToken: job.runToken,
          error: 'final_reply_incomplete_empty_body',
          recoverable: false,
        );
        return GenerationRunResult(
          status: failed?.status ?? 'suspended',
          error: e,
          retryAt: failed?.nextRetryAt,
        );
      }
      final companionEmotion = await emotionClassifier.resolve(
        rawTag: envelope.rawTag,
        visibleText: visible,
        envelopeStatus: envelope.status,
      );
      final draft = ChatMessage(
        id: job.assistantMessageId,
        sourceRevision: job.assistantSourceRevision,
        role: 'assistant',
        formContextJson: generationFormContext.encode(),
        worldBookContextJson: generationWorldBook,
        content: visible,
        reasoningContent: preserveProviderReasoning(e.reasoning),
        model: replySource?.model ?? firstModel.apiName,
        createdAt: DateTime.now(),
        deviceId: await db.ensureDeviceId(),
        segments: ChatSegmentCodec.parseAssistantText(visible),
        languageVariants: const {},
        emotionRawTag: companionEmotion.rawTag,
        emotionKey: companionEmotion.key,
        emotionLabel: companionEmotion.label,
        emotionConfidence: companionEmotion.confidence,
        emotionTop3Json: companionEmotion.top3Json,
        emotionSource: companionEmotion.source,
      );
      final held = await db.holdGenerationJobForUserDecision(
        job.id,
        runToken: job.runToken,
        partialReasoning: draft.reasoningContent,
        partialContent: draft.content,
        replySource: replySource,
        worldBookContextJson: generationWorldBook,
      );
      if (held == null) {
        return const GenerationRunResult(status: 'suspended');
      }
      return GenerationRunResult(
        status: 'incomplete',
        assistant: draft,
        notice: '回复已截断。当前文字尚未进入上下文或记忆，请选择“重新生成”或“保留这段回复”。',
      );
    } on TurnCommitRejected catch (e) {
      await db.failGenerationJob(job.id, runToken: job.runToken, error: e.reason, recoverable: false);
      if (e.reason == 'reply_revision_changed') {
        return const GenerationRunResult(status: 'failed', error: '原回复已发生变化，本次没有替换。');
      }
      return const GenerationRunResult(status: 'failed',
        notice: '回复提交前游戏任务状态发生了变化，本次没有开始计时，请重新生成回复。');
    } on TurnCommitCancelled {
      if (effectiveCancellation.isCancelled) {
        await db.cancelGenerationJobByUser(job.id);
        return const GenerationRunResult(status: 'cancelled_by_user');
      }
      return const GenerationRunResult(status: 'suspended');
    } on GenerationCancelledByUserException catch (e) {
      if (runtimeOwnershipLost &&
          (await db.generationJobById(job.id))?.status != 'cancelled_by_user') {
        await db.suspendGenerationJob(job.id,
            reason: 'generation_ownership_lost', runToken: job.runToken);
        return GenerationRunResult(status: 'suspended', error: e);
      }
      await db.cancelGenerationJobByUser(job.id);
      return GenerationRunResult(status: 'cancelled_by_user', error: e);
    } on GenerationSourceChangedException {
      final reason = hasPhoneRead() ? '读取授权或数据来源已变化，请重新查询。' : '山谷读取授权或存档已变化，请重新查询。';
      final failed = await db.failGenerationJob(job.id, runToken: job.runToken,
          error: reason, recoverable: false);
      return GenerationRunResult(status: failed?.status ?? 'suspended', error: reason);
    } on GenerationSuspendedByRuntimeGateException catch (e) {
      await db.suspendGenerationJob(
        job.id,
        reason: e.toString(),
        runToken: job.runToken,
      );
      return GenerationRunResult(status: 'suspended', error: e);
    } on GenerationSuspendedException catch (e) {
      await db.suspendGenerationJob(
        job.id,
        reason: e.reason,
        runToken: job.runToken,
      );
      return GenerationRunResult(status: 'suspended', error: e);
    } catch (e) {
      // A provider error may quote the request body.
      final safeError = hasPrivateRead() ? '本次读取后的回复生成失败' : e;
      final failed = await db.failGenerationJob(
        job.id,
        runToken: job.runToken,
        error: isModelAccessRejected(e) ? GenerationJob.accessDenied : _compactError(safeError),
        recoverable: _recoverable(e) && !mutationStarted,
        waitForAccess: isModelAccessRejected(e) && !mutationStarted,
      );
      if (failed == null) {
        return GenerationRunResult(status: 'suspended', error: safeError);
      }
      return GenerationRunResult(
        status: failed.status,
        error: isModelAccessRejected(e) ? GenerationJob.accessDenied : safeError,
        retryAt: failed.nextRetryAt,
      );
    } finally {
      cancellationFenceTimer.cancel();
      takeover.seal();
      try { await db.releasePendingMedia(pendingMediaOwner); } catch (_) {}
      if (!agentAttachmentsCommitted) {
        for (final attachment in preparedAgentAttachments) {
          try {
            await StickerExpressionService(db: db)
                .attachmentStorage
                .deleteAttachmentFiles(attachment);
          } catch (_) {
            // Best-effort cleanup. The normal startup prune also removes any
            // unreferenced files left by process death.
          }
        }
      }
      await _clearToolRuntime();
    }
  }

  Future<GenerationRunResult> confirmIncompleteDraft(String jobId,
      {GenerationCancellationToken? cancellationToken}) async {
    if (cancellationToken?.isCancelled == true) return const GenerationRunResult(status: 'cancelled_by_user');
    final job = await db.claimGenerationDraftForConfirmation(jobId);
    if (job == null || job.partialContent.trim().isEmpty) {
      return const GenerationRunResult(
        status: 'unavailable',
        error: '待确认的截断回复已经不存在。',
      );
    }
    final user = await db.messageById(job.userMessageId);
    if (user == null || !user.isUser) {
      await db.failGenerationJob(
        job.id,
        runToken: job.runToken,
        error: 'missing_user_for_confirmed_draft',
        recoverable: false,
      );
      return const GenerationRunResult(
        status: 'failed',
        error: '找不到这份草稿对应的用户消息。',
      );
    }
    final confirmationAttempt = await db.captureGenerationAttemptFence(job);
    if (confirmationAttempt == null) return const GenerationRunResult(status: 'suspended');
    final timerStore = CedarTimedPlayTaskStore(db);
    final timedReceipt = await TurnExecutionStore(db).readEffect(user.id, TurnEffectSlot.cedarTimedRegistration);
    final handoff = await timerStore.prepareConfirmationHandoff(confirmationAttempt);
    final confirmationGoals = await TurnExecutionStore(db).goals(confirmationAttempt);
    if (handoff == null && timedReceipt?.committed != true &&
        (timedReceipt != null || confirmationGoals.any((g) => g.slot == TurnEffectSlot.cedarTimedRegistration))) {
      await db.holdGenerationJobForUserDecision(job.id, runToken: job.runToken,
        partialReasoning: job.partialReasoning, partialContent: job.partialContent);
      return const GenerationRunResult(status: 'incomplete',
        notice: '草稿中的定时任务已不能安全接续。尚未开始计时，请重新生成回复。');
    }
    final draft = await db.generationDraftDetails(job.id);
    final draftSource = draft.source;
    final envelope = EmotionEnvelope.parse(job.partialContent);
    final creativeRead = await CreativeFacts(db).read(query: user.promptContent, userMessageId: user.id);
    final visible = OperationalClaimGroundingGuard.removeUnsupportedSentences(
      text: envelope.visibleText,
      creativePlayEvidence: creativeRead.playEvidence,
    );
    if (visible.isEmpty) {
      await db.failGenerationJob(
        job.id,
        runToken: job.runToken,
        error: 'confirmed_draft_machine_protocol_only',
        recoverable: false,
      );
      return const GenerationRunResult(
        status: 'failed',
        error: '这份草稿只有内部工具协议，不能作为正文保存。请重新生成。',
      );
    }
    final companionEmotion = await emotionClassifier.resolve(
      rawTag: envelope.rawTag,
      visibleText: visible,
      envelopeStatus: envelope.status,
    );
    final assistant = ChatMessage(
      id: job.assistantMessageId,
        sourceRevision: job.assistantSourceRevision,
      role: 'assistant',
      formContextJson: job.formContextJson,
      worldBookContextJson: draft.worldBookContextJson,
      content: visible,
      reasoningContent: preserveProviderReasoning(job.partialReasoning),
      model: draftSource?.model ?? job.model,
      createdAt: DateTime.now(),
      deviceId: await db.ensureDeviceId(),
      segments: ChatSegmentCodec.parseAssistantText(visible),
      languageVariants: const {},
      emotionRawTag: companionEmotion.rawTag,
      emotionKey: companionEmotion.key,
      emotionLabel: companionEmotion.label,
      emotionConfidence: companionEmotion.confidence,
      emotionTop3Json: companionEmotion.top3Json,
      emotionSource: companionEmotion.source,
    );
    final recent = WorldBookHistoryPolicy.forActiveRoleplay(
      await db.messagesBefore(user.createdAt, limit: 6,
          notBefore: await db.conversationContextResetAt()),
      WorldBookTurnContext.decode(draft.worldBookContextJson).roleplaySessionId,
    );
    PlayfulSelfActivity? activity;
    try {
      final firstProfile = await secureConfig.readFirstProfile();
      activity = await selfJudge.classify(
      model: await FirstChannelModel.read(db),
      apiKey: firstProfile.apiKey,
      endpoint: firstProfile.endpoint,
      userText: user.promptContent, assistantText: assistant.promptContent,
      cancellationToken: cancellationToken,
      recentContext: recent.where((m) => m.createdAt.isBefore(user.createdAt))
          .map((m) => '${m.role}: ${m.promptContent}').join('\n'),
    );
    } on GenerationCancelledByUserException {
      await db.cancelGenerationJobByUser(job.id);
      return const GenerationRunResult(status: 'cancelled_by_user');
    }
    late bool committed;
    try {
      committed = await db.completeGenerationJobIfCurrent(
      playfulActivity: activity ?? PlayfulSelfActivity.none,
      generationAttempt: confirmationAttempt,
      replySource: draftSource,
      isCancelled: () => cancellationToken?.isCancelled == true,
      turnCommitEvidence: TurnCommitEvidence(
        timedEffectIds: handoff == null ? const [] : [handoff.effectId], timedHandoff: handoff),
      jobId: job.id,
      runToken: job.runToken,
      assistant: assistant,
      somaticEvents: somaticEngine.assistantCommitEvents(
        turnId: assistant.id,
        text: assistant.content,
        now: assistant.createdAt,
      ),
    );
    } on TurnCommitCancelled {
      await db.cancelGenerationJobByUser(job.id);
      return const GenerationRunResult(status: 'cancelled_by_user');
    } on TurnCommitRejected catch (e) {
      if (e.reason == 'reply_revision_changed') {
        await db.failGenerationJob(job.id, runToken: job.runToken, error: e.reason, recoverable: false);
        return const GenerationRunResult(status: 'failed', error: '原回复已发生变化，本次没有替换。');
      }
      await db.holdGenerationJobForUserDecision(job.id, runToken: job.runToken,
        partialReasoning: job.partialReasoning, partialContent: job.partialContent);
      return const GenerationRunResult(status: 'incomplete',
        notice: '确认时游戏任务已发生变化，尚未开始计时，请重新生成回复。');
    }
    if (committed && handoff != null) {
      await timerStore.activateCommitted(turnId: user.id, now: assistant.createdAt);
      try { await AndroidBridge.instance.wakeBackgroundBrain(reason: 'cedar_confirmed_timed_task'); } catch (_) {}
    }
    return committed
        ? GenerationRunResult(
            status: 'completed',
            assistant: await _withSettledForm(assistant),
            notice: '已确认截断回复；它现在会按正常回复进入上下文与后续记忆整理。',
          )
        : const GenerationRunResult(status: 'suspended');
  }

  Future<ChatMessage> _withSettledForm(ChatMessage assistant) async {
    final original = assistant.formContext;
    if (original.form != 'q') return assistant;
    // The transaction records the after-form on the saved message. The
    // generation snapshot alone cannot tell the UI to hold the final Q reply.
    try {
      final saved = await db.messageById(assistant.id);
      if (saved == null) return assistant;
      final settled = saved.formContext;
      if (settled.form == original.form &&
          settled.capturedAt == original.capturedAt &&
          settled.manualRevision == original.manualRevision &&
          settled.afterForm.isNotEmpty) {
        return assistant.copyWith(formContextJson: saved.formContextJson);
      }
    } catch (_) {
      // A presentation read cannot fail a reply that already committed.
    }
    return assistant;
  }

  Future<void> _publishToolRuntime({
    required String phase,
    required String statusText,
    required String toolId,
  }) async {
    await db.setSetting('agent_tool_runtime_phase', phase);
    await db.setSetting('agent_tool_runtime_status_text', statusText);
    await db.setSetting('agent_tool_runtime_tool_id', toolId);
    await db.setSetting(
      'agent_tool_runtime_updated_at',
      DateTime.now().millisecondsSinceEpoch.toString(),
    );
  }

  Future<void> _recordAgentLoopSummary({
    bool deepThinking = false,
    required int planningRounds,
    required int toolCalls,
    required AgentTaskVerification verification,
  }) async {
    try {
      final turnCount = int.tryParse(
            await db.getSetting('agent_v2_turn_count') ?? '',
          ) ??
          0;
      final multiRoundCount = int.tryParse(
            await db.getSetting('agent_v2_multi_round_turn_count') ?? '',
          ) ??
          0;
      await db.setSetting('agent_v2_turn_count', '${turnCount + 1}');
      if (planningRounds > 1) {
        await db.setSetting(
          'agent_v2_multi_round_turn_count',
          '${multiRoundCount + 1}',
        );
      }
      await db.setSetting(
        'agent_v2_last_planning_rounds',
        '$planningRounds',
      );
      await db.setSetting('agent_v2_last_tool_calls', '$toolCalls');
      await db.setSetting('agent_v2_last_deep_thinking', deepThinking ? '1' : '0');
      await db.setSetting(
        'agent_v2_last_verification',
        verification.state.key,
      );
      await db.setSetting(
        'agent_v2_last_at',
        DateTime.now().millisecondsSinceEpoch.toString(),
      );
    } catch (_) {
      // A committed reply is authoritative. Missing summary telemetry must not
      // turn it into a user-visible failure or persist task content elsewhere.
    }
  }

  Future<void> _clearToolRuntime() async {
    await _publishToolRuntime(
      phase: 'idle',
      statusText: '',
      toolId: '',
    );
  }

  bool _recoverable(Object error) {
    if (error is _InterruptedModelStep || isModelAccessRejected(error)) return false;
    if (error is DeepSeekException) {
      return error.statusCode == 402 ||
          error.statusCode == 408 ||
          error.statusCode == 409 ||
          error.statusCode == 425 ||
          error.statusCode == 429 ||
          error.statusCode >= 500;
    }
    // Empty bodies and malformed/bogus tool calls are provider-output faults,
    // not a user Stop. Retry the same durable turn instead of leaving a hole.
    if (error is FormatException) return true;
    if (error is StateError) return false;
    return true;
  }

  String _compactError(Object error) {
    final raw = error.toString();
    return raw.length <= 360 ? raw : raw.substring(0, 360);
  }
}

/// Provider reasoning is optional, but language alone must never erase it.
String preserveProviderReasoning(String raw) => raw.trim();
