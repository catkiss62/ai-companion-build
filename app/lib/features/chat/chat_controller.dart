import '../../core/media/chat_image_tiles.dart';
import 'chat_timeline_revision.dart';
import '../../core/diagnostics/chat_display_trace.dart';
import '../singing/singing_chat_records.dart';
import '../singing/singing_request.dart';
import '../singing/singing_service.dart';
import 'package:ai_companion_localfirst/core/presentation/inline_feedback.dart';
import '../../core/ai/routed_vision_client.dart';
import '../../core/ai/final_reply_control.dart';
import '../../core/ai/first_channel_model.dart';
import 'dart:async';
import 'dart:io';
import '../../core/creative/creative_play.dart';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../core/agent/agent_tool.dart';
import '../../core/ai/deepseek_client.dart';
import '../../core/ai/durable_generation_recovery.dart';
import '../../core/ai/durable_generation_runner.dart';
import '../../core/ai/generation_cancellation.dart';
import '../../core/ai/memory_extractor.dart';
import '../../core/ai/message_language_variant_service.dart';
import '../../core/ai/model_profile.dart';
import '../../core/ai/nsfw_context_router.dart';
import '../../core/ai/qwen_vision_client.dart';
import '../../core/database/app_database.dart';
import '../../core/database/brain_work_fence.dart';
import '../../core/database/conversation_source_store.dart';
import '../../core/diagnostics/attachment_pipeline_telemetry.dart';
import '../../core/diagnostics/model_usage_telemetry.dart';
import '../../core/diagnostics/provider_health.dart';
import '../../core/diagnostics/third_channel_failure_notice.dart';
import '../../core/diagnostics/vision_failure_presentation.dart';
import '../../core/diagnostics/visible_reasoning_language_telemetry.dart';
import '../../core/desire/desire_core_policy.dart';
import '../../core/desire/desire_engine.dart';
import '../../core/desire/proactive_rhythm_engine.dart';
import '../../core/desire/thought_consolidation_engine.dart';
import '../../core/desire/thought_lifecycle_engine.dart';
import '../../core/emotion/emotion_contract.dart';
import '../../core/maintenance/long_running_maintenance_engine.dart';
import '../../core/integration/moe_shadow_coordinator.dart';
import '../../core/memory/memory_maintenance_engine.dart';
import '../../core/memory/phase2b_consolidation_engine.dart';
import '../../core/models/chat_message.dart';
import '../../core/models/companion_album.dart';
import '../../core/models/chat_language_variant.dart';
import '../../core/models/chat_segment.dart';
import '../../core/models/message_attachment.dart';
import '../../core/models/generation_job.dart';
import '../../core/models/desire_state.dart';
import '../../core/perception/perception_engine.dart';
import '../../core/platform/android_bridge.dart';
import '../../core/phone/album_perceptual_hash.dart';
import '../../core/presentation/chat_visuals.dart';
import '../../core/presentation/generation_presentation_policy.dart';
import '../../core/relationship/relationship_assimilator.dart';
import '../../core/storage/secure_config.dart';
import '../../core/storage/message_attachment_storage.dart';
import '../../core/storage/shared_media_lock.dart';
import '../../core/storage/companion_album_storage.dart';
import '../../core/storage/generated_image_library.dart';
import '../../core/stickers/sticker_pack.dart';
import '../../core/stickers/sticker_pack_storage.dart';
import '../../core/sync/transfer_freeze_presentation.dart';
import '../../core/tts/emotion_sound_service.dart';
import '../../core/tts/tts_playback_queue.dart';
import '../../core/tts/tts_policy.dart';
import '../../core/tts/tts_provider.dart';
import '../../core/tts/tts_service.dart';
import '../../core/tts/proactive_speech_delivery.dart';

class ChatController extends ChangeNotifier {
  static const _persistentFallbackNoticeKey =
      'chat_persistent_gemini_fallback_notice';
  ChatController({
    AppDatabase? db,
    DeepSeekClient? client,
    QwenVisionClient? visionClient,
    SecureConfig? secureConfig,
    AndroidBridge? android,
    MessageAttachmentStorage? attachmentStorage,
    EmotionSoundService? emotionSoundService,
    this.externalRecoveryOrchestrator = false,
  })  : db = db ?? AppDatabase.instance,
        client = client ??
            DeepSeekClient(
              abortWhen: () async =>
                  !await (db ?? AppDatabase.instance).brainWorkAllowed(),
              onUsage: (event) => ModelUsageTelemetry.record(
                db ?? AppDatabase.instance,
                event,
              ),
            ),
        visionClient = visionClient ?? RoutedVisionClient(secure: secureConfig, db: db),
        secureConfig = secureConfig ?? SecureConfig.instance,
        android = android ?? AndroidBridge.instance,
        attachmentStorage = attachmentStorage ?? MessageAttachmentStorage(db: db) {
    desireEngine = DesireEngine(this.db);
    thoughtLifecycle = ThoughtLifecycleEngine(db: this.db);
    thoughtConsolidation = ThoughtConsolidationEngine(this.db);
    proactiveRhythm =
        ProactiveRhythmEngine(db: this.db, lifecycle: thoughtLifecycle);
    generationRunner = DurableGenerationRunner(
      db: this.db,
      client: this.client,
      secureConfig: this.secureConfig,
    );
    generationRecovery = DurableGenerationRecovery(
      db: this.db,
      runner: generationRunner,
    );
    languageVariantService = MessageLanguageVariantService.standard(
      db: this.db,
      client: this.client,
      secureConfig: this.secureConfig,
    );
    ttsService = TtsService(db: this.db);
    emotionSounds =
        emotionSoundService ?? EmotionSoundService(db: this.db);
    ttsPlayback = TtsPlaybackQueue(
      service: ttsService,
      onStateChanged: (state) {
        ttsState = state;
        _safeNotify();
      },
    );
    perceptionEngine = PerceptionEngine(
      db: this.db,
      android: this.android,
      desire: desireEngine,
    );
    relationshipAssimilator =
        RelationshipAssimilator(db: this.db);
    memoryMaintenance = MemoryMaintenanceEngine(this.db);
    phase2bConsolidation = Phase2BConsolidationEngine(this.db);
    longMaintenance = LongRunningMaintenanceEngine(this.db);
    memoryExtractor = MemoryExtractor(
      db: this.db,
      client: this.client,
      desireEngine: desireEngine,
    );
  }

  final AppDatabase db;
  final DeepSeekClient client;
  final QwenVisionClient visionClient;
  final SecureConfig secureConfig;
  final AndroidBridge android;
  final MessageAttachmentStorage attachmentStorage;
  final bool externalRecoveryOrchestrator;
  late final DesireEngine desireEngine;
  late final ThoughtLifecycleEngine thoughtLifecycle;
  late final ThoughtConsolidationEngine thoughtConsolidation;
  late final ProactiveRhythmEngine proactiveRhythm;
  late final DurableGenerationRunner generationRunner;
  late final DurableGenerationRecovery generationRecovery;
  late final MessageLanguageVariantService languageVariantService;
  late final MemoryExtractor memoryExtractor;
  late final TtsService ttsService;
  late final EmotionSoundService emotionSounds;
  late final TtsPlaybackQueue ttsPlayback;
  late final proactiveSpeech = ProactiveSpeechDelivery(db);
  late final PerceptionEngine perceptionEngine;
  late final RelationshipAssimilator relationshipAssimilator;
  late final MemoryMaintenanceEngine memoryMaintenance;
  late final Phase2BConsolidationEngine phase2bConsolidation;
  late final LongRunningMaintenanceEngine longMaintenance;
  final Uuid _uuid = Uuid();
  final Map<String, int> _preparingLanguageVariants = {};
  final Set<String> _discardedImageMessageIds = <String>{};

  List<ChatMessage> messages = [];
  List<GenerationInterruption> generationInterruptions = [];
  Map<String, List<AgentToolOutcomeRecord>> toolOutcomesByAssistantMessage =
      const <String, List<AgentToolOutcomeRecord>>{};
  Map<String, List<AgentToolOutcomeRecord>> toolOutcomesByJob =
      const <String, List<AgentToolOutcomeRecord>>{};
  bool loading = true;
  bool sending = false;
  bool externalGenerationActive = false;
  bool savingImage = false;
  bool analyzingImage = false;
  bool recoveringGeneration = false;
  bool cancellingGeneration = false;
  String streamingReasoning = '';

  // Changes only after a new ordinary user message has been committed.
  // Notifications, typing, failed submissions and replayed IDs don't count.
  int _acceptedTurn = 0;
  int get acceptedTurn => _acceptedTurn;
  String streamingContent = '';
  AgentToolActivity? agentActivity;
  List<AgentToolActivity> agentActivities = <AgentToolActivity>[];
  String? error;
  late final _hint = InlineFeedback(_safeNotify);
  String? get temporaryHint => _hint.text;

  void _showTemporaryHint(String text) {
    if (_disposed) return;
    _hint.replace(text, temporary: true);
    _safeNotify();
  }

  void dismissError() {
    error = null;
    _safeNotify();
  }

  String? notice;
  String? _draftNotice;
  static const _blockedByDraft = '请先处理上一条截断回复，再发送新消息。';
  (String, int, DateTime)? _draftStamp;
  String? _visionFallbackMessageId;
  bool _visionFallbackUsedPlan = false;
  String? get visionFallbackNotice => _visionFallbackMessageId == null
      ? null
      : _visionFallbackUsedPlan ? '千问未完成此图，已改用 M Plan 识图。' : '千问未完成此图，已改用 DS 识图。';

  void dismissVisionFallbackNotice() {
    _visionFallbackMessageId = null;
    _safeNotify();
  }
  ChatMessage? incompleteReplyDraft;
  ({String jobId, int attempts, DateTime updatedAt, BrainWorkFence fence})?
      _translatedDraftOwner;
  String? incompleteReplyJobId;
  bool deepThinking = false;

  Future<void>? _thinkingWrite;
  int _thinkingRevision = 0;

  Future<void> setDeepThinking(bool value) {
    final revision = ++_thinkingRevision;
    final previous = _thinkingWrite;
    Future<void> save() async {
      await previous;
      try {
        await db.setSetting('deep_thinking_enabled', value ? '1' : '0');
        deepThinking = value;
        _safeNotify();
      } catch (_) {
        _showTemporaryHint('未能保存深度思考设置，请重试。');
      } finally {
        if (revision == _thinkingRevision) _thinkingWrite = null;
      }
    }
    return _thinkingWrite = save();
  }

  Future<void> refreshDeepThinking() async {
    final revision = _thinkingRevision;
    await _thinkingWrite;
    final enabled = await db.getSetting('deep_thinking_enabled') == '1';
    if (_disposed || revision != _thinkingRevision || enabled == deepThinking) return;
    deepThinking = enabled;
    _safeNotify();
  }

  DeepSeekModelProfile model = DeepSeekModelProfile.flash;
  ReasoningEffort effort = ReasoningEffort.high;
  bool nsfwActive = false;
  bool nsfwRouting = false;
  TtsQueueState ttsState = TtsQueueState.idle;
  Timer? _petSpeechHeartbeat;
  bool _disposed = false;
  bool _lensOpen = false;
  int _lensAudioEpoch = 0;

  void setLensOpen(bool value) {
    _lensOpen = value;
    if (value) {
      _lensAudioEpoch++;
      unawaited(_stopTurnAudio());
    }
  }

  int _recoveryScheduleEpoch = 0;
  bool _secondChannelEnabled = false;
  bool _thirdChannelEnabled = false;
  FinalReplyControl? _activeReplyControl;
  bool _externalDeepSeekSelected = false;
  String? _externalReplyJobId;
  bool failedReplyAvailable = false;
  GenerationCancellationToken? _activeGenerationCancellation;
  String? _activeGenerationJobId;
  String? _activeGenerationAssistantMessageId;
  String? _externalGenerationAssistantMessageId;
  String _lastPetConversationState = '';
  bool _petGenerationActive = false;
  String? _analyzingImageMessageId;

  String? get activeGenerationAssistantMessageId =>
      _activeGenerationAssistantMessageId ??
      _externalGenerationAssistantMessageId;

  bool get showManualReplyControl => (_secondChannelEnabled || _thirdChannelEnabled) && (generationActive || failedReplyAvailable) &&
      (_activeReplyControl != null || externalGenerationActive || failedReplyAvailable) && !cancellingGeneration;

  bool get manualDeepSeekSelected =>
      _activeReplyControl?.requested ?? _externalDeepSeekSelected;

  bool get canUseDeepSeekForCurrentReply => showManualReplyControl &&
      (_activeReplyControl?.accepting ?? !_externalDeepSeekSelected);

  Object? get manualReplyIdentity => _activeReplyControl ?? _externalReplyJobId;

  Future<void> useDeepSeekForCurrentReply({Object? expectedReplyIdentity}) async {
    if (expectedReplyIdentity != null && expectedReplyIdentity != manualReplyIdentity) return;
    if (!canUseDeepSeekForCurrentReply) return;
    final control = _activeReplyControl;
    if (control != null && !control.requestDeepSeek()) return;
    _externalDeepSeekSelected = true;
    _safeNotify();
    final jobId = _activeGenerationJobId ?? _externalReplyJobId;
    if (jobId != null) {
      final wasFailed = failedReplyAvailable;
      final before = await db.generationJobById(jobId);
      if (wasFailed && !await db.retryFailedGenerationJob(jobId, useDeepSeek:true)) {
        _externalDeepSeekSelected = false;
        _showTemporaryHint('这条回复状态已变化，请稍后重试。');
        return;
      }
      final accepted = wasFailed || await db.selectDeepSeekForGeneration(jobId);
      if (!accepted && control == null) {
        // A completed transaction wins over a click arriving afterwards.
        _externalDeepSeekSelected = false;
      }
      if (accepted && control == null && (wasFailed || before?.status == 'retry_wait')) {
        failedReplyAvailable = false;
        error = null;
        // This is an explicit user action, not an automatic retry. Wake the
        // same durable turn now; its existing tool receipts remain intact.
        await resumePendingGeneration();
        await syncExternalMessages();
      }
    }
    _safeNotify();
  }

  bool get generationActive => sending || externalGenerationActive || cancellingGeneration;

  // A pending reroll restored from +615 can still have the earlier row.
  // It must not cover the streaming draft or appear as the new reply.
  int? _replacementRevision;
  bool _previousRevision(ChatMessage message) =>
      message.id == activeGenerationAssistantMessageId &&
      message.sourceRevision < (_replacementRevision ?? 0);

  bool get showGenerationDraft => GenerationPresentationPolicy.showDraft(
        generationActive: generationActive || failedReplyAvailable,
        assistantMessageId: activeGenerationAssistantMessageId,
        committedMessageIds: messages.where((m) => !_previousRevision(m)).map((m) => m.id),
      );

  List<ChatTimelineItem> get timelineItems {
    final items = <ChatTimelineItem>[
      for (final message in messages)
        if (message.id != incompleteReplyDraft?.id && !_previousRevision(message))
          ChatTimelineItem.message(message),
      for (final marker in generationInterruptions)
        if (messages.isEmpty || !marker.createdAt.isBefore(messages.first.createdAt))
        ChatTimelineItem.interruption(marker),
      if (incompleteReplyDraft != null)
        ChatTimelineItem.message(incompleteReplyDraft!),
    ];
    items.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return items;
  }

  bool get agentToolActive => agentActivity?.active ?? false;

  void _applyAgentToolActivity(AgentToolActivity activity) {
    agentActivity = activity;
    final activeIndex = agentActivities.lastIndexWhere(
      (item) => item.toolId == activity.toolId && item.active,
    );
    if (activeIndex >= 0) {
      agentActivities = <AgentToolActivity>[
        ...agentActivities.take(activeIndex),
        activity,
        ...agentActivities.skip(activeIndex + 1),
      ];
    } else {
      agentActivities = <AgentToolActivity>[...agentActivities, activity];
    }
    _safeNotify();
  }

  List<AgentToolOutcomeRecord> toolOutcomesForMessage(String messageId) =>
      toolOutcomesByAssistantMessage[messageId] ??
      const <AgentToolOutcomeRecord>[];

  List<AgentToolOutcomeRecord> toolOutcomesForJob(String jobId) =>
      toolOutcomesByJob[jobId] ?? const <AgentToolOutcomeRecord>[];

  Future<void> _loadToolOutcomes() async {
    final records = await db.recentAgentToolOutcomeRecords();
    final byMessage = <String, List<AgentToolOutcomeRecord>>{};
    final byJob = <String, List<AgentToolOutcomeRecord>>{};
    for (final record in records) {
      byMessage
          .putIfAbsent(record.assistantMessageId, () => <AgentToolOutcomeRecord>[])
          .add(record);
      byJob
          .putIfAbsent(record.jobId, () => <AgentToolOutcomeRecord>[])
          .add(record);
    }
    toolOutcomesByAssistantMessage = byMessage;
    toolOutcomesByJob = byJob;
  }

  TtsPlaybackPhase ttsPhaseForMessage(String messageId) {
    if (ttsState.ownerId != messageId) return TtsPlaybackPhase.idle;
    return ttsState.phase;
  }

  bool languageVariantPreparing(String messageId, ChatLanguage language) =>
      _preparingLanguageVariants.containsKey('$messageId:${language.key}');

  TtsPlaybackPhase get activeGenerationTtsPhase {
    final messageId = _activeGenerationAssistantMessageId;
    if (messageId == null || ttsState.ownerId != messageId) {
      return TtsPlaybackPhase.idle;
    }
    if (messages.any((message) => message.id == messageId)) {
      return TtsPlaybackPhase.idle;
    }
    return ttsState.phase;
  }

  void _safeNotify() {
    if (_disposed) return;
    if (ttsState.phase == TtsPlaybackPhase.playing) {
      _petSpeechHeartbeat ??= Timer.periodic(
        const Duration(seconds: 2),
        (_) => _publishPetConversationStateInternal(force: true),
      );
    } else {
      _petSpeechHeartbeat?.cancel();
      _petSpeechHeartbeat = null;
    }
    _publishPetConversationState();
    notifyListeners();
  }

  // The committed form controls the next turn; this only holds the current
  // reply's portrait until the relevant playback or text presentation ends.
  ({String replyId, int revision, bool voice})? _smallFormTail;

  // Only the local runner installs a matching text or voice tail. A cancelled
  // turn must release its portrait even while the database lease drains.
  String? get localFormReplyId {
    if (!sending || cancellingGeneration ||
        _activeGenerationCancellation?.isCancelled == true) return null;
    return _activeGenerationAssistantMessageId;
  }

  void _holdFinalSmallForm(ChatMessage reply, {required bool voice}) {
    if (reply.id != localFormReplyId) return;
    final form = reply.formContext;
    if (form.form == 'q' && form.afterForm == 'normal') {
      _smallFormTail = (
        replyId: reply.id,
        revision: form.manualRevision,
        voice: voice,
      );
    }
  }

  bool holdsSmallForm(int manualRevision, {required bool presentingText}) {
    final tail = _smallFormTail;
    return tail != null &&
        tail.replyId == latestDialogueMessage?.id &&
        tail.revision == manualRevision &&
        (tail.voice || presentingText);
  }

  void smallFormTextPresented(String id) {
    if (_smallFormTail?.voice == false) _finishSmallFormTail(id);
  }

  void _finishSmallFormTail([String? id]) {
    final tail = _smallFormTail;
    if (tail == null || (id != null && tail.replyId != id)) return;
    _smallFormTail = null;
    _safeNotify();
  }

  Future<void> _stopTurnAudio() async {
    _finishSmallFormTail();
    await Future.wait<void>([
      ttsPlayback.stop(),
      emotionSounds.stop(),
    ]);
  }

  Future<void> _ignorePetStateSync(Future<void> operation) async {
    try {
      await operation;
    } catch (_) {
      // Pet expression is best-effort and must never block the chat UI.
    }
  }

  void _publishPetConversationState() => _publishPetConversationStateInternal();

  void _publishPetConversationStateInternal({bool force = false}) {
    final generationPhase = !_petGenerationActive
        ? 'idle'
        : streamingContent.isNotEmpty
            ? 'answering'
            : cancellingGeneration
                ? 'cancelling'
                : 'thinking';
    final ttsPhase = switch (ttsState.phase) {
      TtsPlaybackPhase.synthesizing => 'synthesizing',
      TtsPlaybackPhase.playing => 'playing',
      TtsPlaybackPhase.idle => 'idle',
    };
    final stateKey = '$_petGenerationActive|$generationPhase|$ttsPhase';
    if (!force && stateKey == _lastPetConversationState) return;
    _lastPetConversationState = stateKey;
    unawaited(
      _ignorePetStateSync(
        android.setPetConversationState(
          generationActive: _petGenerationActive,
          generationPhase: generationPhase,
          ttsPhase: ttsPhase,
        ),
      ),
    );
  }

  Future<void> initialize() async {
    try {
      await db.ensureReady();
      model = await FirstChannelModel.read(db);
      effort = await FirstChannelModel.readEffort(db);
      _secondChannelEnabled = (await secureConfig.readChatProvider()).isGeminiRelay;
      _thirdChannelEnabled = await _readThirdEnabled();
      nsfwActive = (await db.getSetting('nsfw_active')) == '1';
      await refreshDeepThinking();
      messages = await db.recentMessages(limit: 120);
      generationInterruptions =
          await db.recentGenerationInterruptions(limit: 20);
      await _loadToolOutcomes();
      final persistedNotice =
          (await db.getSetting(_persistentFallbackNoticeKey))?.trim() ?? '';
      if (persistedNotice.isNotEmpty) notice = persistedNotice;
      await _restoreIncompleteReplyDraft();
      unawaited(attachmentStorage.cleanOldDrafts());
      unawaited(_pruneOrphanAttachmentFiles());
      unawaited(
        MoeShadowCoordinator(db)
            .reconcileRecentCommittedTurns()
            .catchError((_) {}),
      );
      loading = false;
      _safeNotify();

      if (!externalRecoveryOrchestrator) {
        unawaited(_runStartupMaintenanceSafely());
        unawaited(_scheduleGenerationRecovery());
        _resumeUnfinishedVisionWhenIdle();
      }
    } catch (e) {
      loading = false;
      error = '聊天初始化失败：$e';
      _safeNotify();
    }
  }

  Future<void> _runStartupMaintenanceSafely() async {
    final tasks = <Future<void> Function()>[
      () async => thoughtConsolidation.maybeRun(),
      () async => relationshipAssimilator.assimilatePending(),
      () async => memoryMaintenance.maybeRun(),
      () async => phase2bConsolidation.maybeRun(),
      () async => longMaintenance.maybeRun(),
      () async => memoryExtractor.drainPendingSafely(),
    ];
    for (final task in tasks) {
      try {
        await task();
      } catch (e) {
        // Maintenance is deliberately best-effort. A maintenance fault must not
        // leave the user staring at an endless chat loading spinner.
        final text = e.toString();
        await db.setSetting(
          'last_chat_startup_maintenance_error',
          text.length <= 320 ? text : text.substring(0, 320),
        );
      }
    }
  }

  Future<void> _pruneOrphanAttachmentFiles() async {
    try {
      await attachmentStorage.pruneUnreferencedFiles(db: db);
    } catch (_) {
      // File reconciliation is best-effort and must never block chat startup.
    }
  }

  Future<void> reload() async {
    await refreshDeepThinking();
    messages = await db.recentMessages(limit: 120);
    generationInterruptions =
        await db.recentGenerationInterruptions(limit: 20);
    await _loadToolOutcomes();
    await _restoreIncompleteReplyDraft();
    _safeNotify();
  }

  void _clearIncompleteReplyDraft() {
    _translatedDraftOwner = null;
    _draftStamp = null;
    incompleteReplyDraft = null;
    incompleteReplyJobId = null;
    if (notice == _draftNotice) notice = null;
    _draftNotice = null;
    if (error == _blockedByDraft) error = null;
  }

  Future<void> _restoreIncompleteReplyDraft({ChatMessage? generated}) async {
    final before = incompleteReplyDraft;
    final translated = _translatedDraftOwner;
    final sameRuntime = translated != null && await db.brainWorkFenceCurrent(translated.fence);
    final job = await db.blockingGenerationJob();
    final draftInfo = job?.status == 'awaiting_confirmation'
        ? await db.generationDraftDetails(job!.id) : null;
    if (_disposed || !identical(before, incompleteReplyDraft)) return;
    if (job?.status != 'awaiting_confirmation' ||
        job!.partialContent.trim().isEmpty) {
      _clearIncompleteReplyDraft();
      return;
    }
    final visible = EmotionEnvelope.streamingVisible(job.partialContent);
    final stamp = (job.id, job.attempts, job.updatedAt);
    if (notice == _draftNotice || (notice == null && _draftStamp != stamp)) {
      _draftNotice = '回复已截断。当前文字尚未进入上下文或记忆，请选择“重新生成”或“保留这段回复”。';
      notice = _draftNotice;
    }
    _draftStamp = stamp;
    if (translated != null && sameRuntime && translated.jobId == job.id &&
        translated.attempts == job.attempts && translated.updatedAt == job.updatedAt &&
        incompleteReplyJobId == job.id && incompleteReplyDraft?.content == visible &&
        incompleteReplyDraft?.sourceRevision == job.assistantSourceRevision) {
      return;
    }
    _translatedDraftOwner = null;
    incompleteReplyJobId = job.id;
    incompleteReplyDraft = generated != null && generated.id == job.assistantMessageId &&
        generated.sourceRevision == job.assistantSourceRevision && generated.content == visible &&
        generated.reasoningContent == job.partialReasoning
        ? generated : ChatMessage(
      sourceRevision: job.assistantSourceRevision,
      id: job.assistantMessageId,
      role: 'assistant',
      formContextJson: job.formContextJson,
      content: visible,
      reasoningContent: job.partialReasoning,
      model: draftInfo?.source?.model ?? job.model,
      worldBookContextJson: draftInfo?.worldBookContextJson ?? '',
      createdAt: job.updatedAt,
      segments: ChatSegmentCodec.parseAssistantText(visible),
    );
  }

  Future<void> _incrementOverlayUnread(String messageId) async {
    try {
      await android.incrementMessageUnread(messageId);
    } catch (_) {
      // The durable assistant commit is authoritative; badge delivery is
      // cosmetic and must never turn a completed reply into an error.
    }
  }

  /// Refreshes messages written by another engine (native overlay/background).
  /// Returns true only when the visible tail actually changed.
  static bool sameExternalMessages(List<ChatMessage> previous, List<ChatMessage> next) {
    if (previous.length != next.length) return false;
    for (var i = 0; i < next.length; i++) {
      final a = previous[i], b = next[i];
      if (a.id != b.id || a.sourceRevision != b.sourceRevision || a.content != b.content ||
          a.attachments.length != b.attachments.length) return false;
      for (var j = 0; j < b.attachments.length; j++) {
        if (!a.attachments[j].sameStoredFields(b.attachments[j])) return false;
      }
    }
    return true;
  }

  final _timelineRevision = ChatTimelineRevision();
  Object? _lastTimelineRevision;
  List<ChatMessage>? _checkedMessages;
  bool _checkedWhileSending = false;
  int _timelineReads = 0;
  @visibleForTesting
  int get timelineReads => _timelineReads;

  final _draftProgress = ValueNotifier<int>(0);
  Listenable get draftProgress => _draftProgress;
  final displayTrace = ChatDisplayTrace();

  void _notifyDraft() {
    if (_disposed) return;
    _publishPetConversationState();
    _draftProgress.value++;
  }

  Future<bool>? _externalSync;

  // Only the manual fallback control needs these two secure settings. A
  // visible job can stay unchanged across many 400 ms timeline checks.
  int _replyControlsVisit = 0;
  (String, String, int, int)? _controlsReadFor;

  void invalidateExternalReplyControls() => _replyControlsVisit++;

  Future<bool> syncExternalMessages() {
    if (_disposed) return Future.value(false);
    // Refresh-on-open and the polling timer can overlap on a busy database.
    if (_externalSync != null) return _externalSync!;
    final reads = _timelineReads;
    final clock = Stopwatch()..start();
    return _externalSync = _readExternalMessages().whenComplete(() {
      displayTrace.sync(clock.elapsedMilliseconds, full: reads != _timelineReads);
      _externalSync = null;
    });
  }

  Future<bool> _readExternalMessages() async {
    var runtimeChanged = false;
    var draftChanged = false;
    final persistedNotice =
        (await db.getSetting(_persistentFallbackNoticeKey))?.trim() ?? '';
    if (persistedNotice.isNotEmpty && persistedNotice != notice) {
      notice = persistedNotice;
      runtimeChanged = true;
    }
    if (!sending) {
      final job = await db.blockingGenerationJob() ??
          await db.failedGenerationNeedingAttention();
      if (_disposed || sending) return false;
      if (job == null || job.status == 'awaiting_confirmation') {
        _controlsReadFor = null;
      } else {
        final key = (job.id, job.status, job.assistantSourceRevision, _replyControlsVisit);
        if (_controlsReadFor != key) {
          final second = (await secureConfig.readChatProvider()).isGeminiRelay;
          final third = await _readThirdEnabled();
          if (_disposed || sending) return false;
          runtimeChanged = runtimeChanged || second != _secondChannelEnabled ||
              third != _thirdChannelEnabled;
          _secondChannelEnabled = second;
          _thirdChannelEnabled = third;
          _controlsReadFor = key;
        }
      }
      final selected = job != null &&
          await db.getSetting(FinalReplyControl.settingKey) == job.id;
      runtimeChanged = runtimeChanged || _externalDeepSeekSelected != selected || _externalReplyJobId != job?.id;
      _externalDeepSeekSelected = selected;
      _externalReplyJobId = job?.id;
      final awaitingDecision = job?.status == 'awaiting_confirmation';
      final previousDraft = _draftStamp;
      if (awaitingDecision || incompleteReplyDraft != null) await _restoreIncompleteReplyDraft();
      if (_disposed || sending) return false;
      runtimeChanged = runtimeChanged || previousDraft != _draftStamp;
      _replacementRevision = job?.completedAt != null ? job?.assistantSourceRevision : null;
      final nextFailed = job?.status == 'failed';
      runtimeChanged = runtimeChanged || failedReplyAvailable != nextFailed;
      failedReplyAvailable = nextFailed;
      final nextActive = job != null && !awaitingDecision && !nextFailed;
      final nextReasoning = awaitingDecision ? '' : job?.partialReasoning ?? '';
      // Durable checkpoints may already contain the provider candidate body.
      // Ordinary chat must not expose it before the guarded final commit; the
      // app-local typewriter will present the single approved body afterwards.
      const nextContent = '';
      final nextAssistantId = awaitingDecision ? null : job?.assistantMessageId;
      final statusText = nextActive
          ? (job!.waitingStatusText.isNotEmpty ? job.waitingStatusText :
              await db.getSetting('agent_tool_runtime_status_text') ?? '')
          : '';
      draftChanged = streamingReasoning != nextReasoning || streamingContent != nextContent;
      runtimeChanged = runtimeChanged || externalGenerationActive != nextActive ||
          _externalGenerationAssistantMessageId != nextAssistantId ||
          (agentActivity?.text ?? '') != statusText;
      externalGenerationActive = nextActive;
      streamingReasoning = nextReasoning;
      streamingContent = nextContent;
      _externalGenerationAssistantMessageId = nextAssistantId;
      agentActivity = statusText.isEmpty
          ? null
          : AgentToolActivity(
              toolId: 'shared_runtime',
              status: AgentToolStatus.running,
              text: statusText,
            );
      agentActivities = agentActivity == null
          ? <AgentToolActivity>[]
          : <AgentToolActivity>[agentActivity!];
    }
    // Read the stamp BEFORE the rows. A concurrent writer is then seen
    // by this read or the next poll. Always refresh the job/notice above.
    final revision = await _timelineRevision.read(await db.database);
    if (_disposed) return false;
    final wasSending = sending;
    final unchanged = revision != null && revision == _lastTimelineRevision &&
        identical(_checkedMessages, messages) && _checkedWhileSending == wasSending;
    var historyChanged = false;
    if (!unchanged) {
      _timelineReads++;
      final before = messages;
      final latest = await db.recentMessages(limit: 120);
      final interruptions = await db.recentGenerationInterruptions(limit: 20);
      if (_disposed) return false;
      if (identical(before, messages) && wasSending == sending) {
        // A revision change includes edits to attachments, language variants
        // and interruptions with identical IDs and timestamps.
        historyChanged = revision == null || revision != _lastTimelineRevision ||
            wasSending != _checkedWhileSending || !sameExternalMessages(messages, latest);
        if (historyChanged) {
          if (!sending) messages = latest;
          generationInterruptions = interruptions;
        }
        final checked = messages;
        if (historyChanged) await _loadToolOutcomes();
        _lastTimelineRevision = revision;
        _checkedMessages = checked;
        _checkedWhileSending = wasSending;
      }
    }
    if (!historyChanged && !runtimeChanged) {
      if (draftChanged) _notifyDraft();
      return draftChanged;
    }
    _safeNotify();
    return true;
  }

  Future<void> setModel(DeepSeekModelProfile next) async {
    model = next;
    await db.setSettingsAtomically({'model': next.apiName, 'deepseek_model': next.apiName});
    _safeNotify();
  }

  Future<void> setEffort(ReasoningEffort next) async {
    effort = next;
    await db.setSetting('deepseek_reasoning_effort', next.apiName);
    _safeNotify();
  }

  Future<void> setNsfwActive(bool next) async {
    if (generationActive || analyzingImage) return;
    nsfwActive = next;
    nsfwRouting = false;
    await db.setSetting('nsfw_active', next ? '1' : '0');
    await db.setSetting('nsfw_reference_active', '0');
    await db.setSetting('nsfw_manual_override', next ? 'on' : 'off');
    await db.setSetting('nsfw_route_source', next ? 'manual_pending_on' : 'manual_pending_off');
    _safeNotify();
  }

  Future<bool> _readThirdEnabled() async {
    try { return (await secureConfig.readThirdChannel()).enabled; }
    catch (_) { return false; }
  }

  Future<void> _refreshChatRoutingSettings() async {
    nsfwActive = (await db.getSetting('nsfw_active')) == '1';
    model = await FirstChannelModel.read(db);
    effort = await FirstChannelModel.readEffort(db);
    _secondChannelEnabled = (await secureConfig.readChatProvider()).isGeminiRelay;
      _thirdChannelEnabled = await _readThirdEnabled();
  }

  void _applyNsfwRoute(NsfwRouteDecision decision) {
    nsfwActive = decision.active;
    nsfwRouting = false;
    _safeNotify();
  }

  Future<String> _activeWriteFreezeMessage() async {
    final purpose = TransferFreezePresentation.purposeFromOwner(
      await db.getSetting('transfer_lock_owner'),
    );
    return TransferFreezePresentation.chatBlockedMessage(purpose);
  }

  Timer? _imageWake;
  int _imageWakeSeconds = 2;

  // Only a waiting image needs a timer. A lease in another window has no
  // local completion callback. Back off while busy and never call vision
  // again for an image whose observation was committed.
  void _waitForImageLane() {
    if (_disposed || _imageWake != null) return;
    _imageWake = Timer(Duration(seconds: _imageWakeSeconds), () {
      _imageWake = null;
      _resumeUnfinishedVisionWhenIdle();
    });
    _imageWakeSeconds = (_imageWakeSeconds * 2).clamp(2, 30).toInt();
  }

  void _resumeUnfinishedVisionWhenIdle() {
    unawaited(Future<void>(() async {
      // A one-shot wake may fire while this controller is regenerating.
      // Check for queued work before going idle; the busy path below re-arms
      // only while a real image is still pending.
      if (_disposed) return;
      final ready = await db.readyImageReplyId();
      final pending = ready ?? await db.unfinishedVisionMessageId();
      if (pending == null || _disposed) return;
      if (sending || analyzingImage || await db.blockingGenerationJob() != null ||
          await db.failedGenerationNeedingAttention() != null) {
        _waitForImageLane();
        return;
      }
      if (ready != null) {
        await _releaseRecognizedImage(ready);
      } else {
        await _analyzeImageMessage(pending);
      }
    }).catchError((Object error) {
      if (!_disposed) _waitForImageLane();
    }));
  }

  Future<void> _releaseRecognizedImage(String messageId) async {
    if (_disposed) return;
    if (sending || !await db.tryAcquireLocalLease(
        'chat_turn_lease', holdFor: const Duration(seconds: 30))) {
      _waitForImageLane();
      return;
    }
    GenerationJob? job;
    try {
      job = await db.releaseReadyImageReply(messageId,
          model: model.apiName, reasoningEffort: effort.apiName);
    } on ImageTurnBlocked {
      _waitForImageLane();
      return;
    } on BrainWorkInvalidated {
      return;
    } finally {
      if (job == null) await db.releaseLocalLease('chat_turn_lease');
    }
    _imageWake?.cancel();
    _imageWake = null;
    _imageWakeSeconds = 2;
    if (job != null) await _runTrustedCurrentProcessGeneration(job, leaseAlreadyHeld: true);
    _resumeUnfinishedVisionWhenIdle();
  }

  Future<bool> canStartTurn() async {
    final failedTurn = await db.failedGenerationNeedingAttention();
    if (failedTurn != null) {
      error = failedTurn.resumeReason == GenerationJob.accessPaused
          ? GenerationJob.accessDenied
          : '上一轮回复需要你处理一下。请到“更多”→“权限与系统状态”→“长期运行诊断”选择重新尝试或放弃这一轮后再继续。';
      _safeNotify();
      return false;
    }
    final blocking = await db.blockingGenerationJob();
    if (blocking != null) {
      if (blocking.status == 'awaiting_confirmation') {
        await _restoreIncompleteReplyDraft();
        error = _blockedByDraft;
      } else {
        _showTemporaryHint('刚才那轮回复还在恢复，请等她接回来后再发送新消息。');
        unawaited(_scheduleGenerationRecovery());
      }
      _safeNotify();
      return false;
    }
    return true;
  }

  Future<PreparedImageAttachment> prepareImage({
    required String sourcePath,
    required String source,
    String? mimeType,
  }) {
    return attachmentStorage.prepareImage(
      sourcePath: sourcePath,
      source: source,
      mimeType: mimeType,
    );
  }

  Future<bool> sendPreparedImage(
    PreparedImageAttachment draft, {
    String caption = '',
  }) => sendPreparedImages([draft], caption: caption);

  Future<bool> sendPreparedImages(
    List<PreparedImageAttachment> drafts, {
    String caption = '',
    ImageVisionRoute? visionRoute,
    // A page may keep the selection for review if a competing submission wins.
    bool keepDrafts = false,
    void Function()? onTurnBlocked,
  }) async {
    if (drafts.isEmpty) return false;
    final draft = drafts.first;
    if (generationActive || savingImage || analyzingImage) {
      onTurnBlocked?.call();
      return false;
    }
    error = null;
    savingImage = true;
    _safeNotify();
    final committed = <MessageAttachment>[];
    try {
      await _thinkingWrite;
      if (!await canStartTurn()) {
        onTurnBlocked?.call();
        return false;
      }
      final deepSeekKey = await secureConfig.readApiKey();
      if (deepSeekKey == null || deepSeekKey.trim().isEmpty) {
        throw StateError('请先到“AI 与陪伴设置”填写所选聊天提供商的 API Key。');
      }
      if (visionRoute == ImageVisionRoute.qwen &&
          ((await secureConfig.readVisionApiKey())?.trim().isEmpty ?? true)) {
        throw StateError('请选择 DS 识图，或先在模型与联网设置中填写千问视觉 API Key。');
      }
      if ((await db.getSetting('transfer_lock')) == '1') {
        throw StateError(await _activeWriteFreezeMessage());
      }
      if ((await db.getSetting('active_brain')) == '0') {
        throw StateError('她现在在另一台设备上，请先确认旧设备已停用，并将本机设为主设备。');
      }
      final messageId = _uuid.v4();
      final commitStarted = DateTime.now();
      await AttachmentPipelineTelemetry.record(
        db,
        stage: 'commit',
        outcome: 'started',
        source: draft.source,
        byteSize: draft.byteSize,
        width: draft.width,
        height: draft.height,
        now: commitStarted,
      );
      final deviceId = await db.ensureDeviceId();
      final message = await SharedMediaLock.run(() async {
        try {
          if (!await canStartTurn()) throw const ImageTurnBlocked();
          for (final item in drafts) {
            committed.add(await attachmentStorage.commitDraft(item, messageId: messageId,
                keepDraft: keepDrafts));
          }
          // Draft timestamps can tie in a multi-select or reflect a different
          // preparation order. Encode the accepted order in existing millis.
          if (committed.length > 1) {
            final end = DateTime.now().millisecondsSinceEpoch;
            for (var i = 0; i < committed.length; i++) {
              committed[i] = committed[i].copyWith(createdAt:
                  DateTime.fromMillisecondsSinceEpoch(end - committed.length + 1 + i));
            }
          }
          await AttachmentPipelineTelemetry.record(
            db,
            stage: 'commit',
            outcome: 'completed',
            source: draft.source,
            duration: DateTime.now().difference(commitStarted),
            byteSize: draft.byteSize,
            width: draft.width,
            height: draft.height,
          );
        } catch (commitError) {
          await AttachmentPipelineTelemetry.record(
            db,
            stage: 'commit',
            outcome: 'failed',
            source: draft.source,
            duration: DateTime.now().difference(commitStarted),
            byteSize: draft.byteSize,
            width: draft.width,
            height: draft.height,
            error: commitError,
          );
          rethrow;
        }
        final message = ChatMessage(
          id: messageId,
          role: 'user',
          content: caption.trim(),
          createdAt: DateTime.now(),
          deviceId: deviceId,
          attachments: committed,
          expectsReply: false,
        );
        await db.insertMessageWithAttachments(message, committed,
          imageVisionRoute: visionRoute);
        return message;
      }, db: db);
      _visionFallbackMessageId = null;
      _acceptedTurn++;
      messages = [...messages, message];
      _safeNotify();
      unawaited(_analyzeImageMessage(message.id));
      return true;
    } catch (exception) {
      for (final item in committed) {
        try { await attachmentStorage.deleteAttachmentFiles(item); } catch (_) {}
      }
      if (!keepDrafts) {
        for (final item in drafts) {
          try { await attachmentStorage.discardDraft(item); } catch (_) {}
        }
      }
      if (exception is ImageTurnBlocked) onTurnBlocked?.call();
      error = '图片消息保存失败：$exception';
      return false;
    } finally {
      savingImage = false;
      _safeNotify();
    }
  }

  Future<void> retryImageVision(ChatMessage message, {String? attachmentId}) async {
    if (!message.isUser ||
        !message.hasAttachments ||
        sending ||
        savingImage ||
        analyzingImage) {
      return;
    }
    if (attachmentId != null && !message.attachments.any((a) =>
        a.id == attachmentId && a.isImage && a.visionFailed)) return;
    await _analyzeImageMessage(message.id, telemetrySource: 'retry',
        attachmentId: attachmentId);
  }

  Future<void> _analyzeImageMessage(
    String messageId, {
    String? attachmentId,
    String telemetrySource = 'recovery',
  }) async {
    if (_disposed) return;
    if (analyzingImage || sending || !await canStartTurn()) {
      if (telemetrySource != 'retry') _waitForImageLane();
      return;
    }
    final acquired = await db.tryAcquireLocalLease(
      'image_vision_lease',
      holdFor: const Duration(seconds: 30),
    );
    if (!acquired) {
      if (telemetrySource != 'retry') _waitForImageLane();
      await AttachmentPipelineTelemetry.record(
        db,
        stage: 'vision',
        outcome: 'busy',
        source: telemetrySource,
      );
      return;
    }
    var observationSaved = false;
    var advance = false;
    Timer? heartbeat;
    try {
      final visionFence = await db.captureBrainWorkFence(leaseKey: 'image_vision_lease');
      if (visionFence == null) {
        return;
      }
      final message = await db.messageById(messageId);
      if (message == null || !message.isUser || message.attachments.isEmpty) {
        return;
      }
      final images = message.attachments.where((a) => a.isImage);
      final attachment = attachmentId != null
          ? images.where((a) => a.id == attachmentId && a.visionFailed).firstOrNull
          : images.where((a) => a.visionPending).firstOrNull ??
              (telemetrySource == 'retry' ? images.where((a) => a.visionFailed).firstOrNull : null);
      if (attachment == null) return;

      final visionTelemetrySource = telemetrySource == 'retry'
          ? 'retry'
          : const {'gallery', 'camera'}.contains(attachment.source)
              ? attachment.source
              : 'recovery';
      final visionTelemetryStarted = DateTime.now();
      await AttachmentPipelineTelemetry.record(
        db,
        stage: 'vision',
        outcome: 'started',
        source: visionTelemetrySource,
        byteSize: attachment.byteSize,
        width: attachment.width,
        height: attachment.height,
        now: visionTelemetryStarted,
      );

      analyzingImage = true;
      _analyzingImageMessageId = messageId;
      error = null;
      _safeNotify();
      var marked = false;
      var visionRecorded = false;
      final visionStarted = DateTime.now();
      // Vision providers can legitimately take longer than the short recovery lease.
      heartbeat = Timer.periodic(const Duration(seconds: 10), (_) {
        unawaited(db.renewLocalLease('image_vision_lease',
          holdFor: const Duration(seconds: 30), workFence: visionFence).then<void>((_) {},
            onError: (Object _) {}));
      });
      try {
        late final ConversationSourceStamp claimedSource;
        marked = await db.markAttachmentVisionAnalyzing(attachment.id,
            fence: visionFence, expectedMessage: message, onClaim: (s) { claimedSource = s; });
        if (!marked) {
          await AttachmentPipelineTelemetry.record(
            db,
            stage: 'vision',
            outcome: 'busy',
            source: visionTelemetrySource,
            duration: DateTime.now().difference(visionTelemetryStarted),
            byteSize: attachment.byteSize,
            width: attachment.width,
            height: attachment.height,
          );
          return;
        }
        final visionConnection = await secureConfig.readVisionProfile();
        final visionKey = visionConnection.apiKey;
        final deepSeekKey = await secureConfig.readApiKey();
        if (deepSeekKey == null || deepSeekKey.trim().isEmpty) {
          throw StateError('请先到“AI 与陪伴设置”填写所选聊天提供商的 API Key。');
        }
        await _refreshChatRoutingSettings();
        messages = await db.recentMessages(limit: 160);
        _safeNotify();

        // The thumbnail remains the album and message identity. A long image
        // may also carry bounded, re-encoded crops from that same blob.
        final thumbnail = await attachmentStorage.fileFor(
          attachment.thumbnailPath,
        );
        final albumEnabled =
            (await db.getSetting('simulated_phone_enabled')) != '0';
        final route = await db.imageVisionRouteForMessage(messageId);
        final baseVision = visionClient;
        final detailed = ChatImageTiles.wantsDetail(attachment.width,attachment.height,message.content);
        var reducedTiles = false;
        final tiles = detailed && baseVision is RoutedVisionClient
            ? await ChatImageTiles.prepare(attachment, attachmentStorage,
                onReduced: () { reducedTiles = true; }) : null;
        if (!await db.brainWorkFenceCurrent(visionFence)) throw const BrainWorkInvalidated();
        final requestVision = baseVision is RoutedVisionClient
            ? baseVision.forAttachment(
                detailed:detailed, detailTiles:tiles ?? const [],
                route: route,
                current: () async => !_disposed &&
                    !_discardedImageMessageIds.contains(messageId) &&
                    await db.hasMessage(messageId),
              )
            : baseVision;
        final QwenVisionObservation observation;
        try {
          observation = await requestVision.observe(
            apiKey: visionKey,
            endpoint: visionConnection.endpoint,
            model: visionConnection.model,
            imageFile: thumbnail,
            caption: message.attachments.length == 1 ? message.content :
              '同一条消息的第 ${message.attachments.indexOf(attachment)+1}/${message.attachments.length} 张图片。用户附言：${message.content}。仅描述当前图片，最终回复将结合全部图片。',
            assessForAlbum: albumEnabled,
            albumPreferenceHint:
                albumEnabled ? await db.companionAlbumPreferenceHint() : '',
          );
        } finally {
          if (!identical(requestVision, baseVision)) requestVision.close();
        }
        // Deleting an image message is a local, immediate action. The provider
        // request may already be on the wire and cannot always be cancelled, so
        // fence its late result before it can recreate a reply or surface an
        // error for a message the user has already removed.
        if (_discardedImageMessageIds.contains(messageId) ||
            !await db.brainWorkFenceCurrent(visionFence)) throw const BrainWorkInvalidated();
        await CompanionAlbumStorage(db: db).requireContentSha256(
          thumbnail,
          observation.inputContentSha256,
        );
        await db.recordProviderHealthEvent(ProviderHealthEvent(
          lane: 'vision',
          context: 'chat_image',
          primaryProvider: 'vision_route',
          primaryOutcome: 'success',
          finalProvider: observation.provider,
          finalOutcome: 'success',
          resultCount: 1,
          latencyBucket:
              ProviderHealth.latencyBucket(DateTime.now().difference(visionStarted)),
        ));
        visionRecorded = true;
        await db.completeAttachmentVisionAndCreateGeneration(
          visionFence: visionFence,
          claimedSource: claimedSource,
          queueReply: true,
          attachmentId: attachment.id,
          summary: detailed && tiles!=null && tiles.isEmpty &&
                  (attachment.width>1000 || attachment.height>1000)
              ? '${observation.summary}\n仅识别了缩略图，小字未确认完整。'
              : reducedTiles
                  ? '${observation.summary}\n已缩小按序覆盖全图的细节图，小字可能不清楚。'
                  : observation.summary,
          visionModel: observation.model,
          assistantMessageId: _uuid.v4(),
          model: model.apiName,
          reasoningEffort: effort.apiName,
          thinking: true,
        );
        observationSaved = true;
        messages = await db.recentMessages(limit: 160);
        if (!_discardedImageMessageIds.contains(messageId) &&
            route == ImageVisionRoute.qwen &&
            const {'deepseek', 'minimax_plan'}.contains(observation.provider)) {
          _visionFallbackMessageId = messageId;
          _visionFallbackUsedPlan = observation.provider == 'minimax_plan';
        }
        if (albumEnabled) {
          try {
            await _recordUserImageAlbumDecision(
              message: message,
              attachment: attachment,
              thumbnail: thumbnail,
              observation: observation,
              visionFence: visionFence,
            );
          } catch (albumError) {
            await db.recordProviderHealthEvent(ProviderHealthEvent(
              lane: 'album',
              context: 'user_image_album',
              primaryProvider: 'local_album',
              primaryOutcome: 'failed',
              primaryErrorCategory: ProviderHealth.errorCategory(albumError),
              finalOutcome: 'failed',
            ));
            await db.setSetting(
              'companion_album_last_error',
              albumError.toString().length <= 360
                  ? albumError.toString()
                  : albumError.toString().substring(0, 360),
            );
          }
        }
        await AttachmentPipelineTelemetry.record(
          db,
          stage: 'vision',
          outcome: 'completed',
          source: visionTelemetrySource,
          duration: DateTime.now().difference(visionTelemetryStarted),
          byteSize: attachment.byteSize,
          width: attachment.width,
          height: attachment.height,
        );
      } on ImageTurnBlocked catch (blocked) {
        // No provider call on a blocked claim. A pending image can wait.
        _waitForImageLane();
        error = blocked.toString();
        return;
      } on BrainWorkInvalidated {
        return;
      } catch (exception) {
        if (!await db.brainWorkFenceCurrent(visionFence)) return;
        if (observationSaved) {
          _waitForImageLane();
          return;
        }
        final discarded = _discardedImageMessageIds.contains(messageId);
        await AttachmentPipelineTelemetry.record(
          db,
          stage: 'vision',
          outcome: discarded ? 'cancelled' : 'failed',
          source: visionTelemetrySource,
          duration: DateTime.now().difference(visionTelemetryStarted),
          byteSize: attachment.byteSize,
          width: attachment.width,
          height: attachment.height,
          error: discarded ? null : exception,
        );
        if (!discarded) {
          if (!visionRecorded) {
            await db.recordProviderHealthEvent(ProviderHealthEvent(
              lane: 'vision',
              context: 'chat_image',
              primaryProvider: 'vision_route',
              primaryOutcome: marked ? 'failed' : 'not_called',
              primaryErrorCategory: ProviderHealth.errorCategory(exception),
              finalOutcome: 'failed',
              latencyBucket: ProviderHealth.latencyBucket(
                DateTime.now().difference(visionStarted),
              ),
            ));
          }
          if (marked) {
            await db.failAttachmentVision(attachment.id, exception.toString(), fence: visionFence);
            advance = true;
          }
          messages = await db.recentMessages(limit: 160);
          error = VisionFailurePresentation.message(exception);
        }
      }
    } finally {
      heartbeat?.cancel();
      if (_analyzingImageMessageId == messageId) {
        analyzingImage = false;
        _analyzingImageMessageId = null;
      }
      await db.releaseLocalLease('image_vision_lease');
      _discardedImageMessageIds.remove(messageId);
      _safeNotify();
      if (advance) _resumeUnfinishedVisionWhenIdle();
    }
    if (!_disposed && observationSaved) {
      if (await db.readyImageReplyId() == messageId) {
        await _releaseRecognizedImage(messageId);
      } else {
        _resumeUnfinishedVisionWhenIdle();
      }
    }
  }

  Future<void> _recordUserImageAlbumDecision({
    required ChatMessage message,
    required MessageAttachment attachment,
    required File thumbnail,
    required QwenVisionObservation observation,
    required BrainWorkFence visionFence,
  }) => SharedMediaLock.run(() async {
    if (!await db.brainWorkFenceCurrent(visionFence)) return;
    final choice = ChatImageAlbumChoice.forCaption(
      message.content,
      number: message.attachments.indexOf(attachment) + 1,
      total: message.attachments.length,
    );
    if (choice == ChatImageAlbumChoice.skip) return;
    final explicitlyRequested = choice == ChatImageAlbumChoice.save;
    final started = DateTime.now();
    final candidateId = _uuid.v4();
    final begun = await db.beginCompanionAlbumCandidate(
      id: candidateId,
      sourceKind: 'user_message',
      sourceId: attachment.id,
      sourceUrl: '',
      sourceDomain: '',
      title: message.content.trim().isEmpty ? '你发来的图片' : message.content,
      createdAt: DateTime.now(),
    );
    if (!begun) return;
    String path = '';
    String originalPath = '';
    String contentSha = '';
    String originalSha = '';
    int originalByteSize = 0;
    String perceptualHash = '';
    final shouldSave = observation.albumSave || explicitlyRequested;
    if (shouldSave) {
      if (attachment.blobId.isNotEmpty) {
        // The chat message already owns the content-addressed blob. Saving it
        // to the album adds an independent DB reference without copying bytes.
        path = attachment.thumbnailPath;
        contentSha = observation.inputContentSha256;
        originalPath = attachment.originalPath;
        originalSha = attachment.blobId;
        originalByteSize = attachment.byteSize;
      } else {
        final stored = await CompanionAlbumStorage(db: db).saveThumbnail(
          id: candidateId,
          source: thumbnail,
          expectedContentSha256: observation.inputContentSha256,
        );
        path = stored.relativePath;
        contentSha = stored.contentSha256;
        final originalFile =
            await attachmentStorage.fileFor(attachment.originalPath);
        final original = await CompanionAlbumStorage(db: db).saveOriginal(
          id: candidateId,
          source: originalFile,
          extension: p.extension(attachment.originalPath),
        );
        originalPath = original.relativePath;
        originalSha = original.contentSha256;
        originalByteSize = original.byteSize;
      }
      perceptualHash = await AlbumPerceptualHash.fromFile(thumbnail);
    }
    final completed = await db.completeCompanionAlbumCandidate(
      id: candidateId,
      save: shouldSave,
      visionSummary: shouldSave ? observation.albumSummary : '',
      visionModel: observation.model,
      aiReason: explicitlyRequested
          ? '用户在本轮明确要求保存这张图片；视觉摘要仅用于相册索引。'
          : observation.albumReason,
      category: observation.albumCategory,
      tags: observation.albumTags,
      thumbnailPath: path,
      originalPath: originalPath,
      originalContentSha256: originalSha,
      originalMimeType: attachment.mimeType,
      originalByteSize: originalByteSize,
      blobId: shouldSave ? attachment.blobId : '',
      contentSha256: contentSha,
      perceptualHash: perceptualHash,
      visualFingerprint: observation.aestheticTags.join('|'),
      width: attachment.width,
      height: attachment.height,
      recognizedAt: DateTime.now(),
    );
    if (completed && shouldSave && originalSha.isNotEmpty) {
      // Only the committed album choice can publish a chat attachment.
      // Legacy originals have their own digest even without a media blob.
      GeneratedImageLibrary.published(db, originalSha, visionFence);
    }
    if (!completed && path.isNotEmpty) {
      await CompanionAlbumStorage(db: db).deleteThumbnail(path);
    }
    if (!completed && originalPath.isNotEmpty) {
      await CompanionAlbumStorage(db: db).deleteFile(originalPath);
    }
    final outcome =
        await db.companionAlbumCandidateOutcomeCategory(candidateId);
    await db.recordProviderHealthEvent(ProviderHealthEvent(
      lane: 'album',
      context: 'user_image_album',
      primaryProvider: 'local_album',
      primaryOutcome: outcome,
      finalProvider: completed && shouldSave ? 'local_album' : 'none',
      finalOutcome: outcome,
      resultCount: completed && shouldSave ? 1 : 0,
      latencyBucket:
          ProviderHealth.latencyBucket(DateTime.now().difference(started)),
    ));
  }, db: db);

  Future<void> discardPreparedImage(PreparedImageAttachment draft) async {
    await attachmentStorage.discardDraft(draft);
  }

  Future<bool> deleteAttachmentMessage(ChatMessage message) async {
    if (!message.isUser ||
        !message.hasAttachments ||
        sending ||
        savingImage ||
        (analyzingImage && _analyzingImageMessageId != message.id)) {
      return false;
    }
    final discardingActiveAnalysis =
        analyzingImage && _analyzingImageMessageId == message.id;
    if (discardingActiveAnalysis) {
      _discardedImageMessageIds.add(message.id);
    }
    final removed = await db.deleteAttachmentMessage(message.id);
    if (removed.isEmpty) {
      if (discardingActiveAnalysis) {
        _discardedImageMessageIds.remove(message.id);
      }
      return false;
    }
    if (discardingActiveAnalysis) {
      // The remote request may still finish in the background, but it no
      // longer owns any visible UI state and its late result is fenced above.
      analyzingImage = false;
      _analyzingImageMessageId = null;
      error = null;
    }
    if (_visionFallbackMessageId == message.id) {
      _visionFallbackMessageId = null;
    }
    messages = messages.where((item) => item.id != message.id).toList();
    _safeNotify();
    for (final attachment in removed) {
      try {
        await attachmentStorage.deleteAttachmentFiles(attachment);
      } catch (_) {}
    }
    return true;
  }

  Future<bool> sendText(
    String raw, {
    NotificationReplyTarget? notificationTarget,
    String? requestedMessageId,
    StickerPackMeta? userStickerPack,
    StickerRecord? userSticker,
    CreativeChatSnapshot? workContext,
    SingingRequest? singingRequest,
    void Function()? onAccepted,
    bool Function()? submissionCancelled,
  }) async {
    final text = raw.trim();
    final hasSticker = userStickerPack != null && userSticker != null;
    if (text.isEmpty && !hasSticker) {
      return false;
    }
    if ((userStickerPack == null) != (userSticker == null)) return false;
    error = null;

    _hint.replace(null);
    final stableMessageId = requestedMessageId?.trim();
    if (stableMessageId != null && stableMessageId.isNotEmpty) {
      final existing = await db.messageById(stableMessageId);
      if (existing != null) {
        // Native notification quick-reply may be redelivered after a Service or
        // FlutterEngine restart. The original user turn and durable generation
        // job are created atomically, so seeing this stable message id means
        // the first delivery already won. Never create a duplicate user turn.
        messages = await db.recentMessages(limit: 160);
        _safeNotify();
        unawaited(_scheduleGenerationRecovery());
        onAccepted?.call();
        return true;
      }
    }

    if (submissionCancelled?.call() == true) return false;
    if (_disposed || generationActive || analyzingImage || cancellingGeneration) return false;
    final cancellation = GenerationCancellationToken();
    void checkSubmission() {
      if (submissionCancelled?.call() == true) cancellation.cancel();
      cancellation.throwIfCancelled();
    }
    var leaseOwned = false;
    _activeGenerationCancellation = cancellation;
    _activeGenerationJobId = null;
    sending = true;
    _safeNotify();
    try {
    await _thinkingWrite;
    await _stopTurnAudio();
    checkSubmission();
    if ((await db.getSetting('transfer_lock')) == '1') {
      error = await _activeWriteFreezeMessage();
      _safeNotify();
      return false;
    }
    if ((await db.getSetting('active_brain')) == '0') {
      error = '她现在在另一台设备上。请先到“更多”→“备份与恢复”确认旧设备已停用，并将本机设为主设备，再继续聊天。';
      _safeNotify();
      return false;
    }
    if (!await canStartTurn()) return false;
    final apiKey = await secureConfig.readApiKey();
    if (apiKey == null || apiKey.isEmpty) {
      error = '请先到“更多”→“AI 与陪伴设置”填写必填的 DeepSeek API Key。';
      _safeNotify();
      return false;
    }
    checkSubmission();
    final chatLease = await db.tryAcquireLocalLease(
      'chat_turn_lease',
      holdFor: const Duration(seconds: 30),
    );
    if (!chatLease) {
      _showTemporaryHint('另一处聊天窗口正在发送消息，请等她这一轮回复完成后再试。');
      return false;
    }

    leaseOwned = true;
    sending = true;
    nsfwRouting = (await db.getSetting('nsfw_manual_override') ?? '').isEmpty;
    _petGenerationActive = true;
    recoveringGeneration = false;
    streamingReasoning = '';
    streamingContent = '';
    agentActivity = null;
    agentActivities = <AgentToolActivity>[];
    _activeReplyControl = FinalReplyControl()..onChanged = _safeNotify;
    _externalDeepSeekSelected = false;
    _activeGenerationCancellation = cancellation;
    _activeGenerationJobId = null;
    _safeNotify();

    var durableTurnCreated = false;
    MessageAttachment? preparedUserStickerAttachment;

    try {
      if ((await db.getSetting('transfer_lock')) == '1') {
        throw StateError(await _activeWriteFreezeMessage());
      }
      if ((await db.getSetting('active_brain')) == '0') {
        throw StateError('她已经切换到另一台设备，这轮发送已取消。');
      }

      checkSubmission();
      await _refreshChatRoutingSettings();
      final userId = stableMessageId != null && stableMessageId.isNotEmpty
            ? stableMessageId
            : _uuid.v4();
      final deviceId = await db.ensureDeviceId();
      final linkedReplay = !hasSticker && workContext == null && SingingChatRecords.asksForLinkedRecording(text);
      final segmentReply = !hasSticker && workContext == null && SingingRequest.parseSegmentReply(text) != null;
      final newSong = linkedReplay || segmentReply ? null : singingRequest;
      final songError = newSong == null ? null : SingingService.rejection(newSong, userId);
      Future<({ChatMessage user, GenerationJob job})> commitUserTurn() async {
        if (hasSticker) {
          final selectedPack = userStickerPack!;
          final selectedRecord = userSticker!;
          final committed = await StickerPackStorage(db: db).prepareAttachment(
            pack: selectedPack, record: selectedRecord, messageId: userId,
            source: 'user_sticker:${selectedRecord.packId}', attachments: attachmentStorage,
          );
          preparedUserStickerAttachment = committed.copyWith(
            visionStatus: MessageAttachment.visionCompletedStatus,
            visionSummary: selectedRecord.caption,
            visionModel: 'sticker_index',
            visionUpdatedAt: DateTime.now(),
          );
        }
        final user = ChatMessage(
          id: userId,
          role: 'user',
          content: text,
          createdAt: DateTime.now(),
          deviceId: deviceId,
          attachments: preparedUserStickerAttachment == null
              ? const <MessageAttachment>[]
              : <MessageAttachment>[preparedUserStickerAttachment!],
        );
        checkSubmission();
        final job = await db.createGenerationTurn(
          notificationTarget: notificationTarget,
          user: user,
          assistantMessageId: _uuid.v4(),
          model: model.apiName,
          reasoningEffort: effort.apiName,
          thinking: true,
          singingIntent: songError == null ? newSong?.toMap() : null,
          creativeContext: workContext?.data,
          creativeFence: workContext?.fence,
          isCancelled: () => cancellation.isCancelled || submissionCancelled?.call() == true,
        );
        return (user: user, job: job);
      }
      // Preparing a sticker can create a new shared thumbnail. Keep its owner
      // transaction in the same lock, then release before enrichment/LLM work.
      final committedTurn = hasSticker
          ? await SharedMediaLock.run(commitUserTurn, db: db)
          : await commitUserTurn();
      final user = committedTurn.user;
      final job = committedTurn.job;
      _acceptedTurn++;
      durableTurnCreated = true;
      _activeGenerationJobId = job.id;
      onAccepted?.call();
      if (_activeReplyControl?.requested == true) {
        await db.selectDeepSeekForGeneration(job.id);
      }
      _activeGenerationAssistantMessageId = job.assistantMessageId;
      checkSubmission();
      messages = [...messages, user];
      _safeNotify();

      if (songError != null) {
        _showTemporaryHint('点歌未登记 · $songError');
      } else if (newSong != null) {
        // Persist one song receipt per accepted user turn. Rendering continues
        // in its own worker and never holds the chat generation lease.
        try {
          await SingingService.instance.finishAccepted(user.id);
        } catch (e) {
          _showTemporaryHint('点歌未登记 · ${e.toString().replaceFirst("Bad state: ", "")}');
        }
        checkSubmission();
      } else if (!hasSticker && workContext == null && text.length <= 120) {
        try {
          final previous = await SingingChatRecords.previousTurn(await db.database, user.id);
          if (previous != null && linkedReplay) {
            await SingingService.instance.replayRecording(previous.jobId, requestId: user.id);
          } else if (previous != null && previous.status == 'awaiting_segment' && segmentReply) {
            await SingingService.instance.respondToSegment(text, requestId: user.id,
                jobId: previous.jobId, questionMessageId: previous.messageId);
          } else if (previous != null && previous.status == 'awaiting_confirmation') {
            await SingingService.instance.respondToConfirmation(text, requestId: user.id,
                jobId: previous.jobId, questionMessageId: previous.messageId);
          }
        } catch (e) {
          _showTemporaryHint('点歌操作暂未登记 · ${e.toString().replaceFirst("Bad state: ", "")}');
        }
        checkSubmission();
      }

      // The committed user turn + generation job are already crash-safe. These
      // enrichment steps are best-effort: if Android kills the process here,
      // recovery prioritizes producing the missing reply without duplicating
      // Desire pulses or other state mutations.
      await proactiveRhythm.captureUserResponse(user);
      checkSubmission();
      await thoughtLifecycle.advance();
      checkSubmission();
      await relationshipAssimilator.assimilatePending();
      checkSubmission();
      await memoryMaintenance.maybeRun();
      checkSubmission();
      await perceptionEngine.capture();
      checkSubmission();
      await desireEngine.tick(
        pulses: DesireCorePolicy.ordinaryConversationPulses,
      );
      checkSubmission();

      await _executeCurrentProcessGeneration(
        job: job,
        user: user,
        cancellation: cancellation,
      );
    } on GenerationCancelledByUserException {
      await _stopTurnAudio();
      final jobId = _activeGenerationJobId;
      if (jobId != null) {
        await db.cancelGenerationJobByUser(jobId);
        messages = await db.recentMessages(limit: 120);
      }
      error = null;
    } catch (e) {
      if (!durableTurnCreated && preparedUserStickerAttachment != null) {
        try {
          await attachmentStorage.deleteAttachmentFiles(
            preparedUserStickerAttachment!,
          );
        } catch (_) {}
      }
      await _stopTurnAudio();
      final jobId = _activeGenerationJobId;
      if (durableTurnCreated && jobId != null) {
        // Once the user turn is durable, an incidental enrichment, lease or
        // transport exception must not masquerade as the user's Stop action.
        // Keep the message and hand the same job to recovery.
        await db.deferGenerationJob(
          jobId,
          delay: const Duration(seconds: 3),
          reason: 'current_process_exception',
        );
        messages = await db.recentMessages(limit: 120);
        generationInterruptions =
            await db.recentGenerationInterruptions(limit: 20);
        _showTemporaryHint('这一轮没有被删除，已经转入自动恢复。');
      } else {
        error = cancellation.isCancelled ? null : e.toString();
      }
    } finally {
      sending = false;
      nsfwRouting = false;
      _petGenerationActive = false;
      recoveringGeneration = false;
      streamingReasoning = '';
      streamingContent = '';
      agentActivity = null;
      agentActivities = <AgentToolActivity>[];
      if (identical(_activeGenerationCancellation, cancellation)) {
        _activeReplyControl?.onChanged = null;
        _activeReplyControl = null;
        _externalDeepSeekSelected = false;
        _activeGenerationCancellation = null;
        _activeGenerationJobId = null;
        _activeGenerationAssistantMessageId = null;
      }
      await db.releaseLocalLease('chat_turn_lease');
      leaseOwned = false;
      _safeNotify();
      _resumeUnfinishedVisionWhenIdle();
      if (durableTurnCreated && !cancellation.isCancelled) {
        unawaited(_scheduleGenerationRecovery());
      }
    }
    return durableTurnCreated;
    } on GenerationCancelledByUserException {
      return false;
    } catch (e) {
      error = e.toString();
      return false;
    } finally {
      if (leaseOwned) await db.releaseLocalLease('chat_turn_lease');
      if (identical(_activeGenerationCancellation, cancellation)) {
        sending = false;
        _petGenerationActive = false;
        _activeGenerationCancellation = null;
        _activeGenerationJobId = null;
        _activeGenerationAssistantMessageId = null;
        _safeNotify();
      }
    }
  }

  Future<void> _executeCurrentProcessGeneration({
    required GenerationJob job,
    required ChatMessage user,
    required GenerationCancellationToken cancellation,
  }) async {
    final audioEpoch = _lensAudioEpoch;
    bool canPresentAudio() =>
        !cancellation.isCancelled && !_lensOpen && audioEpoch == _lensAudioEpoch;
    PlaybackIntent? playbackIntent;
    var emotionCueStarted = false;
    var emotionLeadIn = Future<void>.value();

    Future<void> startEmotionCue(String emotionKey) {
      if (emotionCueStarted) return emotionLeadIn;
      emotionCueStarted = true;
      final visual = ChatVisualResolver.resolveEmotionKey(emotionKey);
      emotionLeadIn = emotionSounds.play(visual, intent: playbackIntent).then<void>((_) {});
      return emotionLeadIn;
    }

    final ttsEnabled = (await db.getSetting('tts_enabled')) != '0';
    final autoTts = ttsEnabled && (await db.getSetting('auto_tts')) != '0';

    // Best-effort enrichment can take a while on a large local database.
    // Refresh ownership immediately before opening the network stream so an
    // expired lease cannot let another engine start a competing chat turn.
    cancellation.throwIfCancelled();
    final stillOwnsTurn = await db.renewLocalLease(
      'chat_turn_lease',
      holdFor: const Duration(seconds: 30),
    );
    if (!stillOwnsTurn) {
      await db.suspendGenerationJob(
        job.id,
        reason: 'chat_turn_lease_lost_before_stream',
      );
      throw StateError('这轮回复的处理已经转到恢复流程，会安全地继续。');
    }

    var reasoningPresentationNoted = false;
    final result = await generationRunner.run(
      job,
      cancellationToken: cancellation,
      replyControl: _activeReplyControl,
      onNsfwRoute: _applyNsfwRoute,
      onAgentToolActivity: _applyAgentToolActivity,
      onEmotionCue: (_) async {},
      onDelta: (delta) {
        if (cancellation.isCancelled) return;
        if (delta.reasoning.isNotEmpty) {
          streamingReasoning += delta.reasoning;
          if (!reasoningPresentationNoted) {
            reasoningPresentationNoted = true;
            unawaited(
              VisibleReasoningLanguageTelemetry.noteUiPresentation(db),
            );
          }
        }
        if (delta.content.isNotEmpty) {
          streamingContent += delta.content;
        }
        if (delta.reasoning.isNotEmpty || delta.content.isNotEmpty) _notifyDraft();
      },
    );

    if (result.completed) {
      _clearIncompleteReplyDraft();
      if (result.notice != null &&
          (!ThirdChannelFailureNotice.shouldPersist(result.notice!) ||
            (int.tryParse(await db.getSetting(ThirdChannelFailureNotice.dismissedAtKey) ?? '') ?? 0)
              < (job.startedAt ?? job.createdAt).millisecondsSinceEpoch)) {
        notice = result.notice;
        if (ThirdChannelFailureNotice.shouldPersist(result.notice!)) {
          await db.setSetting(_persistentFallbackNoticeKey, result.notice!);
        }
      }
      var projectedAssistant = result.assistant!;
      final replyForm = projectedAssistant.formContext;
      if (autoTts && canPresentAudio()) {
        playbackIntent = ttsPlayback.createIntent(
          ownerId: projectedAssistant.id,
          formForPlayback: replyForm.isKnown ? replyForm.form == 'q' : null,
        );
      }
      _holdFinalSmallForm(projectedAssistant, voice: playbackIntent != null);
      messages = [
        for (final m in messages) if (m.id != projectedAssistant.id) m,
        projectedAssistant,
      ];
      await _loadToolOutcomes();
      await _incrementOverlayUnread(projectedAssistant.id);
      _petGenerationActive = false;
      // The cue belongs to the visible reply, not to an early hidden
      // <emotion> envelope. Start it in the same UI commit that exposes the
      // body so slow final providers cannot play a sound seconds too early.
      if (canPresentAudio() && playbackIntent?.valid != false) {
        startEmotionCue(projectedAssistant.emotionKey);
      }
      _safeNotify();

      // A selected foreign language causes one thinking-off projection of the
      // already committed Chinese body. It never reruns history, tools, memory
      // retrieval, emotion classification, or the original reasoning.
      final latestSpeechLanguage = await sharedSpeechLanguage();
      if (latestSpeechLanguage != ChatLanguage.chinese) {
        try {
          projectedAssistant = await ensureLanguageVariant(
            projectedAssistant,
            latestSpeechLanguage,
          );
        } on BrainWorkInvalidated {
          if (playbackIntent != null) {
            if (playbackIntent.valid) await ttsPlayback.stop();
            _finishSmallFormTail(projectedAssistant.id);
          }
          return;
        } catch (translationError) {
          _showTemporaryHint('外语版本生成失败，已保留中文正文：$translationError');
        }
      }
      final speechLanguage = latestSpeechLanguage == ChatLanguage.chinese ||
              _hasPlausibleLanguageVariant(
                projectedAssistant,
                latestSpeechLanguage,
              )
          ? latestSpeechLanguage
          : ChatLanguage.chinese;
      final speechText = projectedAssistant.contentFor(speechLanguage);
      final leadIn = emotionCueStarted ? emotionLeadIn : Future<void>.value();
      if (playbackIntent != null && canPresentAudio()) {
        final intent = playbackIntent;
        unawaited(
          ttsPlayback.playText(
            speechText,
            intent: playbackIntent,
            manual: false,
            ownerId: result.assistant!.id,
            emotion: _ttsEmotionCue(result.assistant!),
            leadIn: leadIn,
            language: speechLanguage,
          ).then<void>((_) async {
            if (intent.valid) await ttsPlayback.waitUntilIdle();
          }, onError: (Object _, StackTrace __) async {
            if (intent.valid) await ttsPlayback.stop();
          }).whenComplete(() => _finishSmallFormTail(result.assistant!.id)),
        );
      }
      await memoryExtractor.extractFromTurn(
        user: user,
        assistant: result.assistant!,
        specialStyleTrialId: result.specialStyleTrialId,
        specialStyleKey: result.specialStyleKey,
      );
    } else if (result.status == 'incomplete' && result.assistant != null) {
      await _stopTurnAudio();
      await _restoreIncompleteReplyDraft(generated: result.assistant);
      error = null;
      _safeNotify();
    } else if (result.status == 'cancelled_by_user') {
      await _stopTurnAudio();
      messages = await db.recentMessages(limit: 120);
      generationInterruptions =
          await db.recentGenerationInterruptions(limit: 20);
      await _loadToolOutcomes();
      error = null;
    } else if (result.status == 'interrupted') {
      await _stopTurnAudio();
      messages = await db.recentMessages(limit: 120);
      generationInterruptions =
          await db.recentGenerationInterruptions(limit: 20);
      await _loadToolOutcomes();
      error = null;
    } else if (result.retryScheduled) {
      await _stopTurnAudio();
      _showTemporaryHint('网络/API 中断。这条消息已经安全保存在本机，恢复连接后会自动继续。');
    } else if (result.status == 'suspended') {
      await _stopTurnAudio();
      _showTemporaryHint('这轮回复已安全暂停；她回到当前设备后会继续。');
    } else {
      await _stopTurnAudio();
      error = result.error?.toString() ?? '这一轮生成失败。';
    }
  }

  Future<void> regenerateIncompleteReply() async {
    final jobId = incompleteReplyJobId;
    if (jobId == null || sending) return;
    await _stopTurnAudio();
    final restarted = await db.restartGenerationDraft(jobId);
    if (!restarted) {
      _showTemporaryHint('这份待处理回复已经发生变化，请刷新页面后再试。');
      await _restoreIncompleteReplyDraft();
      _safeNotify();
      return;
    }
    _clearIncompleteReplyDraft();
    error = null;
    final job = await db.generationJobById(jobId);
    if (job != null) {
      await _runTrustedCurrentProcessGeneration(
        job,
        leaseAlreadyHeld: false,
      );
    }
  }

  Future<void> regenerateLatestReply(ChatMessage assistant) async {
    if (!assistant.isAssistant || sending) return;
    if (incompleteReplyDraft?.hasSameTranslationSource(assistant) == true) {
      await regenerateIncompleteReply();
      return;
    }
    await _stopTurnAudio();
    final job = await db.restartLatestCompletedReply(
      assistant.id,
      expectedRevision: assistant.sourceRevision,
    );
    if (job == null) {
      _showTemporaryHint('只能重新生成当前最新回复；如果后台仍在整理，请稍后再试。');
      return;
    }
    messages = await db.recentMessages(limit: 160);
    notice = null;
    error = null;
    _safeNotify();
    await _runTrustedCurrentProcessGeneration(job, leaseAlreadyHeld: false);
  }

  Future<void> confirmIncompleteReply() async {
    final jobId = incompleteReplyJobId;
    if (jobId == null || sending) return;
    final ownsLease = await db.tryAcquireLocalLease(
      'chat_turn_lease',
      holdFor: const Duration(seconds: 30),
    );
    if (!ownsLease) {
      _showTemporaryHint('另一处聊天窗口正在使用回复通道，请稍后再确认。');
      return;
    }
    final cancellation = GenerationCancellationToken();
    _activeGenerationCancellation = cancellation;
    _activeGenerationJobId = jobId;
    sending = true;
    error = null;
    _safeNotify();
    try {
      final before = await db.generationJobById(jobId);
      _activeGenerationAssistantMessageId = before?.assistantMessageId;
      final user = before == null
          ? null
          : await db.messageById(before.userMessageId);
      final result = await generationRunner.confirmIncompleteDraft(jobId, cancellationToken: cancellation);
      if (result.completed) {
        _clearIncompleteReplyDraft();
        if (result.notice case final confirmation?) _showTemporaryHint(confirmation);
        _holdFinalSmallForm(result.assistant!, voice: false);
        messages = await db.recentMessages(limit: 120);
        if (user != null && user.isUser) {
          await memoryExtractor.extractFromTurn(
            user: user,
            assistant: result.assistant!,
          );
        }
      } else {
        error = result.status == 'cancelled_by_user' ? null :
            result.error?.toString() ?? result.notice ?? '确认这条回复失败，请再试一次。';
        await _restoreIncompleteReplyDraft();
      }
    } on GenerationCancelledByUserException {
      await db.cancelGenerationJobByUser(jobId);
      await _restoreIncompleteReplyDraft();
    } finally {
      if (identical(_activeGenerationCancellation, cancellation)) {
        _activeReplyControl?.onChanged = null;
        _activeReplyControl = null;
        _externalDeepSeekSelected = false;
        _activeGenerationCancellation = null;
        _activeGenerationJobId = null;
        _activeGenerationAssistantMessageId = null;
      }
      sending = false;
      await db.releaseLocalLease('chat_turn_lease');
      _safeNotify();
    }
  }

  void dismissNotice() {
    notice = null;
    unawaited(db.setSettingsAtomically({
      _persistentFallbackNoticeKey: '',
      ThirdChannelFailureNotice.dismissedAtKey:
          DateTime.now().millisecondsSinceEpoch.toString(),
    }));
    _safeNotify();
  }

  Future<void> _runTrustedCurrentProcessGeneration(
    GenerationJob job, {
    required bool leaseAlreadyHeld,
  }) async {
    if (_disposed) {
      if (leaseAlreadyHeld) await db.releaseLocalLease('chat_turn_lease');
      return;
    }
    if (!await db.brainWorkAllowed()) {
      await db.suspendGenerationJob(
        job.id,
        reason: 'active_brain_unavailable',
      );
      if (leaseAlreadyHeld) await db.releaseLocalLease('chat_turn_lease');
      messages = await db.recentMessages(limit: 120);
      generationInterruptions =
          await db.recentGenerationInterruptions(limit: 20);
      _safeNotify();
      return;
    }

    var ownsLease = leaseAlreadyHeld;
    if (!ownsLease) {
      ownsLease = await db.tryAcquireLocalLease(
        'chat_turn_lease',
        holdFor: const Duration(seconds: 30),
      );
    }
    if (!ownsLease) {
      await db.suspendGenerationJob(
        job.id,
        reason: 'chat_turn_lease_busy',
      );
      messages = await db.recentMessages(limit: 120);
      generationInterruptions =
          await db.recentGenerationInterruptions(limit: 20);
      _showTemporaryHint('另一处聊天窗口暂时占用回复通道，本轮会自动继续。');
      return;
    }

    final user = await db.messageById(job.userMessageId);
    if (user == null || !user.isUser) {
      await db.cancelGenerationJobByUser(job.id);
      await db.releaseLocalLease('chat_turn_lease');
      return;
    }

    messages = await db.recentMessages(limit: 160);
    sending = true;
    _petGenerationActive = true;
    recoveringGeneration = false;
    cancellingGeneration = false;
    streamingReasoning = '';
    streamingContent = '';
    agentActivity = null;
    agentActivities = <AgentToolActivity>[];
    error = null;
    // The first visible Stop button must already own this job, even
    // while the provider settings are still loading.
    final cancellation = GenerationCancellationToken();
    _externalDeepSeekSelected = false;
    _activeGenerationCancellation = cancellation;
    _activeGenerationJobId = job.id;
    _activeGenerationAssistantMessageId = job.assistantMessageId;
    _replacementRevision = job.completedAt == null ? null : job.assistantSourceRevision;
    _safeNotify();

    try {
      cancellation.throwIfCancelled();
      nsfwRouting = (await db.getSetting('nsfw_manual_override') ?? '').isEmpty;
      _secondChannelEnabled = (await secureConfig.readChatProvider()).isGeminiRelay;
      _thirdChannelEnabled = await _readThirdEnabled();
      cancellation.throwIfCancelled();
      _activeReplyControl = FinalReplyControl()..onChanged = _safeNotify;
      _safeNotify();
      await _executeCurrentProcessGeneration(
        job: job,
        user: user,
        cancellation: cancellation,
      );
    } on GenerationCancelledByUserException {
      await _stopTurnAudio();
      await db.cancelGenerationJobByUser(job.id);
      messages = await db.recentMessages(limit: 120);
      generationInterruptions =
          await db.recentGenerationInterruptions(limit: 20);
      error = null;
    } catch (_) {
      await _stopTurnAudio();
      await db.deferGenerationJob(
        job.id,
        delay: const Duration(seconds: 3),
        reason: 'trusted_process_exception',
      );
      messages = await db.recentMessages(limit: 120);
      generationInterruptions =
          await db.recentGenerationInterruptions(limit: 20);
      _showTemporaryHint('这一轮没有被删除，已经转入自动恢复。');
    } finally {
      sending = false;
      nsfwRouting = false;
      _petGenerationActive = false;
      recoveringGeneration = false;
      cancellingGeneration = false;
      streamingReasoning = '';
      streamingContent = '';
      agentActivity = null;
      agentActivities = <AgentToolActivity>[];
      if (identical(_activeGenerationCancellation, cancellation)) {
        _activeReplyControl?.onChanged = null;
        _activeReplyControl = null;
        _externalDeepSeekSelected = false;
        _activeGenerationCancellation = null;
        _activeGenerationJobId = null;
        _activeGenerationAssistantMessageId = null;
        _replacementRevision = null;
      }
      await db.releaseLocalLease('chat_turn_lease');
      _safeNotify();
      if (!cancellation.isCancelled) {
        unawaited(_scheduleGenerationRecovery());
      }
    }
  }

  Future<void> resumePendingGeneration() async {
    if (_disposed || sending || recoveringGeneration) return;
    if (!await db.brainWorkAllowed()) return;

    recoveringGeneration = true;
    cancellingGeneration = false;
    error = null;
    _safeNotify();
    try {
      final finalized = await generationRecovery.recoverOne();
      if (finalized) {
        await _stopTurnAudio();
        messages = await db.recentMessages(limit: 120);
        generationInterruptions =
            await db.recentGenerationInterruptions(limit: 20);
        externalGenerationActive = false;
        _externalGenerationAssistantMessageId = null;
        streamingReasoning = '';
        streamingContent = '';
        agentActivity = null;
        agentActivities = <AgentToolActivity>[];
        error = null;
      }
    } catch (exception) {
      final raw = exception.toString();
      await db.setSetting(
        'last_generation_recovery_error',
        raw.length <= 320 ? raw : raw.substring(0, 320),
      );
      error = '上次中断的回复还没有清理完成：$raw';
    } finally {
      recoveringGeneration = false;
      _petGenerationActive = false;
      _safeNotify();
      if (await db.nextGenerationRecoveryDelay() != null) {
        unawaited(
          _scheduleGenerationRecovery(
            extraDelay: const Duration(seconds: 4),
          ),
        );
      }
    }
  }

  Future<void> _scheduleGenerationRecovery({Duration extraDelay = Duration.zero}) async {
    if (_disposed || externalRecoveryOrchestrator) return;
    final epoch = ++_recoveryScheduleEpoch;
    final delay = await db.nextGenerationRecoveryDelay();
    if (delay == null || _disposed) return;
    var bounded = delay;
    if (bounded > const Duration(minutes: 2)) bounded = const Duration(minutes: 2);
    bounded += extraDelay;
    if (bounded < const Duration(milliseconds: 500)) {
      bounded = const Duration(milliseconds: 500);
    }
    await Future<void>.delayed(bounded);
    if (_disposed || epoch != _recoveryScheduleEpoch) return;
    await resumePendingGeneration();
  }

  /// Opening/resuming full chat must also wake orphaned overlay work. Merely
  /// projecting the durable running flag cannot restart a dead provider call.
  void wakePendingGeneration() {
    if (_disposed || sending || recoveringGeneration || externalRecoveryOrchestrator) return;
    unawaited(_scheduleGenerationRecovery());
  }

  /// Stops the current reply as one operation: model stream, durable recovery,
  /// streaming UI, and speech. The database transition wins against late
  /// tokens through the existing run-token fence. Do not report completion
  /// until the foreground or background runner has released the durable chat
  /// lease; otherwise the UI can say "stopped" while backup and the next turn
  /// are still blocked by the old provider socket.
  String? get generationJobId => _activeGenerationJobId ?? _externalReplyJobId ?? incompleteReplyJobId;
  Object? get generationIdentity => _activeGenerationCancellation ?? generationJobId;

  Future<void> cancelCurrentGeneration({String? targetJobId, Object? expectedIdentity}) async {
    if (_disposed || cancellingGeneration) return;
    if (expectedIdentity != null && expectedIdentity != generationIdentity) return;
    final ownedJobId = generationJobId;
    final jobId = targetJobId ?? ownedJobId;
    final affectsLocal = targetJobId == null || targetJobId == ownedJobId;
    // Capture before any audio/database wait; never discover a later task.
    final token = affectsLocal ? _activeGenerationCancellation : null;
    final leaseAtClick = db.getSetting('chat_turn_lease');
    token?.cancel();
    cancellingGeneration = true;
    if (affectsLocal) {
      _petGenerationActive = false;
      error = null;
      _recoveryScheduleEpoch++;
      streamingReasoning = '';
      streamingContent = '';
      agentActivity = null;
      agentActivities = <AgentToolActivity>[];
    }
    _safeNotify();
    try {
      if (jobId != null) {
        await db.cancelGenerationJobByUser(jobId);
        if (incompleteReplyJobId == jobId) await _restoreIncompleteReplyDraft();
      }
      if (affectsLocal) await _stopTurnAudio();
      final rawLease = await leaseAtClick ?? '';
      final leaseToken = rawLease.contains('|') ? rawLease.split('|').first : '';
      Future<bool> oldLeaseHeld() async {
        if (leaseToken.isEmpty) return false;
        final raw = await db.getSetting('chat_turn_lease') ?? '';
        return raw.startsWith('$leaseToken|') && await db.isLocalLeaseHeld('chat_turn_lease');
      }
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (await oldLeaseHeld() && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      final stopped = !await oldLeaseHeld();
      messages = await db.recentMessages(limit: 120);
      generationInterruptions = await db.recentGenerationInterruptions(limit: 20);
      if (affectsLocal) {
        externalGenerationActive = false;
        failedReplyAvailable = false;
        _externalGenerationAssistantMessageId = null;
      }
      if (!stopped) error = '停止请求已经写入，但旧回复连接尚未退出；请稍候，不要立即恢复备份。';
    } finally {
      cancellingGeneration = false;
      _safeNotify();
    }
  }

  TtsEmotionCue? _ttsEmotionCue(ChatMessage message) {
    if (message.emotionKey.isEmpty) return null;
    return TtsEmotionCue(
      key: message.emotionKey,
      label: message.emotionLabel,
      confidence: message.emotionConfidence,
      source: message.emotionSource,
    );
  }

  Future<ChatLanguage> sharedSpeechLanguage() async =>
      ChatLanguage.tryParse(await db.getSetting('tts_language')) ?? ChatLanguage.chinese;

  int _manualSpeechRequest = 0;

  Future<void> speakMessage(
    ChatMessage message, {
    ChatLanguage language = ChatLanguage.chinese,
    bool rememberLanguage = true,
    bool Function()? canStart,
    void Function(PlaybackIntent)? onIntent,
  }) async {
    if (!message.isAssistant) return;
    if (message.id == incompleteReplyDraft?.id &&
        !incompleteReplyDraft!.hasSameTranslationSource(message)) return;
    final request = ++_manualSpeechRequest;
    var projected = message;
    if (language != ChatLanguage.chinese && _hasPlausibleLanguageVariant(message, language)) {
      final generation = ttsPlayback.generation;
      final cached = await _currentCachedSpeech(message, language);
      if (_disposed || cached == null || request != _manualSpeechRequest ||
          generation != ttsPlayback.generation) return;
      projected = cached;
    }
    // The overlay may have cancelled while a cached translation was read.
    if (canStart?.call() == false) return;
    final playbackIntent = ttsPlayback.createIntent(ownerId: message.id);
    onIntent?.call(playbackIntent);
    if (language != ChatLanguage.chinese &&
        !_hasPlausibleLanguageVariant(message, language)) {
      try {
        if (message.id == incompleteReplyDraft?.id) {
          final draftJob = incompleteReplyJobId;
          final draftFence = await db.captureBrainWorkFence();
          final originalJob = draftJob == null ? null : await db.generationJobById(draftJob);
          if (draftFence == null || originalJob == null || originalJob.status != 'awaiting_confirmation' ||
              EmotionEnvelope.streamingVisible(originalJob.partialContent) != message.content) {
            throw const BrainWorkInvalidated();
          }
          final firstConnection = await secureConfig.readFirstProfile();
          final apiKey = firstConnection.apiKey;
          if (apiKey.isEmpty) {
            throw const MessageLanguageVariantException(
              '请先填写必填的 DeepSeek API Key。',
            );
          }
          final translated = await languageVariantService.gateway.translate(
            model: await FirstChannelModel.read(db),
            apiKey: apiKey,
            endpoint: firstConnection.endpoint,
            source: message.displaySegments,
            target: language,
          );
          final currentJob = await db.generationJobById(originalJob.id);
          final currentEpoch = await db.brainWorkFenceCurrent(draftFence);
          final draft = incompleteReplyDraft;
          if (!playbackIntent.valid || !currentEpoch || draft == null ||
              incompleteReplyJobId != draftJob || currentJob == null || currentJob.status != 'awaiting_confirmation' ||
              currentJob.attempts != originalJob.attempts || currentJob.updatedAt != originalJob.updatedAt ||
              !draft.hasSameTranslationSource(message) ||
              EmotionEnvelope.streamingVisible(currentJob.partialContent) != message.content) {
            throw const BrainWorkInvalidated();
          }
          projected = draft.copyWith(
            languageVariants: <ChatLanguage, ChatLanguageVariant>{
              ...draft.languageVariants,
              language: ChatLanguageVariant(
                messageId: message.id,
                language: language,
                content: ChatSegmentCodec.displayText(translated),
                segments: translated,
              ),
            },
          );
          _translatedDraftOwner = (jobId: currentJob.id, attempts: currentJob.attempts,
              updatedAt: currentJob.updatedAt, fence: draftFence);
          incompleteReplyDraft = projected;
          _safeNotify();
        } else {
          projected = await ensureLanguageVariant(message, language);
        }
      } on BrainWorkInvalidated {
        if (request == _manualSpeechRequest && playbackIntent.valid) await ttsPlayback.stop();
        return;
      } catch (error) {
        if (_disposed || request != _manualSpeechRequest || !playbackIntent.valid) return;
        // stop() releases this claim and advances the queue generation once.
        final releasedGeneration = ttsPlayback.generation + 1;
        bool stillCurrent() => !_disposed && request == _manualSpeechRequest &&
            ttsPlayback.generation == releasedGeneration;
        await ttsPlayback.stop();
        if (!stillCurrent()) return;
        final detail = 'language_variant_${language.key}: $error';
        final database = await db.database;
        await database.transaction((txn) async {
          if (stillCurrent()) {
            await txn.rawInsert('INSERT OR REPLACE INTO settings (key, value) VALUES (?, ?)',
                ['last_tts_error', detail.length <= 320 ? detail : detail.substring(0, 320)]);
          }
        });
        if (!stillCurrent()) return;
        await android.recordTtsClientFailure(
          phase: 'language_variant_failed',
          language: language.key,
          code: error.runtimeType.toString(),
        );
        if (!stillCurrent()) return;
        rethrow;
      }
    }
    if (!playbackIntent.valid) return;
    final content = projected.contentFor(language).trim();
    if (content.isEmpty) {
      if (playbackIntent.valid) await ttsPlayback.stop();
      return;
    }
    try {
      if (rememberLanguage) await db.setSetting('tts_language', language.key);
      await ttsPlayback.playText(
        content,
        intent: playbackIntent,
        manual: true,
        ownerId: message.id,
        emotion: _ttsEmotionCue(message),
        language: language,
      );
    } catch (_) {
      if (playbackIntent.valid) await ttsPlayback.stop();
      rethrow;
    }
  }

  Future<ChatMessage?> _currentCachedSpeech(ChatMessage message, ChatLanguage language) async {
    final ChatMessage? current;
    if (message.id == incompleteReplyDraft?.id) {
      final owner = _translatedDraftOwner;
      if (owner == null || incompleteReplyJobId != owner.jobId) return null;
      final job = await db.generationJobById(owner.jobId);
      if (job == null || job.status != 'awaiting_confirmation' ||
          job.attempts != owner.attempts || job.updatedAt != owner.updatedAt ||
          job.assistantSourceRevision != message.sourceRevision ||
          EmotionEnvelope.streamingVisible(job.partialContent) != message.content ||
          !await db.brainWorkFenceCurrent(owner.fence) || _translatedDraftOwner != owner) return null;
      current = incompleteReplyDraft;
    } else {
      final fence = await db.captureBrainWorkFence();
      if (fence == null) return null;
      current = await db.messageById(message.id);
      if (!await db.brainWorkFenceCurrent(fence)) return null;
    }
    if (current == null || !current.hasSameTranslationSource(message) ||
        !_hasPlausibleLanguageVariant(current, language)) return null;
    return current;
  }

  Future<ChatMessage> ensureLanguageVariant(
    ChatMessage message,
    ChatLanguage language,
  ) async {
    if (language == ChatLanguage.chinese ||
        _hasPlausibleLanguageVariant(message, language)) {
      return message;
    }
    final key = '${message.id}:${language.key}';
    _preparingLanguageVariants.update(key, (count) => count + 1, ifAbsent: () => 1);
    _safeNotify();
    try {
      final fence = await db.captureBrainWorkFence();
      if (fence == null) throw const BrainWorkInvalidated();
      final variant = await languageVariantService.ensure(
        message: message, language: language, workFence: fence,
      );
      final stored = await db.messageById(message.id);
      if (stored == null || !stored.hasSameTranslationSource(message) ||
          !await db.brainWorkFenceCurrent(fence)) throw const BrainWorkInvalidated();
      final index = messages.indexWhere((item) => item.id == message.id);
      if (_disposed || (index >= 0 && !messages[index].hasSameTranslationSource(message))) {
        throw const BrainWorkInvalidated();
      }
      final current = index < 0 ? stored : messages[index];
      final updated = current.copyWith(languageVariants: {...current.languageVariants, language: variant});
      if (index >= 0) messages = [...messages]..[index] = updated;
      return updated;
    } finally {
      if (_preparingLanguageVariants.update(key, (count) => count - 1) == 0) {
        _preparingLanguageVariants.remove(key);
      }
      _safeNotify();
    }
  }

  Future<void> stopSpeech() async {
    _finishSmallFormTail();
    final consumed = proactiveSpeech.stopRequested();
    final stopped = ttsPlayback.stop();
    await Future.wait([consumed, stopped, emotionSounds.stop()]);
  }

  bool _hasPlausibleLanguageVariant(
    ChatMessage message,
    ChatLanguage language,
  ) {
    final variant = message.languageVariants[language];
    return variant != null &&
        MessageLanguageVariantDecoder.isPlausibleVariant(variant, language);
  }

  Future<void> onOverlayOpened() => onChatOpened();

  ChatMessage? get latestDialogueMessage => messages.reversed
      .where((message) => message.isUser || message.isAssistant).firstOrNull;

  Future<void> onChatOpened({bool Function()? canStart}) async {
    final policy = ProactiveTtsPolicy.fromSetting(
      await db.getSetting('proactive_tts_policy'),
    );
    if (policy != ProactiveTtsPolicy.whenOverlayOpened) return;
    if ((await db.getSetting('tts_enabled')) == '0') return;
    if (_disposed || generationActive || analyzingImage || canStart?.call() == false) return;

    final latest = latestDialogueMessage;
    if (latest == null || !latest.isAssistant || !latest.isProactive) return;
    final message = latest;
    await proactiveSpeech.deliver(message,
      canStart: () => !_disposed && !generationActive && !analyzingImage &&
          canStart?.call() != false && !ttsState.running,
      play: () async {
        final generation = ttsPlayback.generation;
        final reading = await proactiveSpeech.cachedReading(message);
        if (!await proactiveSpeech.canContinue(message) || _disposed ||
            generation != ttsPlayback.generation || generationActive || analyzingImage ||
            canStart?.call() == false || ttsState.running) return false;
        final intent = ttsPlayback.createIntent(ownerId: message.id,
          canContinue: () async => !_disposed && !generationActive && !analyzingImage &&
              await proactiveSpeech.canContinue(message),
          formForPlayback: message.formContext.isKnown ? message.formContext.form == 'q' : null);
        final visual = ChatVisualResolver.resolveEmotionKey(message.emotionKey);
        await ttsPlayback.playText(reading.text, intent: intent, language: reading.language,
          manual: true, ownerId: message.id, emotion: _ttsEmotionCue(message),
          leadIn: emotionSounds.play(visual, intent: intent).then<void>((_) {}));
        await ttsPlayback.waitUntilIdle();
        return intent.valid && ttsPlayback.playedAny;
      });
  }

  @override
  void dispose() {
    displayTrace.close();
    _draftProgress.dispose();
    _hint.dispose();
    _disposed = true;
    _imageWake?.cancel();
    _petSpeechHeartbeat?.cancel();
    _petSpeechHeartbeat = null;
    _recoveryScheduleEpoch++;
    // Closing/rebuilding a chat surface is lifecycle, not the user's Stop
    // action. Closing the provider client below will hand an unfinished
    // durable turn to retry without withdrawing the user's message.
    unawaited(ttsPlayback.stop());
    unawaited(emotionSounds.stop());
    unawaited(
      _ignorePetStateSync(
        android.setPetConversationState(
          generationActive: false,
          generationPhase: 'idle',
          ttsPhase: 'idle',
        ),
      ),
    );
    visionClient.close();
    client.close();
    super.dispose();
  }
}

class ChatTimelineItem {
  const ChatTimelineItem._({
    required this.createdAt,
    this.message,
    this.interruption,
  });

  factory ChatTimelineItem.message(ChatMessage message) => ChatTimelineItem._(
        createdAt: message.createdAt,
        message: message,
      );

  factory ChatTimelineItem.interruption(GenerationInterruption interruption) =>
      ChatTimelineItem._(
        createdAt: interruption.createdAt,
        interruption: interruption,
      );

  final DateTime createdAt;
  final ChatMessage? message;
  final GenerationInterruption? interruption;

  bool get isInterruption => interruption != null;
}
