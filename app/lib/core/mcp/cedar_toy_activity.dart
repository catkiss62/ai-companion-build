import 'cedar_game_correction.dart';
import 'cedar_conversation_target.dart';
import '../database/cedar_media_schema.dart';
import 'dart:convert';
import '../wishes/wish_store.dart';
import '../wishes/wish_game_evidence.dart';

import 'package:uuid/uuid.dart';
import 'package:sqflite/sqflite.dart';

import '../database/app_database.dart';
import '../database/conversation_source_store.dart';
import '../models/chat_message.dart';
import '../database/brain_work_fence.dart';
import '../ai/generation_cancellation.dart';
import '../database/generation_attempt_fence.dart';
import '../agent/turn_execution_store.dart';
import 'cedar_agent_loop_policy.dart';
import 'cedar_game_protocol.dart';
import 'cedar_play_session_policy.dart';
import 'cedar_play_transition_log.dart';
import 'cedar_receipt_book.dart';
import 'cedar_arcade_receipt.dart';
import 'cedar_solo_episode_policy.dart';
import 'cedar_solo_choice.dart';
import 'cedar_state_merge.dart';
import 'cedar_duel_observer_resolver.dart';
import 'cedar_toy_client.dart';
import 'cedar_timed_play_task.dart';
import 'mcp_protocol.dart';
import 'mcp_turn_state_resolver.dart';

part 'cedar_puzzle_play.dart';

enum CedarParticipationMode {
  unknown('unknown', '待判断'),
  solo('solo', '她自己玩'),
  puzzle('puzzle', '解谜模式'),
  coPlay('co_play', '和你共玩'),
  multiplayer('multiplayer', '多人游戏'),
  hybrid('hybrid', '混合模式');

  const CedarParticipationMode(this.key, this.label);
  final String key;
  final String label;

  bool get playsAlone => this == solo || this == puzzle;

  bool get requiresInvitation => this == coPlay || this == multiplayer;
  bool get supportsSharedParticipation =>
      this == coPlay || this == multiplayer || this == hybrid;

  static CedarParticipationMode fromKey(String? value) => values.firstWhere(
        (item) => item.key == value,
        orElse: () => unknown,
      );
}

/// Durable minimum sharing interval. Ordinary solo play always uses two
/// minutes; legacy viewing-speed keys intentionally migrate to five rounds.
enum CedarViewingPace {
  leisure('every5', '5轮回复', 5),
  fast('every1', '1轮回复', 1),
  spectate('every10', '10轮回复', 10);

  const CedarViewingPace(this.key, this.label, this.shareRounds);
  final String key;
  final String label;
  final int shareRounds;
  Duration get soloStepGap => const Duration(minutes: 2);

  // Retained for callers of the former temporary observation mode. Selecting
  // a sharing interval never increases the drive to play or the play speed.
  bool get isWatching => false;

  static CedarViewingPace fromKey(String? value) => values.firstWhere(
        (item) => item.key == value,
        orElse: () => leisure,
      );
}

enum CedarActivityPhase {
  guideReady('guide_ready', '已读指南'),
  awaitingInvitation('awaiting_invitation', '等待你同意'),
  active('active', '正在玩'),
  waitingUser('waiting_user', '轮到你'),
  waitingRemote('waiting_remote', '等待游戏'),
  paused('paused', '已暂停'),
  completed('completed', '已结束'),
  failed('failed', '遇到问题');

  const CedarActivityPhase(this.key, this.label);
  final String key;
  final String label;

  bool get continuable => this != completed && this != failed;

  static CedarActivityPhase fromKey(String? value) => values.firstWhere(
        (item) => item.key == value,
        orElse: () => guideReady,
      );
}

class CedarGameEvent {
  const CedarGameEvent({
    required this.id,
    required this.kind,
    required this.summary,
    required this.createdAt,
    this.action = '',
    this.inputJson = '',
    this.readOnly,
    this.targetIdentity,
    this.parameterFingerprint = '',
    this.receiptOwner = '',
    this.contentKinds = const <String>[],
    this.viewerUrl = '',
    this.notable = false,
    this.imageData = '',
    this.imageMimeType = '',
    this.imageReference = '',
  });

  final String id;
  final String kind;
  final String summary;
  final DateTime createdAt;
  final String action;
  final String inputJson;
  final bool? readOnly;
  final Map<String, Object?>? targetIdentity;
  final String parameterFingerprint;
  final String receiptOwner;
  Map<String, Object?>? get submittedIdentity {
    if (targetIdentity != null) return targetIdentity;
    try { final value = jsonDecode(inputJson);
      return value is Map ? Map<String, Object?>.from(value) : null;
    } catch (_) { return null; }
  }
  static Map<String, Object?> captureTarget(Map<String, Object?> params) => {
    for (final key in const ['slot','room_id','save_id','session_id','world_id'])
      if (params.containsKey(key)) key: params[key] is num ? params[key] :
        (params[key] is String && (params[key] as String).length <= 128 ? params[key] : ''),
  };

  bool? get isReadOnly {
    if (readOnly != null) return readOnly;
    try {
      final value = jsonDecode(inputJson);
      if (value is Map) {
        if (action == 'cmd' && (value['command'] is! String ||
            (value['command'] as String).trim().isEmpty)) return null;
        return CedarPlatformActionPolicy.isReadOnlyCall(action, Map<String, Object?>.from(value));
      }
    } catch (_) { /* Old truncated payloads cannot establish a write. */ }
    return CedarPlatformActionPolicy.isReadOnly(action) ? true : null;
  }

  // Historical read_only describes transport safety. Derive progress from
  // complete inputs without rewriting the stored receipt or its fingerprint.
  Map<String, dynamic>? _arcadeParams(String gameId) {
    if (gameId != 'arcade' || action != 'cmd') return null;
    try {
      final args = jsonDecode(inputJson);
      if (args is! Map<String, dynamic>) return null;
      final target = targetIdentity;
      if (target != null && (target.keys.any((k) => k != 'slot') ||
          target['slot'] != args['slot'])) return null;
      return args;
    } on FormatException {
      return null;
    }
  }

  ({String command, int? slot})? _arcadeQuery(String gameId) {
    final args = _arcadeParams(gameId);
    if (args == null) return null;
    final command = CedarPlatformActionPolicy.arcadeQueryCommand(gameId, action, args);
    return command == null ? null : (command: command, slot: args['slot'] as int?);
  }

  bool? isQueryFor(String gameId) =>
      _arcadeQuery(gameId) != null ? true : isReadOnly;

  // Use the same exact command and business receipt as the slot notebook.
  // A refusal is still a real response, never a read or a replay permission.
  bool declinedPurchase(String gameId) {
    final params = _arcadeParams(gameId);
    if (params == null) return false;
    return CedarArcadeReceipt.parse(command: CedarArcadeReceipt.commandFor(action, params),
        text: summary, failed: kind == 'failure').declinedPurchase;
  }

  // Apply the same progress test at commit, bookkeeping and timed recovery.
  bool countsAsProgress(String gameId, {String? fullText}) =>
      kind == 'outcome' && isQueryFor(gameId) == false &&
      CedarSoloEpisodePolicy.isStateChangingAction(action) &&
      !const {'wait', 'poll'}.contains(action) &&
      !CedarPlatformActionPolicy.explicitlyRejected(fullText ?? summary) &&
      !CedarActionFeedback.noProgress(fullText ?? summary) && !declinedPurchase(gameId);

  final List<String> contentKinds;
  final String viewerUrl;
  final bool notable;
  final String imageData;
  final String imageMimeType;
  final String imageReference;

  CedarGameEvent withAttachmentImage({
    required String reference,
    required String mimeType,
  }) =>
      CedarGameEvent(
        id: id,
        kind: kind,
        summary: summary,
        createdAt: createdAt,
        action: action,
        inputJson: inputJson,
        readOnly: readOnly,
        targetIdentity: targetIdentity,
        parameterFingerprint: parameterFingerprint,
        receiptOwner: receiptOwner,
        contentKinds: <String>{...contentKinds, 'image'}.toList(growable: false),
        viewerUrl: viewerUrl,
        notable: notable,
        imageData: imageData,
        imageMimeType: mimeType,
        imageReference: reference,
      );

  CedarGameEvent withoutInlineMedia() => imageData.isEmpty
      ? this
      : CedarGameEvent(
          id: id,
          kind: kind,
          summary: summary,
          createdAt: createdAt,
          action: action,
          inputJson: inputJson,
          readOnly: readOnly,
          targetIdentity: targetIdentity,
          parameterFingerprint: parameterFingerprint,
          receiptOwner: receiptOwner,
          contentKinds: contentKinds,
          viewerUrl: viewerUrl,
          notable: notable,
          imageMimeType: imageMimeType,
          imageReference: imageReference,
        );

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'kind': kind,
        'summary': summary,
        'created_at': createdAt.millisecondsSinceEpoch,
        'action': action,
        'input_json': inputJson,
        if (readOnly != null) 'read_only': readOnly,
        if (targetIdentity != null) 'target_identity': targetIdentity,
        if (parameterFingerprint.isNotEmpty) 'parameter_fingerprint': parameterFingerprint,
        if (receiptOwner.isNotEmpty) 'receipt_owner': receiptOwner,
        'content_kinds': contentKinds,
        'viewer_url': viewerUrl,
        'notable': notable,
        'image_data': imageData,
        'image_mime_type': imageMimeType,
        'image_reference': imageReference,
      };

  factory CedarGameEvent.fromJson(Map<Object?, Object?> json) => CedarGameEvent(
        id: json['id']?.toString() ?? '',
        kind: json['kind']?.toString() ?? 'outcome',
        summary: json['summary']?.toString() ?? '',
        createdAt: DateTime.fromMillisecondsSinceEpoch(
          (json['created_at'] as num?)?.toInt() ?? 0,
        ),
        action: json['action']?.toString() ?? '',
        inputJson: json['input_json']?.toString() ?? '',
        readOnly: json['read_only'] is bool ? json['read_only'] as bool : null,
        targetIdentity: json['target_identity'] is Map ? captureTarget(Map<String,Object?>.from(json['target_identity'] as Map)) : null,
        receiptOwner: json['receipt_owner'] is String ? json['receipt_owner'] as String : '',
        parameterFingerprint: json['parameter_fingerprint'] is String && RegExp(r'^[a-f0-9]{64}$').hasMatch(json['parameter_fingerprint'] as String) ? json['parameter_fingerprint'] as String : '',
        contentKinds: (json['content_kinds'] as List?)
                ?.map((item) => item.toString())
                .toList(growable: false) ??
            const <String>[],
        viewerUrl: json['viewer_url']?.toString() ?? '',
        notable: json['notable'] == true,
        imageData: json['image_data']?.toString() ?? '',
        imageMimeType: json['image_mime_type']?.toString() ?? '',
        imageReference: json['image_reference']?.toString() ?? '',
      );
}

class CedarGameSession {
  const CedarGameSession({
    required this.id,
    required this.gameId,
    required this.guide,
    required this.guideComplete,
    required this.mode,
    required this.phase,
    required this.updatedAt,
    this.gameTitle = '',
    this.guideCheckedAt,
    this.useRevisedGuide = false,
    this.puzzle = const CedarPuzzleState(),
    this.lastAction = '',
    this.lastOutcome = '',
    this.lastOutcomeAt,
    this.nextActor = 'companion',
    this.waitingReason = '',
    this.viewerUrl = '',
    this.invitationApproved = false,
    this.events = const <CedarGameEvent>[],
    this.nextActionAt,
    this.continuationAction = '',
    this.continuationParamsJson = '',
    this.continuationWaitScope = '',
    this.pendingRoomMessage = '',
    this.seenRoomMessageKeys = const <String>[],
    this.ownRoomAliases = const <String>[],
    this.adviceNotes = const <String>[],
    this.adviceAt = const <String, int>{},
    this.ruleCorrections = const <CedarGameCorrection>[],
    this.arrangementSaveEpochs = const <String, String>{},
    this.receiptNotes = const <String, CedarReceiptNote>{},
    this.pendingTerminalKey = '',
    this.pendingTerminalSummary = '',
    this.pauseSource = '',
  });

  final String id;
  final String gameId;
  final String gameTitle;
  final String guide;
  final bool guideComplete;
  final DateTime? guideCheckedAt;
  final bool useRevisedGuide;
  bool guideNeedsRefresh(DateTime now) {
    final checked = (guideCheckedAt ?? updatedAt).toLocal();
    final today = now.toLocal();
    return !guideComplete || DateTime(checked.year, checked.month, checked.day)
        .isBefore(DateTime(today.year, today.month, today.day));
  }

  final CedarParticipationMode mode;
  final CedarPuzzleState puzzle;
  final CedarActivityPhase phase;
  final String lastAction;
  final String lastOutcome;
  final DateTime? lastOutcomeAt;

  DateTime? get progressAt => lastOutcomeAt ?? events.reversed
      .where((event) => const {'outcome', 'failure', 'platform_action', 'platform_failure'}.contains(event.kind) &&
          lastOutcome.isNotEmpty && (event.summary == lastOutcome ||
          lastOutcome.startsWith(event.summary)))
      .map((event) => event.createdAt).firstOrNull;
  final String nextActor;
  final String waitingReason;
  final String viewerUrl;
  final bool invitationApproved;
  final DateTime updatedAt;
  final List<CedarGameEvent> events;
  final DateTime? nextActionAt;
  final String continuationAction;
  final String continuationParamsJson;
  final String continuationWaitScope;
  final String pendingRoomMessage;
  final List<String> seenRoomMessageKeys;
  final List<String> ownRoomAliases;
  final List<String> adviceNotes;
  final Map<String, int> adviceAt;

  // A session can be refreshed many times without a new user suggestion.
  // Never use updatedAt to give undated historical advice a new lease.
  List<String> activeAdvice([DateTime? now]) {
    final at = (now ?? DateTime.now()).millisecondsSinceEpoch;
    return adviceNotes.where((text) => CedarGameAdvicePolicy.fresh(adviceAt[text], at))
        .toList(growable: false);
  }

  final List<CedarGameCorrection> ruleCorrections;
  final Map<String, String> arrangementSaveEpochs;
  final Map<String, CedarReceiptNote> receiptNotes;

  CedarReceiptNote? receiptFor(String owner, String slot) {
    final note = receiptNotes[slot];
    if (note == null || owner.isEmpty || slot.isEmpty) return null;
    return note.scope == CedarReceiptNote.key(owner, slot, arrangementSaveEpochs[slot])
        ? note : null;
  }

  final String pendingTerminalKey;
  final String pendingTerminalSummary;
  final String pauseSource;

  bool get continuable => phase.continuable && guideComplete;
  bool get companionCanContinue =>
      continuable &&
      phase != CedarActivityPhase.awaitingInvitation &&
      phase != CedarActivityPhase.waitingUser &&
      phase != CedarActivityPhase.paused &&
      (nextActor == 'companion' ||
          nextActor.isEmpty ||
          (nextActor == 'wait' && nextActionAt != null));
  static const revisedContinuationScope = 'guide_revision_check';
  bool get continuationNeedsReview => continuationWaitScope == revisedContinuationScope;
  bool permitsRevisedCall(String action, Map<String, Object?> params) {
    if (continuationNeedsReview || continuationParamsJson.isNotEmpty) {
      final scoped = CedarExecutableCallPolicy.hydrateTransportParams(
        planned: const {},
        continuationParamsJson: continuationParamsJson,
        lastOutcome: continuationNeedsReview ? lastOutcome : '',
      );
      for (final key in const ['room_id', 'session_id', 'match_id']) {
        if (scoped[key] != null && params[key] != null &&
            scoped[key].toString() != params[key].toString()) return false;
      }
    }
    if (!continuationNeedsReview) return true;
    if (CedarExecutableCallPolicy.unresolvedRevisedIdentity(
      continuationParamsJson, lastOutcome, params,
      readOnly: CedarPlatformActionPolicy.isReadOnlyCall(action, params),
    )) return false;
    final verb = action == 'cmd' ? (params['command']?.toString() ?? '').trim().split(RegExp(r'\s+')).first : action;
    if (verb.isEmpty) return false;
    final label = RegExp.escape(verb);
    final retired = RegExp('(?<![A-Za-z0-9_])$label(?![A-Za-z0-9_])[`"\x27\\s：（）():=-]*(?:已?停用|已?废弃|已移除|不再支持|deprecated|removed|disabled)', caseSensitive:false);
    final retiredBeforeName = RegExp(
      '(?<![A-Za-z0-9_未不])(?:已(?:经)?|现已)?(?:移除|删除|废弃|弃用|停用|不再支持|removed|deprecated|disabled)'
      '(?:了|的)?[ \\t]*(?:(?:动作|命令|指令|接口|action|command)[ \\t]*)?[:：]?[ \\t]*[`"\x27]?$label(?![A-Za-z0-9_])',
      caseSensitive: false,
    );
    final negated = RegExp(r'(?:没有|并未|尚未|不会|不应|不要|避免|未|勿|never|not|without)\s*$',caseSensitive:false);
    if (retired.hasMatch(guide) || retiredBeforeName.allMatches(guide)
        .any((m) => !negated.hasMatch(guide.substring(0,m.start)))) return false;
    if (!RegExp('(?<![A-Za-z0-9_])$label(?![A-Za-z0-9_])', caseSensitive:false).hasMatch(guide)) return false;
    return nextActor == 'companion' || CedarPlatformActionPolicy.isReadOnlyCall(action, params);
  }

  bool get hasContinuationCall => continuationAction.trim().isNotEmpty;
  bool get hasPendingRoomMessage => pendingRoomMessage.trim().isNotEmpty;
  bool get hasPendingTerminalDelivery =>
      pendingTerminalKey.trim().isNotEmpty &&
      pendingTerminalSummary.trim().isNotEmpty;
  /// Cedar can legitimately ask the client to wait, but a wait without an
  /// exact follow-up call or a wake-up time has no executable route. Keeping
  /// such a session active forever blocks both this game and every other game.
  bool get isUnroutableRemoteWait =>
      guideComplete &&
      phase == CedarActivityPhase.waitingRemote &&
      nextActor == 'wait' &&
      !hasContinuationCall &&
      nextActionAt == null;
  bool get companionCanObserve =>
      CedarServerContinuationPolicy.canObserve(
        guideComplete: guideComplete,
        phaseContinuable: phase.continuable &&
            phase != CedarActivityPhase.awaitingInvitation,
        paused: phase == CedarActivityPhase.paused,
        hasContinuationCall: hasContinuationCall,
        nextActor: nextActor,
      );
  bool get needsGuideRetry => !guideComplete && guideCheckedAt != null &&
      (phase == CedarActivityPhase.active || phase == CedarActivityPhase.guideReady ||
       phase == CedarActivityPhase.waitingRemote || hasContinuationCall && phase == CedarActivityPhase.waitingUser);
  bool get needsContinuation => companionCanContinue || companionCanObserve || needsGuideRetry;

  bool keepingPuzzleUntilLater(DateTime now) =>
      mode == CedarParticipationMode.puzzle &&
      phase == CedarActivityPhase.active &&
      nextActor == 'companion' &&
      waitingReason == CedarPuzzleState.keepReason &&
      nextActionAt?.isAfter(now) == true;
  bool get isParkedUnresolvedWrite => phase==CedarActivityPhase.paused && pauseSource=='blocked_unresolved_write';
  bool get canRevisitAfterBudget {
    if (phase != CedarActivityPhase.paused || nextActor != 'companion' ||
        hasContinuationCall || hasPendingTerminalDelivery ||
        hasPendingRoomMessage || ownRoomAliases.isNotEmpty) {
      return false;
    }
    final autonomousBreak = const {CedarSoloChoice.nextCatalog,
        CedarSoloChoice.localRest}.contains(pauseSource);
    // A refreshed guide may no longer declare the mode. The original choice
    // was made in a verified solo game. Let the next planner classify it like
    // a fresh guide, without carrying over consent for shared play.
    if (autonomousBreak && guideComplete && useRevisedGuide &&
        mode == CedarParticipationMode.unknown) {
      return true;
    }
    return mode.playsAlone && (autonomousBreak ||
        const {'budget_complete', 'solo_variety'}.contains(pauseSource));
  }

  /// Limit planning context only. Room state, continuations, dispatch fences,
  /// the player's history and unresolved write reconciliation stay untouched.
  CedarGameSession planningEvidence(String owner, {Map<String, Object?>? target}) {
    if (owner.isEmpty || gameId != 'arcade' || !mode.playsAlone ||
        hasContinuationCall || hasPendingRoomMessage) return this;
    final retained = <CedarGameEvent>[];
    var seenPlay = false;
    var keepLatest = false;
    String? activeSlot = target == null ? null : CedarReceiptNote.slotFor(guide, target);
    for (final event in events.reversed) {
      if (event.kind == 'guide' && event.action == 'guide_changed') break;
      if (event.kind != 'outcome' && event.kind != 'failure') {
        retained.add(event);
        continue;
      }
      if (event.receiptOwner != owner) break;
      final args = event.submittedIdentity;
      final slot = args == null ? '' : CedarReceiptNote.slotFor(guide, args);
      if (!seenPlay) {
        seenPlay = true;
        activeSlot ??= slot;
        keepLatest = slot.isNotEmpty && slot == activeSlot;
      }
      if (slot.isEmpty || slot != activeSlot) continue;
      retained.add(event);
      if (arrangementSaveEpochs[slot] == event.id) break;
    }
    return copyWith(events: retained.reversed.toList(),
        lastAction: keepLatest ? lastAction : '', lastOutcome: keepLatest ? lastOutcome : '');
  }

  /// New queries may supply missing facts. Only reuse evidence since the last
  /// accepted mutation; failures never invalidate an already-read snapshot.
  bool repeatsUnchangedRead(String action, Map<String,Object?> params, {DateTime? now}) {
    final arcade = CedarPlatformActionPolicy.arcadeQueryCommand(gameId, action, params);
    if (arcade == null && !CedarPlatformActionPolicy.isReadOnlyCall(action, params)) return false;
    final defaultSlot = arcade != null && CedarSaveSlotPolicy.supportsFiveSlots(guide) ? 1 : null;
    final instant = now ?? DateTime.now();
    for (final event in events.reversed) {
      if (event.kind == 'guide' && event.action == 'guide_changed') break;
      // A prolonged absence, external account activity or a restore can
      // invalidate a cabinet snapshot even without a local play command.
      if (arcade != null && (event.createdAt.isAfter(instant) ||
          instant.difference(event.createdAt) >= const Duration(hours: 1))) break;
      if (event.kind != 'outcome') continue;
      final prior = event._arcadeQuery(gameId);
      if (prior == null && event.isReadOnly != true &&
          !CedarPlatformActionPolicy.isResultSnapshot(event.action)) break;
      if (event.action != action) continue;
      if (arcade != null) {
        if (prior != null && arcade == prior.command &&
            (params['slot'] ?? defaultSlot) == (prior.slot ?? defaultSlot)) return true;
        continue;
      }
      if (event.parameterFingerprint.isNotEmpty) {
        if (event.parameterFingerprint == turnPayloadHash(params)) return true;
        continue;
      }
      try {
        final input=jsonDecode(event.inputJson);
        if (input is Map && turnPayloadHash(input)==turnPayloadHash(params)) return true;
      } catch (_) {
        if (params.isEmpty && event.inputJson.isEmpty) return true;
      }
    }
    return false;
  }

  bool get canRecheckTurn {
    if (phase != CedarActivityPhase.waitingUser || hasContinuationCall) return false;
    final actor = puzzle.serverTurn.isEmpty ? McpTurnStateResolver.resolve(lastOutcome)?.nextActor : puzzle.serverTurn;
    return !const {'user', 'shared', 'wait', 'finished'}.contains(actor);
  }

  String get displayName => gameTitle.trim().isEmpty ? gameId : gameTitle;

  CedarGameSession copyWith({
    String? gameTitle,
    String? guide,
    bool? guideComplete,
    DateTime? guideCheckedAt,
    bool? useRevisedGuide,
    CedarParticipationMode? mode,
    CedarPuzzleState? puzzle,
    CedarActivityPhase? phase,
    String? lastAction,
    String? lastOutcome,
    DateTime? lastOutcomeAt,
    String? nextActor,
    String? waitingReason,
    String? viewerUrl,
    bool? invitationApproved,
    DateTime? updatedAt,
    List<CedarGameEvent>? events,
    DateTime? nextActionAt,
    bool clearNextActionAt = false,
    String? continuationAction,
    String? continuationParamsJson,
    String? continuationWaitScope,
    bool clearContinuation = false,
    String? pendingRoomMessage,
    bool clearPendingRoomMessage = false,
    List<String>? seenRoomMessageKeys,
    List<String>? ownRoomAliases,
    List<String>? adviceNotes,
    Map<String, int>? adviceAt,
    List<CedarGameCorrection>? ruleCorrections,
    Map<String, String>? arrangementSaveEpochs,
    Map<String, CedarReceiptNote>? receiptNotes,
    String? pendingTerminalKey,
    String? pendingTerminalSummary,
    bool clearPendingTerminal = false,
    String? pauseSource,
  }) =>
      CedarGameSession(
        id: id,
        gameId: gameId,
        gameTitle: gameTitle ?? this.gameTitle,
        guide: guide ?? this.guide,
        guideComplete: guideComplete ?? this.guideComplete,
        guideCheckedAt: guideCheckedAt ?? this.guideCheckedAt,
        useRevisedGuide: useRevisedGuide ?? this.useRevisedGuide,
        mode: mode ?? this.mode,
        puzzle: puzzle ?? this.puzzle,
        phase: phase ?? this.phase,
        lastAction: lastAction ?? this.lastAction,
        lastOutcome: lastOutcome ?? this.lastOutcome,
        lastOutcomeAt: lastOutcomeAt ?? this.lastOutcomeAt,
        nextActor: nextActor ?? this.nextActor,
        waitingReason: waitingReason ?? this.waitingReason,
        viewerUrl: viewerUrl ?? this.viewerUrl,
        invitationApproved: invitationApproved ?? this.invitationApproved,
        updatedAt: updatedAt ?? this.updatedAt,
        events: events ?? this.events,
        nextActionAt:
            clearNextActionAt ? null : nextActionAt ?? this.nextActionAt,
        continuationAction:
            clearContinuation ? '' : continuationAction ?? this.continuationAction,
        continuationParamsJson: clearContinuation
            ? ''
            : continuationParamsJson ?? this.continuationParamsJson,
        continuationWaitScope: clearContinuation
            ? ''
            : continuationWaitScope ?? this.continuationWaitScope,
        pendingRoomMessage: clearPendingRoomMessage
            ? ''
            : pendingRoomMessage ?? this.pendingRoomMessage,
        seenRoomMessageKeys:
            seenRoomMessageKeys ?? this.seenRoomMessageKeys,
        ownRoomAliases: ownRoomAliases ?? this.ownRoomAliases,
        adviceNotes: adviceNotes ?? this.adviceNotes,
        adviceAt: adviceAt ?? this.adviceAt,
        ruleCorrections: ruleCorrections ?? this.ruleCorrections,
        arrangementSaveEpochs: arrangementSaveEpochs ?? this.arrangementSaveEpochs,
        receiptNotes: receiptNotes ?? this.receiptNotes,
        pendingTerminalKey: clearPendingTerminal
            ? ''
            : pendingTerminalKey ?? this.pendingTerminalKey,
        pendingTerminalSummary: clearPendingTerminal
            ? ''
            : pendingTerminalSummary ?? this.pendingTerminalSummary,
        pauseSource: pauseSource ?? this.pauseSource,
      );

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'game_id': gameId,
        'game_title': gameTitle,
        'guide': guide,
        'guide_complete': guideComplete,
        if (useRevisedGuide) 'use_revised_guide': true,
        if (guideCheckedAt != null) 'guide_checked_at': guideCheckedAt!.millisecondsSinceEpoch,
        'mode': mode.key,
        if (!puzzle.empty) 'puzzle_play': puzzle.toJson(),
        'phase': phase.key,
        'last_action': lastAction,
        'last_outcome': lastOutcome,
        'last_outcome_at': lastOutcomeAt?.millisecondsSinceEpoch,
        'next_actor': nextActor,
        'waiting_reason': waitingReason,
        'viewer_url': viewerUrl,
        'invitation_approved': invitationApproved,
        'updated_at': updatedAt.millisecondsSinceEpoch,
        'next_action_at': nextActionAt?.millisecondsSinceEpoch ?? 0,
        'continuation_action': continuationAction,
        'continuation_params_json': continuationParamsJson,
        'continuation_wait_scope': continuationWaitScope,
        'pending_room_message': pendingRoomMessage,
        'seen_room_message_keys': seenRoomMessageKeys,
        'own_room_aliases': ownRoomAliases,
        'advice_notes': adviceNotes,
        'advice_at': [for (final text in adviceNotes) adviceAt[text] ?? 0],
        'rule_corrections': ruleCorrections.map((v)=>v.toJson()).toList(),
        'arrangement_save_epochs': arrangementSaveEpochs,
        if (receiptNotes.isNotEmpty) 'receipt_notes': receiptNotes.map((k, v) => MapEntry(k, v.toJson())),
        'pending_terminal_key': pendingTerminalKey,
        'pending_terminal_summary': pendingTerminalSummary,
        'pause_source': pauseSource,
        'events': events.map((item) => item.toJson()).toList(growable: false),
      };

  factory CedarGameSession.fromJson(Map<Object?, Object?> json) {
    final nextMillis = (json['next_action_at'] as num?)?.toInt() ?? 0;
    String scoped(String text) => CedarGameAdvicePolicy.scoped(text,
        gameId: json['game_id']?.toString() ?? '', title: json['game_title']?.toString() ?? '');
    final advice = <String, int>{};
    final rawNotes = json['advice_notes'];
    final times = json['advice_at'];
    if (rawNotes is List) {
      for (var i = 0; i < rawNotes.length && advice.length < CedarGameAdvicePolicy.maxNotes; i++) {
        if (rawNotes[i] is! String) continue;
        final note = scoped(rawNotes[i] as String);
        if (note.isEmpty || note.length > CedarGameAdvicePolicy.maxNoteChars) continue;
        final at = times is List && times.length == rawNotes.length ? times[i] : null;
        advice[note] = at is int ? at : 0;
      }
    }
    return CedarGameSession(
      id: json['id']?.toString() ?? '',
      gameId: json['game_id']?.toString() ?? '',
      gameTitle: json['game_title']?.toString() ?? '',
      guide: json['guide']?.toString() ?? '',
      guideComplete: json['guide_complete'] == true,
      useRevisedGuide: json['use_revised_guide'] == true,
      guideCheckedAt: DateTime.fromMillisecondsSinceEpoch(((json['guide_checked_at'] ?? json['updated_at']) as num?)?.toInt() ?? 0),
      mode: CedarParticipationMode.fromKey(json['mode']?.toString()),
      puzzle: CedarPuzzleState.fromJson(json['puzzle_play']),
      phase: CedarActivityPhase.fromKey(json['phase']?.toString()),
      lastAction: json['last_action']?.toString() ?? '',
      lastOutcome: json['last_outcome']?.toString() ?? '',
      lastOutcomeAt: (json['last_outcome_at'] as num?) == null ? null :
          DateTime.fromMillisecondsSinceEpoch((json['last_outcome_at'] as num).toInt()),
      nextActor: json['next_actor']?.toString() ?? 'companion',
      waitingReason: json['waiting_reason']?.toString() ?? '',
      viewerUrl: json['viewer_url']?.toString() ?? '',
      invitationApproved: json['invitation_approved'] == true,
      updatedAt: DateTime.fromMillisecondsSinceEpoch(
        (json['updated_at'] as num?)?.toInt() ?? 0,
      ),
      nextActionAt:
          nextMillis <= 0 ? null : DateTime.fromMillisecondsSinceEpoch(nextMillis),
      continuationAction: json['continuation_action']?.toString() ?? '',
      continuationParamsJson:
          json['continuation_params_json']?.toString() ?? '',
      continuationWaitScope:
          json['continuation_wait_scope']?.toString() ?? '',
      pendingRoomMessage: json['pending_room_message']?.toString() ?? '',
      seenRoomMessageKeys: (json['seen_room_message_keys'] as List?)
              ?.map((item) => item.toString())
              .toList(growable: false) ??
          const <String>[],
      ownRoomAliases: (json['own_room_aliases'] as List?)
              ?.map((item) => item.toString())
              .toList(growable: false) ??
            const <String>[],
      receiptNotes: CedarReceiptNote.decode(json['receipt_notes']),
      arrangementSaveEpochs: (json['arrangement_save_epochs'] is Map)
          ? (json['arrangement_save_epochs'] as Map).map((k,v)=>MapEntry(k.toString(),v.toString()))
          : const <String, String>{},
      ruleCorrections: CedarGameCorrection.decode(json['rule_corrections'])
          .where((item) => scoped(item.text) == item.text).toList(growable: false),
      adviceNotes: advice.keys.toList(growable: false),
      adviceAt: advice,
      pendingTerminalKey: json['pending_terminal_key']?.toString() ?? '',
      pendingTerminalSummary:
          json['pending_terminal_summary']?.toString() ?? '',
      pauseSource: json['pause_source']?.toString() ?? '',
      events: (json['events'] as List?)
              ?.whereType<Map>()
              .map((item) => CedarGameEvent.fromJson(item))
              .toList(growable: false) ??
          const <CedarGameEvent>[],
    );
  }
}

class CedarQueuedSwitch {
  const CedarQueuedSwitch({
    required this.id,
    required this.targetGameId,
    required this.createdAt,
    this.sourceGameId = '',
    this.reason = '',
  });

  final String id;
  final String targetGameId;
  final String sourceGameId;
  final String reason;
  final DateTime createdAt;

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'target_game_id': targetGameId,
        'source_game_id': sourceGameId,
        'reason': reason,
        'created_at': createdAt.millisecondsSinceEpoch,
      };

  factory CedarQueuedSwitch.fromJson(Map<Object?, Object?> json) =>
      CedarQueuedSwitch(
        id: json['id']?.toString() ?? '',
        targetGameId: json['target_game_id']?.toString() ?? '',
        sourceGameId: json['source_game_id']?.toString() ?? '',
        reason: json['reason']?.toString() ?? '',
        createdAt: DateTime.fromMillisecondsSinceEpoch(
          (json['created_at'] as num?)?.toInt() ?? 0,
        ),
      );
}

class CedarCrossGameNotice {
  const CedarCrossGameNotice({
    required this.id,
    required this.sourceGameId,
    required this.targetGameId,
    required this.suggestedAction,
    required this.summary,
    required this.createdAt,
  });

  final String id;
  final String sourceGameId;
  final String targetGameId;
  final String suggestedAction;
  final String summary;
  final DateTime createdAt;

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'source_game_id': sourceGameId,
        'target_game_id': targetGameId,
        'suggested_action': suggestedAction,
        'summary': summary,
        'created_at': createdAt.millisecondsSinceEpoch,
      };

  factory CedarCrossGameNotice.fromJson(Map<Object?, Object?> json) =>
      CedarCrossGameNotice(
        id: json['id']?.toString() ?? '',
        sourceGameId: json['source_game_id']?.toString() ?? '',
        targetGameId: json['target_game_id']?.toString() ?? '',
        suggestedAction: json['suggested_action']?.toString() ?? '',
        summary: json['summary']?.toString() ?? '',
        createdAt: DateTime.fromMillisecondsSinceEpoch(
          (json['created_at'] as num?)?.toInt() ?? 0,
        ),
      );
}

class CedarGameReference {
  const CedarGameReference({required this.gameId, required this.action});
  final String gameId;
  final String action;
}

class CedarGameExecution {
  const CedarGameExecution({
    required this.id,
    required this.gameId,
    required this.action,
    required this.startedAt,
  });

  final String id;
  final String gameId;
  final String action;
  final DateTime startedAt;

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'game_id': gameId,
        'action': action,
        'started_at': startedAt.millisecondsSinceEpoch,
      };

  factory CedarGameExecution.fromJson(Map<Object?, Object?> json) =>
      CedarGameExecution(
        id: json['id']?.toString() ?? '',
        gameId: json['game_id']?.toString() ?? '',
        action: json['action']?.toString() ?? '',
        startedAt: DateTime.fromMillisecondsSinceEpoch(
          (json['started_at'] as num?)?.toInt() ?? 0,
        ),
      );
}

class CedarExecutionPreemptedException implements Exception {
  const CedarExecutionPreemptedException([this.reason = 'preempted']);

  final String reason;

  @override
  String toString() => 'cedar_execution_preempted:$reason';
}

class CedarToyActivityState {
  const CedarToyActivityState({
    required this.activeGameId,
    required this.sessions,
    required this.updatedAt,
    this.queuedSwitches = const <CedarQueuedSwitch>[],
    this.notices = const <CedarCrossGameNotice>[],
    this.execution,
    this.completedPlayRounds = 0,
    this.candleCompletedAt = 0,
    this.switchAwayFromGameId = '',
    this.sourceSnapshot,
    this.sourceFence,
  });

  final String activeGameId;
  final Map<String, CedarGameSession> sessions;
  final List<CedarQueuedSwitch> queuedSwitches;
  final List<CedarCrossGameNotice> notices;
  final CedarGameExecution? execution;
  final DateTime updatedAt;
  final int completedPlayRounds;
  final int candleCompletedAt;
  final String switchAwayFromGameId;

  static final _candleEnding = RegExp(r'第\s*(\d+)\s*/\s*(\d+)\s*幕\s*(?:[·・|｜—-]\s*)?已落幕');

  static bool isCandleEnding(String text) => _candleEnding.allMatches(text)
      .any((match) => match[1] == match[2] && match[1] != '0');

  bool defersAutonomousGame(String gameId, DateTime now) {
    if (gameId.isEmpty) return false;
    if (switchAwayFromGameId == gameId) return true;
    if (gameId != 'candle') return false;
    final recent = now.subtract(const Duration(hours: 48)).millisecondsSinceEpoch;
    if (candleCompletedAt > 0 && candleCompletedAt > recent) return true;
    return sessions[gameId]?.events.any((event) => event.kind == 'outcome' &&
        event.createdAt.millisecondsSinceEpoch > recent &&
        isCandleEnding(event.summary)) ?? false;
  }

  // Process-local read context, excluded from portable JSON.
  final Map<String,Object?>? sourceSnapshot;
  final BrainWorkFence? sourceFence;

  CedarGameSession? get activeSession => sessions[activeGameId];

  // Retain the normal eight recent records plus one additional bank for
  // unfinished sessions. At capacity the autonomous picker can still revisit
  // existing games. Explicit foreground requests retain their own authority.
  bool hasAutonomousSlotFor(String gameId) =>
      sessions.containsKey(gameId) ||
      sessions.length < CedarToyActivityStore.maxAutonomousSessions ||
      sessions.values.any(_mayRetire);

  bool _mayRetire(CedarGameSession game) =>
      game.gameId != activeGameId &&
      !game.phase.continuable &&
      !game.hasContinuationCall && !game.hasPendingRoomMessage &&
      !game.hasPendingTerminalDelivery && game.ownRoomAliases.isEmpty &&
      !queuedSwitches.any((item) => item.targetGameId == game.gameId);

  bool get hasUserTurnContinuation {
    final session = activeSession;
    if (session == null) return false;
    if (session.hasPendingTerminalDelivery) return true;
    if (!session.continuable) return false;
    return CedarServerContinuationPolicy.needsUserTurnTools(
      guideReady: session.phase == CedarActivityPhase.guideReady,
      awaitingInvitation:
          session.phase == CedarActivityPhase.awaitingInvitation,
      waitingUser: session.phase == CedarActivityPhase.waitingUser,
      hasContinuationCall: session.hasContinuationCall,
      participationActive: session.mode.requiresInvitation ||
          (session.mode.supportsSharedParticipation &&
              session.invitationApproved),
    );
  }

  CedarToyActivityState copyWith({
    String? activeGameId,
    Map<String, CedarGameSession>? sessions,
    List<CedarQueuedSwitch>? queuedSwitches,
    List<CedarCrossGameNotice>? notices,
    CedarGameExecution? execution,
    bool clearExecution = false,
    DateTime? updatedAt,
    int? completedPlayRounds,
    int? candleCompletedAt,
    String? switchAwayFromGameId,
    Map<String,Object?>? sourceSnapshot,
    BrainWorkFence? sourceFence,
  }) =>
      CedarToyActivityState(
        activeGameId: activeGameId ?? this.activeGameId,
        sessions: sessions ?? this.sessions,
        queuedSwitches: queuedSwitches ?? this.queuedSwitches,
        notices: notices ?? this.notices,
        execution: clearExecution ? null : execution ?? this.execution,
        updatedAt: updatedAt ?? this.updatedAt,
        completedPlayRounds: completedPlayRounds ?? this.completedPlayRounds,
        candleCompletedAt: candleCompletedAt ?? this.candleCompletedAt,
        switchAwayFromGameId: switchAwayFromGameId ?? this.switchAwayFromGameId,
        sourceSnapshot:sourceSnapshot??this.sourceSnapshot,
        sourceFence:sourceFence??this.sourceFence,
      );

  Map<String, Object?> toJson() => <String, Object?>{
        'version': 2,
        'completed_play_rounds': completedPlayRounds,
        'candle_completed_at': candleCompletedAt,
        'switch_away_from_game_id': switchAwayFromGameId,
        'active_game_id': activeGameId,
        'sessions': sessions.values.map((item) => item.toJson()).toList(),
        'queued_switches': queuedSwitches.map((item) => item.toJson()).toList(),
        'notices': notices.map((item) => item.toJson()).toList(),
        'execution': execution?.toJson(),
        'updated_at': updatedAt.millisecondsSinceEpoch,
      };

  factory CedarToyActivityState.fromJson(Map<Object?, Object?> json) {
    final sessions = <String, CedarGameSession>{};
    final rawSessions = json['sessions'];
    if (rawSessions is List) {
      for (final raw in rawSessions) {
        if (raw is! Map) continue;
        final session = CedarGameSession.fromJson(
          raw.cast<Object?, Object?>(),
        );
        if (session.gameId.isNotEmpty) sessions[session.gameId] = session;
      }
    }
    final executionRaw = json['execution'];
    return CedarToyActivityState(
      activeGameId: json['active_game_id']?.toString() ?? '',
      sessions: sessions,
      completedPlayRounds:
          ((json['completed_play_rounds'] as num?)?.toInt() ?? 0)
              .clamp(0, 9007199254740991)
              .toInt(),
      candleCompletedAt: (json['candle_completed_at'] as num?)?.toInt() ?? 0,
      switchAwayFromGameId: json['switch_away_from_game_id']?.toString() ?? '',
      queuedSwitches: (json['queued_switches'] as List?)
              ?.whereType<Map>()
              .map((item) => CedarQueuedSwitch.fromJson(item))
              .where((item) => item.id.isNotEmpty && item.targetGameId.isNotEmpty)
              .toList(growable: false) ??
          const <CedarQueuedSwitch>[],
      notices: (json['notices'] as List?)
              ?.whereType<Map>()
              .map((item) => CedarCrossGameNotice.fromJson(item))
              .where((item) => item.id.isNotEmpty)
              .toList(growable: false) ??
          const <CedarCrossGameNotice>[],
      execution: executionRaw is Map
          ? CedarGameExecution.fromJson(executionRaw)
          : null,
      updatedAt: DateTime.fromMillisecondsSinceEpoch(
        (json['updated_at'] as num?)?.toInt() ?? 0,
      ),
    );
  }
}

class CedarToyActivityStore {
  CedarToyActivityStore(this.db,{this.beforeStateCommit});

  static const sessionSettingKey = 'cedar_toy_activity_session_v1';
  static const stateSettingKey = 'cedar_toy_activity_state_v2';
  static const catalogSettingKey = 'cedar_toy_catalog_v1';
  static String guideRevisionKey(String gameId) => 'cedar_guide_revision_$gameId';
  static const catalogUpdatedAtKey = 'cedar_toy_catalog_updated_at_v1';
  static const playProtocolSettingKey = 'cedar_toy_play_protocol_v2';
  static const _protocolOrigin = 'cedar_toy_play_protocol_origin_v1';
  static const _protocolUpdated = 'cedar_toy_play_protocol_updated_at_v1';
  static const _protocolAttempt = 'cedar_toy_play_protocol_attempt_at_v1';
  static const realtimeDiagnosticsSettingKey =
      'cedar_toy_realtime_diagnostics_v1';
  static const viewingPaceSettingKey = 'cedar_toy_viewing_pace_v1';
  static const pendingDirectSharesSettingKey =
      'cedar_toy_pending_direct_shares_v1';
  static const executionFenceSettingKey =
      'cedar_toy_execution_fence_v1';
  static const switchPausedGameSettingKey =
      'cedar_toy_switch_paused_game_v1';
  static const controlRevisionKey = 'cedar_toy_control_revision_v1';
  static const userControlRevisionKey = 'cedar_toy_user_control_revision_v1';
  static const maxGuidePromptChars = 120000;
  static const maxStoredTextChars = 1024 * 1024;
  static const maxEventSummaryChars = 6000;
  static const maxEvents = 24;
  static const maxSessions = 8;
  static const maxAutonomousSessions = 2 * maxSessions;
  static const maxNotices = 24;
  static const continuationGap = Duration(minutes: 2);
  static const realtimeContinuationGap = Duration(seconds: 1);

  final AppDatabase db;
  final Future<void> Function()? beforeStateCommit;
  static const Uuid _uuid = Uuid();

  Future<CedarViewingPace> currentViewingPace({DateTime? now}) async {
    return CedarViewingPace.fromKey(
      await db.getSetting(viewingPaceSettingKey),
    );
  }

  Future<void> setViewingPace(CedarViewingPace pace) =>
      db.setSetting(viewingPaceSettingKey, pace.key);

  Future<void> queueDirectShare(String thoughtId) async {
    final clean = thoughtId.trim();
    if (clean.isEmpty) return;
    final queue = await pendingDirectShares();
    if (!queue.contains(clean)) queue.add(clean);
    final bounded = queue.length <= 8 ? queue : queue.sublist(queue.length - 8);
    await db.setSetting(pendingDirectSharesSettingKey, jsonEncode(bounded));
  }

  Future<List<String>> pendingDirectShares() async {
    final raw = await db.getSetting(pendingDirectSharesSettingKey) ?? '';
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded
            .map((item) => item.toString().trim())
            .where((item) => item.isNotEmpty)
            .toList(growable: true);
      }
    } catch (_) {}
    return <String>[];
  }

  Future<void> removeDirectShare(String thoughtId) async {
    final queue = await pendingDirectShares();
    queue.removeWhere((item) => item == thoughtId);
    await db.setSetting(pendingDirectSharesSettingKey, jsonEncode(queue));
  }

  /// Clears a terminal handoff only after the corresponding visible reply was
  /// durably committed. The key fence makes retries and process recovery
  /// idempotent without losing a newer terminal event.
  static CedarDeliveryClaim terminalClaim(CedarGameSession session) => CedarDeliveryClaim(
    kind: CedarDeliveryKind.terminal, gameId: session.gameId, sessionId: session.id,
    terminalKey: session.pendingTerminalKey, summary: session.pendingTerminalSummary);

  Future<bool> markTerminalDelivered({
    required String gameId,
    required String terminalKey,
    String sessionId = '',
    CedarDeliveryReceipt? receipt,
  }) async {
    if (gameId.trim().isEmpty || terminalKey.trim().isEmpty) return false;
    final fence = await db.captureBrainWorkFence();
    if (fence == null) return false;
    final handle = await db.database;
    return handle.transaction((txn) async {
      if (!await fence.matches(txn)) return false;
      final state = await readStateInTransaction(txn);
      final session = state.sessions[gameId];
      if (session == null || session.pendingTerminalKey != terminalKey ||
          (sessionId.isNotEmpty && session.id != sessionId)) return false;
      final claim = terminalClaim(session);
      final proof = receipt ?? await TurnExecutionStore.readDeliveryInTransaction(txn, claim);
      if (proof == null || proof.claim.resultHash != claim.resultHash ||
          !await TurnExecutionStore.deliveryMatchesInTransaction(txn, proof)) return false;
      return clearTerminalInTransaction(txn, gameId: gameId, sessionId: session.id,
          terminalKey: terminalKey);
    });
  }

  Future<CedarToyActivityState> loadState() async {
    final origin=await db.captureBrainWorkFence(settingKeys:[userControlRevisionKey,executionFenceSettingKey,
      'cedar_toy_enabled','cedar_toy_autonomy_enabled']);
    final handle=await db.database;
    final snapshot=await handle.transaction((txn)async=>(raw:await BrainWorkFence.value(txn,stateSettingKey),
      legacy:await BrainWorkFence.value(txn,sessionSettingKey),
      fence:origin!=null && await origin.matches(txn)?origin:null));
    final raw = snapshot.raw;
    if (raw.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          var state = CedarToyActivityState.fromJson(decoded);
          state=state.copyWith(sourceSnapshot:state.toJson(),sourceFence:snapshot.fence);
          final guideRepaired = _repairPlayerGuides(state);
          if (guideRepaired != null) {
            state = guideRepaired;
            await _saveState(state);
          }
          final repaired = _repairRealtimeState(state);
          if (repaired != null) {
            state = repaired;
            await _saveState(state);
          }
          final titleRepaired = _repairCatalogTitles(
            state,
            (await db.getSetting(catalogSettingKey) ?? '').trim(),
          );
          if (titleRepaired != null) {
            state = titleRepaired;
            await _saveState(state);
          }
          final execution = state.execution;
          final executionLeaseHeld = execution != null &&
              await db.isLocalLeaseHeld('cedar_toy_action_lease_until');
          if (execution != null &&
              (execution.id.isEmpty ||
                  (await db.getSetting(executionFenceSettingKey)) !=
                      execution.id ||
                  (!executionLeaseHeld &&
                      DateTime.now().difference(execution.startedAt) >
                          const Duration(minutes: 2)))) {
            state = state.copyWith(clearExecution: true);
            if(await _saveState(state,extra:{executionFenceSettingKey:'cancel-stale-${_uuid.v4()}'}))return loadState();
          }
          return state;
        }
      } catch (_) {}
    }
    final legacy = await _loadLegacy(snapshot:snapshot.legacy);
    final now = DateTime.now();
    final sessions = <String, CedarGameSession>{};
    if (legacy != null) {
      sessions[legacy.gameId] = legacy.companionCanContinue &&
              legacy.nextActionAt == null
          ? legacy.copyWith(nextActionAt: now)
          : legacy;
    }
    var state = CedarToyActivityState(
      activeGameId: legacy?.gameId ?? '',
      sessions: sessions,
      updatedAt: now,
      sourceFence:snapshot.fence,
    );
    final original=CedarToyActivityState(activeGameId:legacy?.gameId??'',
      sessions:{if(legacy!=null)legacy.gameId:legacy},updatedAt:now);
    state=state.copyWith(sourceSnapshot:original.toJson());
    if (legacy != null) state = _withExtractedNotices(state, legacy);
    await _saveState(state);
    return state;
  }

  Future<CedarGameSession?> _loadLegacy({String? snapshot}) async {
    final raw = snapshot??await db.getSetting(sessionSettingKey) ?? '';
    if (raw.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final session = CedarGameSession.fromJson(decoded);
      return session.id.isEmpty || session.gameId.isEmpty ? null : session;
    } catch (_) {
      return null;
    }
  }

  Future<CedarGameSession?> load() async => (await loadState()).activeSession;

  Future<CedarGameSession?> loadSession(String gameId) async =>
      (await loadState()).sessions[gameId];

  /// Transactional mutations read the latest state without running loadState's
  /// asynchronous repairs, migrations or execution recovery outside that txn.
  static Future<CedarToyActivityState> readStateInTransaction(
    DatabaseExecutor txn,
  ) async {
    final raw = await BrainWorkFence.value(txn, stateSettingKey);
    if (raw.isNotEmpty) {
      try {
        final value = jsonDecode(raw);
        if (value is Map) return CedarToyActivityState.fromJson(value);
      } catch (_) {}
    }
    CedarGameSession? legacy;
    try {
      final value = jsonDecode(await BrainWorkFence.value(txn, sessionSettingKey));
      if (value is Map) {
        final candidate = CedarGameSession.fromJson(value);
        if (candidate.id.isNotEmpty && candidate.gameId.isNotEmpty) legacy = candidate;
      }
    } catch (_) {}
    return CedarToyActivityState(
      activeGameId: legacy?.gameId ?? '',
      sessions: {if (legacy != null) legacy.gameId: legacy},
      updatedAt: DateTime.now(),
    );
  }

  static Future<void> writeSettingsInTransaction(
    DatabaseExecutor txn,
    Map<String, String> values,
  ) async {
    for (final entry in values.entries) {
      await txn.insert('settings', {'key': entry.key, 'value': entry.value},
          conflictAlgorithm: ConflictAlgorithm.replace);
      if(entry.key==CedarMediaSchema.stateKey)await CedarMediaSchema.prune(txn,entry.value);
    }
  }

  static Future<bool> clearTerminalInTransaction(
    DatabaseExecutor txn, {
    required String gameId,
    required String sessionId,
    required String terminalKey,
  }) async {
    final state = await readStateInTransaction(txn);
    final session = state.sessions[gameId];
    if (session == null || session.id != sessionId ||
        terminalKey.isEmpty || session.pendingTerminalKey != terminalKey) return false;
    final now = DateTime.now();
    await writeSettingsInTransaction(txn, stateSettingValues(state.copyWith(
      sessions: Map<String, CedarGameSession>.from(state.sessions)
        ..[gameId] = session.copyWith(clearPendingTerminal: true, updatedAt: now),
      updatedAt: now,
    )));
    return true;
  }

  Future<bool> hasContinuableSession() async =>
      (await load())?.continuable ?? false;

  Future<Duration?> nextContinuationDelay(DateTime now) async {
    final state = await loadState();
    if (state.queuedSwitches.isNotEmpty) return Duration.zero;
    final session = state.activeSession;
    if (session == null || !session.needsContinuation) return null;
    final due = session.nextActionAt ?? now;
    return due.isAfter(now) ? due.difference(now) : Duration.zero;
  }

  Future<void> saveCatalog(
    String catalog, {
    String executionId = '',
    DateTime? now,
  }) async {
    final clean = catalog.trim();
    if (clean.isEmpty || clean.length > maxStoredTextChars) return;
    final catalogSaved = executionId.isEmpty
        ? await db.setSettingsAtomically(<String, String>{
            catalogSettingKey: clean,
            catalogUpdatedAtKey: (now ?? DateTime.now()).millisecondsSinceEpoch.toString(),
          })
        : await db.setSettingsAtomically(
            <String, String>{catalogSettingKey: clean,
              catalogUpdatedAtKey: (now ?? DateTime.now()).millisecondsSinceEpoch.toString()},
            guardKey: executionFenceSettingKey,
            expectedGuardValue: executionId,
          );
    if (!catalogSaved) {
      throw const CedarExecutionPreemptedException('catalog_fenced');
    }
    final state = await loadState();
    var changed = false;
    final sessions = Map<String, CedarGameSession>.from(state.sessions);
    for (final entry in state.sessions.entries) {
      final title = CedarCatalogParser.titleFor(clean, entry.key);
      if (title.isEmpty || entry.value.gameTitle == title) continue;
      sessions[entry.key] = entry.value.copyWith(gameTitle: title);
      changed = true;
    }
    if (changed) {
      final saved = await _saveState(state.copyWith(
        sessions: sessions,
        updatedAt: DateTime.now(),
      ), executionId: executionId);
      if (!saved && executionId.isNotEmpty) {
        throw const CedarExecutionPreemptedException('catalog_fenced');
      }
    }
  }

  static final _playerOrigin = Uri.parse(CedarToyClient.baseUrl).origin;

  static Map<String, String> _protocolSettings(String clean, String origin, DateTime now) => {
    playProtocolSettingKey: clean,
    _protocolOrigin: origin,
    _protocolUpdated: now.millisecondsSinceEpoch.toString(),
    _protocolAttempt: '',
  };

  Future<void> savePlayProtocol(String protocol) async {
    final clean = CedarToyClient.playerSafeGuide(protocol).trim();
    if (clean.isEmpty || clean.length > 60 * 1024) return;
    final fence = await db.captureBrainWorkFence();
    if (fence != null) {
      await db.setSettingsAtomically(_protocolSettings(clean, _playerOrigin, DateTime.now()),
          workFence: fence);
    }
  }

  Future<String> loadPlayProtocol() async {
    final handle = await db.database;
    // A play step needs just one indexed read. Avoid a write transaction.
    final rows = await handle.rawQuery('''
      SELECT value FROM settings WHERE key = ? AND length(value) <= ?
        AND NOT EXISTS (SELECT 1 FROM settings WHERE key = ? AND value <> ?)
    ''', [playProtocolSettingKey, 60 * 1024, _protocolOrigin, _playerOrigin]);
    return rows.isEmpty ? '' : (rows.first['value'] as String? ?? '').trim();
  }

  /// Discovery only. No additional calls on play, guide, continuation or retry.
  /// The endpoint path contains the player token. Only persist the public origin.
  Future<String> refreshPlayProtocolIfDue(CedarToyClient client, {
    required DateTime now,
    required BrainWorkFence sourceFence,
    GenerationCancellationToken? cancellationToken,
    GenerationAttemptFence? attemptFence,
    String executionId = '',
  }) async {
    cancellationToken?.throwIfCancelled();
    final fence = await db.extendBrainWorkFence(sourceFence, settingKeys: [
      'cedar_toy_enabled', playProtocolSettingKey, _protocolOrigin, _protocolUpdated,
      _protocolAttempt, if (executionId.isNotEmpty) executionFenceSettingKey,
    ]);
    if (fence == null) return '';
    final settings = fence.expectedSettings;
    if (settings['cedar_toy_enabled'] == '0' ||
        executionId.isNotEmpty && settings[executionFenceSettingKey] != executionId) return '';
    final origin = client.transport.endpoint.origin;
    final oldOrigin = settings[_protocolOrigin]!;
    final sameServer = oldOrigin.isEmpty ? origin == _playerOrigin : origin == oldOrigin;
    final cached = sameServer ? settings[playProtocolSettingKey]!.trim() : '';
    final stamp = now.millisecondsSinceEpoch;
    final updated = int.tryParse(settings[_protocolUpdated]!) ?? 0;
    if (cached.isNotEmpty && updated > 0 && updated <= stamp) {
      final last = DateTime.fromMillisecondsSinceEpoch(updated, isUtc: now.isUtc);
      if (last.year == now.year && last.month == now.month && last.day == now.day) return cached;
    }
    final attempted = int.tryParse(settings[_protocolAttempt]!) ?? 0;
    if (sameServer && attempted > 0 && attempted <= stamp &&
        stamp - attempted < const Duration(hours: 1).inMilliseconds) return cached;

    // A slow tools/list must not consume the normal game wait budget.
    final request = GenerationCancellationToken();
    cancellationToken?.whenCancelled.then((_) => request.cancel());
    var fresh = '';
    try {
      final response = await client.getPlayerPlayProtocol(cancellationToken: request)
          .timeout(const Duration(seconds: 4), onTimeout: () {
        request.cancel();
        return '';
      });
      if (response.isNotEmpty && response.length <= 60 * 1024) {
        final safe = CedarToyClient.playerSafeGuide(response).trim();
        final tool = jsonDecode(safe);
        final schema = tool is Map && tool['name'] == 'play' ? tool['input_schema'] : null;
        if (safe.length <= 60 * 1024 && schema is Map && schema.isNotEmpty &&
            (!schema.containsKey('type') || schema['type'] == 'object') &&
            (!schema.containsKey('properties') || schema['properties'] is Map) &&
            (!schema.containsKey('required') || schema['required'] is List)) {
          fresh = safe;
        }
      }
    } on GenerationCancelledByUserException {
      rethrow;
    } on GenerationSuspendedByRuntimeGateException {
      rethrow;
    } catch (_) {
      // A missing tool, malformed schema or older endpoint cannot erase a known signature.
    }
    cancellationToken?.throwIfCancelled();
    final handle = await db.database;
    return handle.transaction((txn) async {
      if (!await fence.matches(txn) ||
          attemptFence != null && !await attemptFence.matches(txn)) return '';
      cancellationToken?.throwIfCancelled();
      // Replace the whole signature so fields removed upstream cease to be
      // required. The current game's own explicit requirements still apply.
      if (fresh.isNotEmpty) {
        await writeSettingsInTransaction(txn, _protocolSettings(fresh, origin, now));
      } else if (sameServer) {
        await writeSettingsInTransaction(txn, {_protocolAttempt: stamp.toString()});
      }
      return fresh.isEmpty ? cached : fresh;
    });
  }

  Future<String> loadCatalog() async =>
      (await db.getSetting(catalogSettingKey) ?? '').trim();

  Future<CedarGameSession> recordGuide({
    required String gameId,
    required String guide,
    String gameTitle = '',
    String executionId = '',
    BrainWorkFence? workFence,
    GenerationAttemptFence? attemptFence,
  }) async {
    final clean = guide.trim();
    final complete = clean.isNotEmpty && clean.length <= maxGuidePromptChars;
    final now = DateTime.now();
    var state = await loadState();
    final previousActiveGameId = state.activeGameId;
    final existing = state.sessions[gameId];
    final preference = await db.getSetting('cedar_play_mode_$gameId') ?? 'auto';
    final catalogTitle = CedarCatalogParser.titleFor(
      await loadCatalog(),
      gameId,
    );
    final changed = existing != null && existing.guide != clean && complete;
    final event = CedarGameEvent(
      id: 'guide-${now.microsecondsSinceEpoch}',
      kind: complete ? 'guide' : 'guide_too_long',
      action: changed ? 'guide_changed' : '',
      summary: complete
          ? '已取得完整真实指南，可以按指南盲玩。'
          : '当前玩家指南为空或超出完整判断容量，需要重新取得可用指南。',
      createdAt: now,
    );
    final resolvedTitle = catalogTitle.isNotEmpty
        ? catalogTitle
        : gameTitle.trim().isNotEmpty
            ? gameTitle.trim()
            : existing?.gameTitle ?? '';
    // Refreshing a guide is metadata, not a new game transition. Preserve an
    // existing room's actor, next_call, messages, aliases and pause state; the
    // previous implementation silently reset all of them to guideReady.
    final session = existing == null
        ? CedarGameSession(
            id: 'cedar-${now.microsecondsSinceEpoch}',
            gameId: gameId,
            gameTitle: resolvedTitle,
            guide: clean.length <= maxStoredTextChars ? clean : '',
            guideComplete: complete,
            guideCheckedAt: now,
            mode: CedarPuzzleState.effective(gameId, preference, complete ? CedarPuzzleState.declaredMode(clean) : CedarParticipationMode.unknown),
            puzzle: CedarPuzzleState(preference: preference),
            phase: complete
                ? CedarActivityPhase.guideReady
                : CedarActivityPhase.failed,
            updatedAt: now,
            nextActionAt: complete ? now : null,
            events: _append(const <CedarGameEvent>[], event),
          )
        : existing.copyWith(
            gameTitle: resolvedTitle,
            guide: complete ? clean : existing.guide,
            guideComplete: complete,
            guideCheckedAt: now,
            receiptNotes: changed ? const <String, CedarReceiptNote>{} : null,
            useRevisedGuide: changed || existing.useRevisedGuide,
            continuationWaitScope: changed && existing.hasContinuationCall &&
                existing.continuationWaitScope != 'write_reconcile_once'
                ? CedarGameSession.revisedContinuationScope : null,
            mode: changed ? CedarPuzzleState.effective(gameId, existing.puzzle.preference,
                CedarPuzzleState.declaredMode(clean), revised: true) : existing.mode,
            phase: existing.phase == CedarActivityPhase.completed ||
                    existing.phase == CedarActivityPhase.failed
                ? (complete
                    ? CedarActivityPhase.guideReady
                    : CedarActivityPhase.failed)
                : existing.phase,
            updatedAt: now,
            events: _append(existing.events, event),
            nextActionAt: !complete ? now.add(const Duration(minutes: 30)) : existing.phase == CedarActivityPhase.completed ||
                    existing.phase == CedarActivityPhase.failed
                ? (complete ? now : null)
                : existing.nextActionAt,
            clearNextActionAt:
                !complete && (existing.phase == CedarActivityPhase.completed ||
                    existing.phase == CedarActivityPhase.failed),
          );
    final sessions = Map<String, CedarGameSession>.from(state.sessions)
      ..[gameId] = session;
    state = state.copyWith(
      activeGameId: gameId,
      sessions: sessions,
      queuedSwitches: state.queuedSwitches
          .where((item) => item.targetGameId != gameId)
          .toList(growable: false),
      clearExecution: true,
      updatedAt: now,
    );
    final saved = await _saveState(state, executionId: executionId,workFence:workFence,attemptFence:attemptFence,requireIdle:executionId.isEmpty, extra: {
      if (existing == null || changed || existing.guideComplete != complete) guideRevisionKey(gameId): _uuid.v4(),
      if (previousActiveGameId != gameId || existing?.phase == CedarActivityPhase.completed ||
          existing?.phase == CedarActivityPhase.failed) controlRevisionKey: _uuid.v4(),
    });
    if (!saved) {
      throw const CedarExecutionPreemptedException('guide_fenced');
    }
    return session;
  }

  Future<bool> discardPuzzleContinuation(CedarGameSession shown, String executionId, DateTime now) async {
    final state = await loadState();
    final session = state.activeSession;
    if (session == null || session.id != shown.id || state.execution?.id != executionId ||
        session.continuationAction != shown.continuationAction ||
        session.continuationParamsJson != shown.continuationParamsJson) return false;
    final human = const {'user', 'shared'}.contains(session.puzzle.serverTurn) ||
        session.puzzle.questionId.isNotEmpty;
    final remote = session.puzzle.serverTurn == 'wait';
    final next = session.copyWith(clearContinuation: true,
      nextActor: human ? (session.puzzle.serverTurn == 'shared' ? 'shared' : 'user') : remote ? 'wait' : 'companion',
      phase: human ? CedarActivityPhase.waitingUser : remote ? CedarActivityPhase.waitingRemote : CedarActivityPhase.active,
      waitingReason: human ? '等待你参与下一步' : remote ? '正在核对游戏回合' : '继续调查其他线索',
      clearNextActionAt: human, nextActionAt: human ? null : now.add(const Duration(minutes: 2)),
      updatedAt: now);
    return _saveState(state.copyWith(sessions: {...state.sessions, session.gameId: next},
        updatedAt: now), executionId: executionId);
  }

  Future<CedarQueuedSwitch> queueSwitch({
    required String targetGameId,
    String reason = '',
    BrainWorkFence? workFence,
    GenerationAttemptFence? attemptFence,
  }) async {
    final fence = workFence??await db.captureBrainWorkFence();
    if (fence == null) throw const CedarExecutionPreemptedException('switch_fenced');
    final handle = await db.database;
    return handle.transaction((txn) async {
      if (!await fence.matches(txn) || attemptFence!=null && !await attemptFence.matches(txn)) throw const CedarExecutionPreemptedException('switch_fenced');
      final state = await readStateInTransaction(txn);
      final existing = state.queuedSwitches.where((item) => item.targetGameId == targetGameId);
      if (existing.isNotEmpty) return existing.first;
      final now = DateTime.now();
      final item = CedarQueuedSwitch(id: 'switch-${now.microsecondsSinceEpoch}',
        targetGameId: targetGameId, sourceGameId: state.activeGameId,
        reason: _bounded(reason.trim(), 500), createdAt: now);
      final queued = <CedarQueuedSwitch>[...state.queuedSwitches, item];
      await writeSettingsInTransaction(txn, {
        ...stateSettingValues(state.copyWith(
          queuedSwitches: (queued.length <= 8 ? queued : queued.sublist(queued.length - 8)).toList(growable: false),
          updatedAt: now)),
        controlRevisionKey: _uuid.v4(),
      });
      return item;
    });
  }

  Future<String> beginExecution({
    required String gameId,
    required String action,
    BrainWorkFence? workFence,
    GenerationAttemptFence? attemptFence,
  }) async {
    final state = await loadState();
    final now = DateTime.now();
    final executionId = _uuid.v4();
    final next = state.copyWith(
      execution: CedarGameExecution(
        id: executionId,
        gameId: gameId,
        action: action,
        startedAt: now,
      ),
      updatedAt: now,
    );
    final committed=await _saveState(next,workFence:workFence,attemptFence:attemptFence,
      extra:{executionFenceSettingKey:executionId});
    if(!committed)throw const CedarExecutionPreemptedException('selection_changed');
    return executionId;
  }

  Future<void> finishExecution({required String executionId}) async {
    final state = await loadState();
    if (state.execution?.id != executionId) return;
    await _saveState(state.copyWith(
      clearExecution: true,
      updatedAt: DateTime.now(),
    ), executionId: executionId);
  }

  Future<void> updateExecutionAction({
    required String executionId,
    required String action,
  }) async {
    final state = await loadState();
    final execution = state.execution;
    if (execution == null || execution.id != executionId) {
      throw const CedarExecutionPreemptedException('execution_fenced');
    }
    final saved = await _saveState(
      state.copyWith(
        execution: CedarGameExecution(
          id: execution.id,
          gameId: execution.gameId,
          action: action,
          startedAt: execution.startedAt,
        ),
        updatedAt: DateTime.now(),
      ),
      executionId: executionId,
    );
    if (!saved) {
      throw const CedarExecutionPreemptedException('execution_fenced');
    }
  }

  Future<bool> isExecutionCurrent(String executionId) async {
    return executionId.isNotEmpty &&
        (await db.getSetting(executionFenceSettingKey)) == executionId;
  }

  Future<void> cancelExecution({String reason = 'cancelled'}) async {
    final state = await loadState();
    final now = DateTime.now();
    await _saveState(state.copyWith(clearExecution:true,updatedAt:now),
      extra:{executionFenceSettingKey:'cancel-$reason-${_uuid.v4()}'});
  }

  Future<void> deferContinuation({
    required String gameId,
    Duration delay = const Duration(seconds: 15),
    String executionId = '',
    DateTime? now,
    bool commandCheckFailed = false,
  }) async {
    final state = await loadState();
    final session = state.sessions[gameId];
    if (session == null || !session.needsContinuation) return;
    final instant = now ?? DateTime.now();
    final saved = await _saveState(state.copyWith(
      sessions: Map<String, CedarGameSession>.from(state.sessions)
        ..[gameId] = session.copyWith(
          nextActionAt: instant.add(delay),
          events: commandCheckFailed ? _append(session.events, CedarGameEvent(
            id: 'guide-check-${instant.microsecondsSinceEpoch}',
            kind: 'guide_check_failed',
            summary: '指令未识别，重查指南暂未成功，保留原局面。',
            createdAt: instant,
          )) : null,
          updatedAt: instant,
        ),
      clearExecution: true,
      updatedAt: instant,
    ), executionId: executionId);
    if (!saved && executionId.isNotEmpty) {
      throw const CedarExecutionPreemptedException('defer_fenced');
    }
  }

  static const uncertainWritePrefix = 'cedar_unresolved_write_v1:';

  Future<Map<String,dynamic>?> unresolvedWrite(String gameId) async {
    final raw = await db.getSetting('$uncertainWritePrefix$gameId') ?? '';
    return _decodeUnresolvedWrite(raw);
  }

  static Map<String, dynamic>? _decodeUnresolvedWrite(String raw) {
    if (raw.isEmpty) return null;
    try {
      final value=jsonDecode(raw);
      if(value is Map)return Map<String,dynamic>.from(value);
    } catch (_) { /* An unreadable marker is still a blocker, never permission. */ }
    return const {'state':'invalid'};
  }

  static bool _matchesWrite(Map pending, Map<String, Object?> params) =>
      pending['params'] is Map && pending['state'] != 'invalid' &&
      CedarStateSnapshotPolicy.matchesTarget(pending['params'] as Map, params);

  static bool _validSnapshot(String gameId, Map pending, String action,
      Map<String, Object?> params, McpToolOutcome outcome) =>
      CedarPlatformActionPolicy.isStateQuery(action, params) && _matchesWrite(pending, params) &&
      CedarStateSnapshotPolicy.accepts(outcome, {...params, 'game_id': gameId});

  /// Rebuild the missing read-only continuation after restart/restore. A local
  /// Stop is deliberately not resumed here; only an active authorized session
  /// enters this path. The original mutation is never resent.
  Future<bool> recoverUnresolvedWrite({required String gameId,
      required String executionId, required DateTime now}) async {
    final pending=await unresolvedWrite(gameId);
    if(pending==null)return true;
    await markWriteOutcomeUncertain(gameId:gameId,
      action:pending['action']?.toString() ?? 'unknown_write',
      params:pending['params'] is Map ? Map<String,Object?>.from(pending['params'] as Map) : const {},
      executionId:executionId,now:now);
    final current=await loadSession(gameId);
    return current?.continuationWaitScope=='write_reconcile_once';
  }

  Future<bool> recordReconciliationAttempt(String gameId,String executionId,{String taskId=''}) async {
    final key='$uncertainWritePrefix$gameId';
    final raw=await db.getSetting(key) ?? '';
    if(raw.isEmpty)return false;
    final pending=await unresolvedWrite(gameId);
    if(pending==null || pending['state']=='invalid')return false;
    final previous=(pending['query_task_id']?.toString() ?? '')==taskId
        ? (pending['query_attempts'] as num?)?.toInt() ?? 0 : 0;
    return db.setSettingsAtomically({key:jsonEncode({...pending,
      'query_task_id':taskId,'query_attempts':previous+1})},
      guardKey:executionFenceSettingKey,expectedGuardValue:executionId,
      expectedSettings:{key:raw});
  }
  Future<bool> admitRemoteDispatch({required String gameId, required String action,
    required Map<String, Object?> params, required String executionId,
    BrainWorkFence? planningFence, GenerationAttemptFence? attemptFence, String turnId = '',
    String claimKey='',String claimValue=''}) async {
    final handle = await db.database;
    return handle.transaction((txn) async {
      if (planningFence!=null&&!await planningFence.matches(txn)) return false;
      if (attemptFence!=null&&!await attemptFence.matches(txn)) return false;
      if (await BrainWorkFence.value(txn, executionFenceSettingKey) != executionId) return false;
      final key = '$uncertainWritePrefix$gameId';
      final pending = _decodeUnresolvedWrite(await BrainWorkFence.value(txn, key));
      if (CedarPlatformActionPolicy.isReadOnlyCall(action, params)) {
        // Room discovery can feed a state query. Only that state query can
        // replace the session snapshot or release the outstanding write.
        return pending == null || ((action == 'rooms' ||
            CedarPlatformActionPolicy.isStateQuery(action, params)) && _matchesWrite(pending, params));
      }
      if (pending != null) return false;
      if(claimKey.isNotEmpty && (claimValue.isEmpty || await BrainWorkFence.value(txn,claimKey)==claimValue))return false;
      await txn.insert('settings', {'key': key, 'value': jsonEncode({'schema': 1,
        'execution_id': executionId, 'turn_id': turnId, 'action': action, 'params': params, 'state': 'dispatching'})});
      if(claimKey.isNotEmpty)await txn.insert('settings',{'key':claimKey,'value':claimValue},conflictAlgorithm:ConflictAlgorithm.replace);
      return true;
    });
  }
  Future<void> resolveRemoteDispatch({required String gameId, required String executionId,
    required String action, required bool authoritative, Map<String, Object?> params = const {},
    McpToolOutcome? outcome}) async {
    if (!authoritative || outcome == null) return;
    final handle = await db.database;
    await handle.transaction((txn) async {
      // A late query cannot release another execution's outstanding write.
      if (await BrainWorkFence.value(txn, executionFenceSettingKey) != executionId) return;
      final key = '$uncertainWritePrefix$gameId';
      final raw = await BrainWorkFence.value(txn, key);
      final data = _decodeUnresolvedWrite(raw);
      if (data == null || data['state'] == 'invalid') return;
      final oldParams = data['params'] is Map ? data['params'] as Map : const {};
      // A successful snapshot establishes the current state for a fresh plan;
      // it never converts the original turn's unknown receipt into success.
      // A rooms list alone cannot release a write: read that room's state first.
      final sameStateQuery = _validSnapshot(gameId, data, action, params, outcome);
      final ownResponse = data['execution_id'] == executionId &&
          data['action'] == action && _matchesWrite(data, params) &&
          !CedarPlatformActionPolicy.isReadOnlyCall(action, params);
      if (sameStateQuery) {
        await TurnExecutionStore.reconcileRemoteInTransaction(txn,
          turnId:data['turn_id']?.toString() ?? '',
          payload: {'game': gameId, 'action': data['action'], 'params': oldParams},
          snapshot: CedarToyClient.redactSecrets(outcome.text));
      }
      if (ownResponse || sameStateQuery) {
        await txn.delete('settings', where: 'key = ? AND value = ?', whereArgs: [key, raw]);
      }
    });
  }

  Future<void> markWriteOutcomeUncertain({
    required String gameId,
    required String action,
    Map<String, Object?> params = const <String, Object?>{},
    String executionId = '',
    DateTime? now,
  }) async {
    if (CedarPlatformActionPolicy.isReadOnlyCall(action, params)) return;
    final state = await loadState();
    final session = state.sessions[gameId];
    if (session == null) return;
    now ??= DateTime.now();
    McpContinuationCall? reconciliation;
    if (gameId == 'duel') {
      final roomId = params['room_id']?.toString().trim() ?? '';
      reconciliation = roomId.isEmpty
          ? const McpContinuationCall(
              game: 'duel',
              action: 'rooms',
              params: <String, Object?>{},
              waitScope: 'write_reconcile_once',
            )
          : McpContinuationCall(
              game: 'duel',
              action: 'state',
              params: <String, Object?>{
                'room_id': roomId,
                'full_state': true,
                'wait': false,
              },
              waitScope: 'write_reconcile_once',
            );
    } else if (session.hasContinuationCall) {
      final saved = _savedContinuation(session);
      if (saved != null) {
        final safeParams = Map<String, Object?>.from(saved.params)..remove('message');
        final sameTarget = CedarStateSnapshotPolicy.matchesTarget(params, safeParams);
        if (sameTarget && (CedarPlatformActionPolicy.isStateQuery(saved.action, safeParams) ||
            (saved.action == 'rooms' && CedarPlatformActionPolicy.isReadOnlyCall(saved.action, safeParams)))) reconciliation = McpContinuationCall(game: gameId,
            action: saved.action, params: safeParams, waitScope: 'write_reconcile_once');
      }
    }
    if (reconciliation == null) {
      for (final query in const ['state', 'status', 'look']) {
        if (!RegExp('(?<![A-Za-z0-9_])$query(?![A-Za-z0-9_])').hasMatch(session.guide)) continue;
        // A documented top-level action wins over cmd verbs in the same guide.
        final explicitAction = RegExp("action\\s*[:=]\\s*[\"'`]?${RegExp.escape(query)}(?![A-Za-z0-9_])",
          caseSensitive:false).hasMatch(session.guide);
        final viaCmd = !explicitAction && action == 'cmd' && session.guide.contains('command');
        final queryParams = <String, Object?>{
          if (viaCmd) 'command': query,
          for (final name in CedarStateSnapshotPolicy.targetKeys)
            if (params.containsKey(name)) name: params[name],
        };
        final missing = CedarExecutableCallPolicy.missingExplicitRequiredFields(
          action: viaCmd ? 'cmd' : query, params: queryParams, guide: session.guide,
          playProtocol: await loadPlayProtocol());
        if (missing.isEmpty) {
          reconciliation = McpContinuationCall(game: gameId, action: viaCmd ? 'cmd' : query,
            params: queryParams, waitScope: 'write_reconcile_once');
          break;
        }
      }
    }
    final canSynchronize = reconciliation != null;
    final event = CedarGameEvent(
      id: 'sync-${now.microsecondsSinceEpoch}',
      kind: 'write_outcome_uncertain',
      summary: canSynchronize
          ? '本机未收到这次操作的完整回包，先按 Cedar 已给的查询指令同步真实远端状态，不盲目重放。'
          : '本机未收到这次操作的完整回包，暂停自动写入，等待可靠的远端状态。',
      createdAt: now,
      action: action,
    );
    final next = session.copyWith(
      // Preserve the uncertain message in the write receipt, not the retry queue.
      clearPendingRoomMessage: params['message']?.toString().trim().isNotEmpty == true,
      phase: canSynchronize
          ? CedarActivityPhase.waitingRemote
          : CedarActivityPhase.paused,
      nextActor: canSynchronize ? 'wait' : session.nextActor,
      waitingReason: canSynchronize
          ? '正在从 Cedar 同步已提交动作的真实结果'
          : '等待重新读取真实状态',
      nextActionAt: now.add(
        canSynchronize
            ? realtimeContinuationGap
            : const Duration(seconds: 15),
      ),
      updatedAt: now,
      continuationAction: reconciliation?.action,
      continuationParamsJson:
          reconciliation == null ? null : jsonEncode(reconciliation.params),
      continuationWaitScope: reconciliation?.waitScope,
      pauseSource: canSynchronize ? '' : 'write_outcome_uncertain',
      clearContinuation: reconciliation == null,
      events: _append(session.events, event),
    );
    final saved = await _saveState(state.copyWith(
      sessions: Map<String, CedarGameSession>.from(state.sessions)
        ..[gameId] = next,
      clearExecution: true,
      updatedAt: now,
    ), executionId: executionId);
    if (!saved && executionId.isNotEmpty) {
      throw const CedarExecutionPreemptedException('uncertain_fenced');
    }
  }

  Future<CedarGameSession> markInvitationRequired({
    required String gameId,
    required CedarParticipationMode mode,
    String reason = '',
    String executionId = '',
    BrainWorkFence? workFence,
    GenerationAttemptFence? attemptFence,
  }) async {
    var state = await loadState();
    final existing = state.sessions[gameId];
    if (existing == null) throw StateError('cedar_session_missing');
    final now = DateTime.now();
    final event = CedarGameEvent(
      id: 'invite-${now.microsecondsSinceEpoch}',
      kind: 'invitation',
      summary: reason.trim().isEmpty
          ? '这个游戏需要先邀请你一起玩。'
          : _bounded(reason, maxEventSummaryChars),
      createdAt: now,
      notable: true,
    );
    final next = existing.copyWith(
      mode: mode,
      phase: CedarActivityPhase.awaitingInvitation,
      nextActor: 'user',
      waitingReason: '等待你接受共玩邀请',
      updatedAt: now,
      clearNextActionAt: true,
      events: _append(existing.events, event),
    );
    state = state.copyWith(
      activeGameId: gameId,
      sessions: Map<String, CedarGameSession>.from(state.sessions)..[gameId] = next,
      clearExecution: true,
      updatedAt: now,
    );
    final saved = await _saveState(state, executionId: executionId,workFence:workFence,attemptFence:attemptFence,requireIdle:executionId.isEmpty);
    if (!saved && (executionId.isNotEmpty || workFence!=null || attemptFence!=null)) {
      throw const CedarExecutionPreemptedException('invitation_fenced');
    }
    return next;
  }

  Future<CedarGameSession> recordPlay({
    String receiptAccount = '',
    Map<String, Object?> submittedParams = const {},
    required String gameId,
    required String action,
    required McpToolOutcome outcome,
    required CedarParticipationMode mode,
    required String nextActor,
    required String shareLevel,
    required bool invitationApproved,
    int resumeAfterSeconds = 0,
    String investigationGoal = '',
    bool roomMessageSent = false,
    String executionId = '',
    bool keepExecution = false,
  }) async {
    outcome = CedarPlatformActionPolicy.normalizeOutcome(outcome);
    var state = await loadState();
    final existing = state.sessions[gameId];
    if (existing == null) throw StateError('cedar_session_missing');
    // Validate before deriving a viewer, continuation, event or media owner.
    // The caller must not attach a rejected reply to the previous event.
    if (CedarPlatformActionPolicy.isReadOnlyCall(action, submittedParams)) {
      final pending = await unresolvedWrite(gameId);
      if (pending != null && !_validSnapshot(gameId, pending, action, submittedParams, outcome)) {
        throw StateError('cedar_unverified_recovery_snapshot');
      }
    }
    final now = DateTime.now();
    final viewerUrl = _viewerUrl(outcome) ?? existing.viewerUrl;
    final rawContinuation = _continuationCall(outcome);
    final returnedContinuation = rawContinuation == null ||
            (rawContinuation.game.isNotEmpty &&
                rawContinuation.game != gameId)
        ? null
        : rawContinuation;
    final roomBatch = _roomMessages(
      outcome,
      knownOwnAliases: existing.ownRoomAliases,
    );
    final seenRoomMessageKeys = <String>{
      ...existing.seenRoomMessageKeys,
      ...roomBatch.messages.map((item) => item.fingerprint),
    }.toList(growable: false);
    final previouslySeen = existing.seenRoomMessageKeys.toSet();
    final newRemoteMessages = roomBatch.messages
        .where((item) =>
            !item.fromCompanion && !previouslySeen.contains(item.fingerprint))
        .toList(growable: false);
    var pendingRoomMessage =
        roomMessageSent ? '' : existing.pendingRoomMessage;
    if (newRemoteMessages.isNotEmpty) {
      final latest = newRemoteMessages.last;
      pendingRoomMessage = latest.author.isEmpty
          ? latest.message
          : '${latest.author}：${latest.message}';
    }
    mode = CedarPuzzleState.effective(gameId, existing.puzzle.preference, mode, revised: existing.useRevisedGuide);
    final explicitTurn = McpTurnStateResolver.resolveStructured(outcome.structuredContent) ??
        outcome.content.where((block) => block.kind == McpContentKind.text).map((block) => McpTurnStateResolver.resolve(block.text)).nonNulls.firstOrNull;
    if (mode.playsAlone && explicitTurn == null && const {'user', 'shared'}.contains(nextActor)) nextActor = 'companion';
    // A rejected solo command has no verification pass. Its local fallback
    // actor "wait" is not a server turn. Keep the retry delay below, but
    // allow a fresh plan after it. Never release an actual wait or replay.
    if (outcome.isError && nextActor == 'wait' && mode == CedarParticipationMode.solo &&
        existing.nextActor == 'companion' && existing.companionCanContinue &&
        explicitTurn == null && rawContinuation == null && !existing.hasContinuationCall &&
        existing.continuationWaitScope.isEmpty && existing.waitingReason.isEmpty &&
        resumeAfterSeconds == 0 && pendingRoomMessage.isEmpty && !roomMessageSent &&
        existing.ownRoomAliases.isEmpty && !existing.hasPendingTerminalDelivery &&
        CedarActionFeedback.repairableRejection(gameId, action, outcome.text)) {
      // The dispatch marker for this exact call is still held until the
      // receipt is committed. It must not be mistaken for a previous write.
      final pending = await unresolvedWrite(gameId);
      if (pending == null || (executionId.isNotEmpty &&
          pending['state'] == 'dispatching' && pending['execution_id'] == executionId &&
          pending['action'] == action && _matchesWrite(pending, submittedParams) &&
          turnPayloadHash(pending['params']) == turnPayloadHash(submittedParams))) {
        nextActor = 'companion';
      }
    }
    final normalizedActor = const <String>{
      'companion', 'user', 'shared', 'wait', 'finished',
    }.contains(nextActor)
        ? nextActor
        : 'companion';
    // A wait continuation has current-request scope. If a successful poll
    // returns a fresh snapshot without another next_call, renew the same
    // already-authorized read action instead of silently dropping the room
    // observer. A different write action never inherits it.
    final derivedDuelObserver = gameId == 'duel' &&
            returnedContinuation == null &&
            const <String>{'user', 'shared', 'wait'}.contains(normalizedActor)
        ? (_duelObserver(outcome))
        : null;
    final renewableServerWait =
        existing.continuationWaitScope == 'current_request_only' &&
            action == existing.continuationAction &&
            const <String>{'user', 'shared', 'wait'}.contains(normalizedActor);
    final continuation = returnedContinuation ??
        derivedDuelObserver ??
        (!outcome.isError && renewableServerWait
            ? _savedContinuation(existing)
            : null);
    final phase = switch (normalizedActor) {
      'user' || 'shared' => CedarActivityPhase.waitingUser,
      'wait' => CedarActivityPhase.waitingRemote,
      'finished' => CedarActivityPhase.completed,
      _ => CedarActivityPhase.active,
    };
    final fullText = outcome.text.trim();
    final owner = CedarReceiptNote.owner(receiptAccount,
        CedarReceiptNote.identity(state.sourceFence?.identity ?? const {}), gameId, existing.id);
    final event = CedarGameEvent(
      receiptOwner: owner,
      id: 'play-${now.microsecondsSinceEpoch}',
      kind: outcome.isError ? 'failure' : 'outcome',
      summary: _bounded(fullText.isEmpty ? '远端没有返回可展示的内容。' : fullText,
          maxEventSummaryChars),
      createdAt: now,
      action: action,
      inputJson: _bounded(CedarToyClient.redactSecrets(jsonEncode(submittedParams)), 2000),
      readOnly: CedarPlatformActionPolicy.isReadOnlyCall(action, submittedParams),
      targetIdentity: CedarGameEvent.captureTarget(submittedParams),
      parameterFingerprint: turnPayloadHash(submittedParams),
      contentKinds: outcome.content
          .map((item) => item.kind.name)
          .toSet()
          .toList(growable: false),
      viewerUrl: viewerUrl,
      notable: shareLevel == 'notable' || shareLevel == 'required',
      imageData: outcome.images.isEmpty ||
              outcome.images.first.data.length > maxStoredTextChars
          ? ''
          : outcome.images.first.data,
      imageMimeType: outcome.images.isEmpty ? '' : outcome.images.first.mimeType,
    );
    final boundedResumeSeconds = resumeAfterSeconds.clamp(0, 3600).toInt();
    final scheduledWait =
        normalizedActor != 'finished' && boundedResumeSeconds > 0;
    final shouldContinue = !outcome.isError &&
        (normalizedActor == 'companion' ||
            scheduledWait ||
            continuation != null ||
            pendingRoomMessage.isNotEmpty);
    final effectiveInvitationApproved =
        invitationApproved || existing.invitationApproved;
    final ordinarySolo = mode.playsAlone &&
        pendingRoomMessage.isEmpty && existing.ownRoomAliases.isEmpty &&
        !(continuation != null && CedarPlatformActionPolicy.isReadOnly(continuation.action));
    final realtime = !ordinarySolo && CedarServerContinuationPolicy.usesRealtimePace(
      hasContinuationCall: continuation != null,
      hasPendingRoomMessage: pendingRoomMessage.isNotEmpty,
      companionTurn: normalizedActor == 'companion' &&
          (mode.supportsSharedParticipation ||
              existing.hasContinuationCall ||
              existing.ownRoomAliases.isNotEmpty),
    );
    final viewingPace = await currentViewingPace(now: now);
    final ordinaryRetryGap = mode.supportsSharedParticipation &&
            effectiveInvitationApproved
        ? realtimeContinuationGap
        : viewingPace.soloStepGap;
    final terminalSummary = !outcome.isError && normalizedActor == 'finished'
        ? _bounded(
            'game=${existing.displayName}; status=finished; outcome=${fullText.isEmpty ? 'Cedar 已确认本局结束。' : fullText}',
            maxEventSummaryChars,
          )
        : '';
    final arrangementEpochs = Map<String, String>.from(existing.arrangementSaveEpochs);
    final resetSuccessful = !outcome.isError && CedarGameResultPolicy.succeeded(fullText);
    final puzzle = existing.puzzle.afterAction(
        mode: mode, goal: investigationGoal, actor: normalizedActor,
        serverTurn: explicitTurn?.nextActor ?? '', scheduled: scheduledWait || continuation != null,
        succeeded: !outcome.isError && !CedarPlatformActionPolicy.explicitlyRejected(fullText));
    final declinedPurchase = event.declinedPurchase(gameId);
    final settled = resetSuccessful && !CedarPlatformActionPolicy.explicitlyRejected(fullText) &&
        !CedarActionFeedback.noProgress(fullText) && !declinedPurchase;
    final slot = CedarReceiptNote.slotFor(existing.guide, submittedParams);
    final receiptsBySlot = Map<String, CedarReceiptNote>.from(existing.receiptNotes);
    final reset = RegExp(r'(?:^|[_.:-])(new|reset|import)$', caseSensitive: false).hasMatch(action);
    if (settled && reset && !CedarSaveSlotPolicy.outcomeIndicatesExistingSave(fullText)) {
      if (slot.isNotEmpty) {
        arrangementEpochs[slot] = event.id;
        receiptsBySlot.remove(slot);
      } else {
        receiptsBySlot.clear();
      }
    } else if (!reset && mode.playsAlone && owner.isNotEmpty && slot.isNotEmpty &&
        !CedarPlatformActionPolicy.isPlatformAction(action) &&
        !submittedParams.containsKey('room_id') && !submittedParams.containsKey('message')) {
      // A remote move may already have committed. A bad optional receipt
      // must never abort the normal state commit or cause a repeat dispatch.
      final previous = receiptsBySlot.remove(slot);
      try {
        final snapshot = CedarReceiptNote.update(previous: previous,
            scope: CedarReceiptNote.key(owner, slot, arrangementEpochs[slot]),
            event: event.id, now: now, game: gameId, action: action, params: submittedParams,
            text: fullText, failed: outcome.isError, settled: settled);
        if (snapshot != null) receiptsBySlot[slot] = snapshot;
      } catch (_) {
        // Discard unverified facts for this slot; retain the original event.
      }
    }
    final remainingAdvice = existing.activeAdvice(now).where((text) =>
        !settled || (normalizedActor != 'finished' &&
        !CedarGameAdvicePolicy.fulfilled(text, gameId, action, submittedParams))).toList();
    final next = existing.copyWith(
      puzzle: puzzle,
      adviceNotes: remainingAdvice,
      adviceAt: {for (final text in remainingAdvice) text: existing.adviceAt[text]!},
      arrangementSaveEpochs: arrangementEpochs,
      receiptNotes: receiptsBySlot,
      mode: mode,
      // An explicit MCP error means this action did not succeed; it is a
      // recoverable service result, not proof that the durable game ended.
      phase: outcome.isError ? existing.phase : phase,
      lastAction: action,
      lastOutcome: _bounded(fullText, maxGuidePromptChars),
      lastOutcomeAt: now,
      nextActor: normalizedActor,
      waitingReason: switch (normalizedActor) {
        'user' || 'shared' => '等待你参与下一步',
        'wait' => '等待游戏允许继续',
        'finished' => '本局已经结束',
        _ => '',
      },
      viewerUrl: viewerUrl,
      invitationApproved: effectiveInvitationApproved,
      updatedAt: now,
      nextActionAt: outcome.isError
          ? now.add(ordinaryRetryGap)
          : shouldContinue
          ? now.add(scheduledWait
              ? Duration(seconds: ordinarySolo && boundedResumeSeconds < 120
                  ? 120 : boundedResumeSeconds)
              : realtime
                  ? realtimeContinuationGap
                  : puzzle.quickFollowUp ? const Duration(seconds: 1) : viewingPace.soloStepGap)
          : null,
      clearNextActionAt: !outcome.isError && !shouldContinue,
      continuationAction: continuation?.action,
      continuationParamsJson:
          continuation == null ? null : jsonEncode(continuation.params),
      continuationWaitScope: continuation?.waitScope,
      clearContinuation: continuation == null,
      pendingRoomMessage: pendingRoomMessage,
      clearPendingRoomMessage: pendingRoomMessage.isEmpty,
      seenRoomMessageKeys: seenRoomMessageKeys.length <= 64
          ? seenRoomMessageKeys
          : seenRoomMessageKeys.sublist(seenRoomMessageKeys.length - 64),
      ownRoomAliases: roomBatch.ownAliases.length <= 24
          ? roomBatch.ownAliases.toList(growable: false)
          : roomBatch.ownAliases.skip(roomBatch.ownAliases.length - 24).toList(
                growable: false,
              ),
      pendingTerminalKey:
          terminalSummary.isEmpty ? null : 'terminal:${event.id}',
      pendingTerminalSummary: terminalSummary.isEmpty ? null : terminalSummary,
      events: _append(existing.events, event),
    );
    // Enforce the invariant at the write boundary as well as when recovering
    // historical state. A successful play that says only "wait" but supplies
    // no next_call and no resume time must not become the permanent active
    // game. Keep its remote progress as a resumable parked session.
    final storedNext = next.isUnroutableRemoteWait
        ? next.copyWith(
            phase: CedarActivityPhase.paused,
            pauseSource: 'remote_wait_unroutable',
            waitingReason:
                '服务端没有提供下一调用或唤醒时间，已暂存远端进度并释放当前游戏',
            updatedAt: now,
          )
        : next;
    final playedRound = event.countsAsProgress(gameId, fullText: fullText);
    final reachedCandleEnding = gameId == 'candle' && !outcome.isError &&
        CedarToyActivityState.isCandleEnding(fullText) &&
        !CedarToyActivityState.isCandleEnding(existing.lastOutcome);
    state = state.copyWith(
      activeGameId: next.isUnroutableRemoteWait ? '' : gameId,
      completedPlayRounds: state.completedPlayRounds + (playedRound ? 1 : 0),
      candleCompletedAt: reachedCandleEnding ? now.millisecondsSinceEpoch : null,
      switchAwayFromGameId: playedRound && gameId != state.switchAwayFromGameId ? '' : null,
      sessions: Map<String, CedarGameSession>.from(state.sessions)
        ..[gameId] = storedNext,
      clearExecution: !keepExecution,
      updatedAt: now,
    );
    state = _withExtractedNotices(state, storedNext, onlyEvent: event);
    final receipts = outcome.isError || declinedPurchase || CedarPlatformActionPolicy.isGameQuery(gameId, action, submittedParams) ||
        CedarPlatformActionPolicy.explicitlyRejected(fullText) ||
        CedarPlatformActionPolicy.isPlatformAction(action) ? null :
        WishGameEvidence.append(raw: await db.getSetting(WishGameEvidence.key) ?? '',
          wishes: await WishStore(db).load(), gameId: gameId, eventId: event.id,
          action: action, input: event.inputJson,
          output: _bounded(CedarToyClient.redactSecrets(fullText), 4000), at: now);
    final saved = await _saveState(state, executionId: executionId,
        extra: {if (receipts != null) WishGameEvidence.key: receipts});
    if (!saved && executionId.isNotEmpty) {
      throw const CedarExecutionPreemptedException('play_result_fenced');
    }
    return storedNext;
  }

  Future<bool> attachMediaToEvent({
    required String gameId,
    required String eventId,
    required String imageReference,
    required String imageMimeType,
    String executionId = '',
  }) async {
    final reference = imageReference.trim();
    final mimeType = imageMimeType.trim().toLowerCase();
    if (gameId.trim().isEmpty ||
        eventId.trim().isEmpty ||
        reference.isEmpty ||
        !mimeType.startsWith('image/')) {
      return false;
    }
    final state = await loadState();
    final existing = state.sessions[gameId];
    if (existing == null) return false;
    var matched = false;
    final events = existing.events.map((event) {
      if (event.id != eventId) return event;
      matched = true;
      return event.withAttachmentImage(
        reference: reference,
        mimeType: mimeType,
      );
    }).toList(growable: false);
    if (!matched) return false;
    final now = DateTime.now();
    final next = existing.copyWith(events: events, updatedAt: now);
    return _saveState(
      state.copyWith(
        sessions: Map<String, CedarGameSession>.from(state.sessions)
          ..[gameId] = next,
        updatedAt: now,
      ),
      executionId: executionId,
    );
  }

  Future<CedarGameSession> recordPlatformAction({
    required String gameId,
    required String action,
    required McpToolOutcome outcome,
    String executionId = '',
    bool keepExecution = false,
  }) async {
    final state = await loadState();
    final existing = state.sessions[gameId];
    if (existing == null) throw StateError('cedar_session_missing');
    final now = DateTime.now();
    final text = outcome.text.trim();
    final event = CedarGameEvent(
      id: 'platform-${now.microsecondsSinceEpoch}',
      kind: outcome.isError ? 'platform_failure' : 'platform_action',
      summary: _bounded(
        text.isEmpty ? 'Cedar 平台没有返回可展示的内容。' : text,
        maxEventSummaryChars,
      ),
      createdAt: now,
      action: action,
      notable: outcome.isError,
    );
    final successfulGap = action == 'rest'
        ? (await currentViewingPace(now: now)).soloStepGap
        : const Duration(seconds: 1);
    final next = existing.copyWith(
      lastAction: action,
      lastOutcome: _bounded(text, maxGuidePromptChars),
      lastOutcomeAt: now,
      updatedAt: now,
      events: _append(existing.events, event),
      nextActionAt: existing.needsContinuation
          ? now.add(outcome.isError
              ? const Duration(minutes: 2)
              : successfulGap)
          : existing.nextActionAt,
    );
    final saved = await _saveState(state.copyWith(
      sessions: Map<String, CedarGameSession>.from(state.sessions)
        ..[gameId] = next,
      clearExecution: !keepExecution,
      updatedAt: now,
    ), executionId: executionId);
    if (!saved && executionId.isNotEmpty) {
      throw const CedarExecutionPreemptedException('platform_result_fenced');
    }
    return next;
  }

  Future<void> pause({String source = 'local_pause'}) async {
    await applyControl(operation: 'pause', source: source);
  }

  Future<void> suspendForSwitch() async {
    await applyControl(operation: 'switch_off', source: 'game_disabled');
  }

  Future<void> resumeAfterSwitchIfNeeded() async {
    await applyControl(operation: 'switch_on', source: 'game_enabled');
  }

  Future<void> pauseAndRelease({String source = 'local_pause'}) async {
    await applyControl(operation: 'pause_and_release', source: source);
  }

  /// UI buttons act on the state inside this transaction. Agent controls must
  /// additionally name the exact session and carry their original attempt.
  Future<LocalEffectAdmission> applyControl({
    required String operation,
    String gameId = '',
    String sessionId = '',
    String source = 'local_control',
    GenerationAttemptFence? attemptFence,
    bool Function()? isCancelled,
  }) async {
    if (!const {'pause', 'pause_and_release', 'resume', 'switch_off', 'switch_on'}
        .contains(operation) || (attemptFence != null &&
        (gameId.isEmpty || sessionId.isEmpty || operation.startsWith('switch_')))) {
      return const LocalEffectAdmission(LocalEffectAdmissionState.blocked);
    }
    final fence = attemptFence?.brainFence ?? await db.captureBrainWorkFence();
    if (fence == null) return const LocalEffectAdmission(LocalEffectAdmissionState.staleAttempt);
    final handle = await db.database;
    try {
      return await handle.transaction((txn) async {
        requireTurnNotCancelled(isCancelled);
        if (!await fence.matches(txn)) {
          return const LocalEffectAdmission(LocalEffectAdmissionState.staleAttempt);
        }
        final payload = {'operation': operation, 'gameId': gameId, 'sessionId': sessionId};
        final previousUserControlRevision = await BrainWorkFence.value(txn, userControlRevisionKey);
        if (attemptFence != null) {
          final admission = await TurnExecutionStore.inspectLocalInTransaction(txn,
              attempt: attemptFence, slot: TurnEffectSlot.cedarControl,
              payload: payload, isCancelled: isCancelled);
          if (!admission.canCreate) return admission;
          final originalControl = await TurnExecutionStore.originalUserControlRevisionInTransaction(
              txn, attemptFence.userMessageId);
          if (originalControl == null || originalControl != previousUserControlRevision) {
            return const LocalEffectAdmission(LocalEffectAdmissionState.blocked);
          }
        }
        final state = await readStateInTransaction(txn);
        final now = DateTime.now();
        var targetId = gameId.isEmpty ? state.activeGameId : gameId;
        if (attemptFence != null) {
          // A semantic goal (including a recovered or on-demand one) cannot
          // override a withdrawal in the same, fenced user message. Manual
          // controls have no attempt and never depend on the last chat turn.
          final rows=await txn.query('messages', columns:['content'],
              where:"id=? AND role='user'",whereArgs:[attemptFence.userMessageId],limit:1);
          final text=rows.firstOrNull?['content'] as String? ?? '';
          if (text.trim().isEmpty || (operation=='resume'
              ? CedarConversationTarget.excluded(text,targetId,state.sessions[targetId]?.displayName ?? '')
              : CedarConversationTarget.pauseVetoed(text))) {
            return const LocalEffectAdmission(LocalEffectAdmissionState.blocked);
          }
        }
        final remembered = await BrainWorkFence.value(txn, switchPausedGameSettingKey);
        if (operation == 'switch_on') {
          if (await BrainWorkFence.value(txn, 'cedar_toy_enabled') == '0' ||
              await BrainWorkFence.value(txn, 'cedar_toy_autonomy_enabled') == '0') {
            return const LocalEffectAdmission(LocalEffectAdmissionState.blocked);
          }
          targetId = remembered;
        }
        if (operation == 'resume' && targetId.isEmpty && attemptFence == null) {
          final paused = state.sessions.values.where((s) => s.phase == CedarActivityPhase.paused)
              .toList()..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
          if (paused.isNotEmpty) targetId = paused.first.gameId;
        }
        final target = state.sessions[targetId];
        final resuming = operation == 'resume' || operation == 'switch_on';
        // A local Stop also owns the interval before the first guide/session
        // exists. It must fence the original user goal and in-flight guide.
        if (!resuming && attemptFence == null && (target == null || !target.phase.continuable)) {
          final reason = operation == 'switch_off' ? 'game_disabled' : 'finished_or_waiting_user';
          await CedarTimedPlayTaskStore.cancelPendingInTransaction(txn, reason: reason, now: now);
          final task = CedarTimedPlayTaskStore.decode(await BrainWorkFence.value(txn, CedarTimedPlayTaskStore.activeKey));
          final period = CedarPlaySession.decode(await BrainWorkFence.value(txn, CedarPlaySessionStore.key));
          if (task != null) {
            final taskUsed = (task['usedMs'] as num?)?.toInt() ?? 0;
            final periodUsed = period?.taskId == task['id'] ? period?.usedMs ?? 0 : 0;
            await CedarTimedPlayTaskStore.finishInTransaction(txn, task,
                usedMs: periodUsed > taskUsed ? periodUsed : taskUsed,
                reason: reason, now: now, onlyIfActive: true, endPeriod: true);
          }
          await writeSettingsInTransaction(txn, {
            ...stateSettingValues(state.copyWith(clearExecution: true, updatedAt: now)),
            executionFenceSettingKey: 'control-${_uuid.v4()}',
            controlRevisionKey: _uuid.v4(), userControlRevisionKey: _uuid.v4(),
            CedarPlaySessionStore.key: '',
          });
          requireTurnNotCancelled(isCancelled);
          return const LocalEffectAdmission(LocalEffectAdmissionState.create);
        }
        if (target == null || !target.phase.continuable ||
            (sessionId.isNotEmpty && target.id != sessionId)) {
          return const LocalEffectAdmission(LocalEffectAdmissionState.blocked);
        }
        if ((!resuming && state.activeGameId != targetId) ||
            (resuming && state.activeGameId == targetId && target.phase != CedarActivityPhase.paused) ||
            (operation == 'switch_on' && target.pauseSource != 'game_disabled')) {
          return const LocalEffectAdmission(LocalEffectAdmissionState.blocked);
        }
        final switching = resuming && state.activeGameId != targetId;
        final sessions = Map<String, CedarGameSession>.from(state.sessions);
        if (switching && state.activeSession != null && state.activeSession!.phase.continuable) {
          final previous = state.activeSession!;
          sessions[previous.gameId] = previous.copyWith(
            phase: CedarActivityPhase.paused, pauseSource: 'changed_game',
            waitingReason: '切换到另一游戏，远端进度保留', updatedAt: now, clearNextActionAt: true);
        }
        sessions[targetId] = resuming ? resumedSession(target, now).copyWith(
          guideCheckedAt: switching && state.activeGameId.isNotEmpty || target.pauseSource == 'changed_game'
              ? DateTime.fromMillisecondsSinceEpoch(0) : target.guideCheckedAt,
        ) : target.copyWith(
          phase: CedarActivityPhase.paused, pauseSource: source,
          waitingReason: operation == 'switch_off' ? '游戏厅开关已关闭，远端存档保留' : '已在本机暂停，进度仍由远端存档保存',
          updatedAt: now, clearNextActionAt: true);
        final active = operation == 'pause_and_release' && state.activeGameId == targetId
            ? '' : resuming ? targetId : state.activeGameId;
        final reason = operation == 'switch_off' ? 'game_disabled'
            : switching ? 'changed_game' : 'finished_or_waiting_user';
        await CedarTimedPlayTaskStore.cancelPendingInTransaction(txn, reason: reason, now: now);
        final task = CedarTimedPlayTaskStore.decode(await BrainWorkFence.value(txn, CedarTimedPlayTaskStore.activeKey));
        final period = CedarPlaySession.decode(await BrainWorkFence.value(txn, CedarPlaySessionStore.key));
        final endsTask = task != null && ((!resuming && task['gameId'] == targetId &&
            task['sessionId'] == target.id) || (switching && task['gameId'] != targetId));
        if (endsTask) {
          final taskUsed = (task['usedMs'] as num?)?.toInt() ?? 0;
          final periodUsed = period?.taskId == task['id'] ? period?.usedMs ?? 0 : 0;
          final used = periodUsed > taskUsed ? periodUsed : taskUsed;
          await CedarTimedPlayTaskStore.finishInTransaction(txn, task,
              usedMs: used, reason: reason, now: now, onlyIfActive: true, endPeriod: true);
        }
        final nextUserControlRevision = _uuid.v4();
        await writeSettingsInTransaction(txn, {
          ...stateSettingValues(state.copyWith(activeGameId: active, sessions: sessions,
              clearExecution: true, updatedAt: now)),
          executionFenceSettingKey: 'control-${_uuid.v4()}',
          controlRevisionKey: _uuid.v4(),
          userControlRevisionKey: nextUserControlRevision,
          CedarTimedPlayTaskStore.pendingKey: '',
          if (!endsTask && ((!resuming && period?.gameId == targetId) || switching))
            CedarPlaySessionStore.key: '',
          if (operation == 'switch_off') switchPausedGameSettingKey:
            target.phase == CedarActivityPhase.paused ? remembered : targetId,
          if (resuming) switchPausedGameSettingKey: '',
        });
        LocalEffectReceipt? receipt;
        if (attemptFence != null) {
          receipt = LocalEffectReceipt(turnId: attemptFence.userMessageId,
            slot: TurnEffectSlot.cedarControl, payloadHash: turnPayloadHash(payload),
            state: LocalEffectState.committed, runToken: attemptFence.runToken,
            createdAt: now.millisecondsSinceEpoch,
            result: {'operation': operation, 'gameId': targetId, 'sessionId': target.id,
              'previousUserControlRevision': previousUserControlRevision,
              'userControlRevision': nextUserControlRevision,
              'phase': sessions[targetId]!.phase.key});
          await TurnExecutionStore.writeEffectInTransaction(txn, receipt);
        }
        requireTurnNotCancelled(isCancelled);
        return LocalEffectAdmission(LocalEffectAdmissionState.create, receipt);
      });
    } on TurnCommitCancelled {
      return const LocalEffectAdmission(LocalEffectAdmissionState.staleAttempt);
    }
  }

  /// Background completion may park only the exact state it inspected. The
  /// foreground user's Pause/Resume methods above keep their existing flow.
  Future<bool> pauseCompletedTask({required String sessionId,
      required String source, required Map<String, String> expectedSettings}) async {
    final raw = await db.getSetting(stateSettingKey) ?? '';
    final state = await loadState();
    final existing = state.activeSession;
    if (existing == null || existing.id != sessionId ||
        !existing.phase.continuable || state.execution != null) return false;
    final now = DateTime.now();
    final paused = existing.copyWith(phase: CedarActivityPhase.paused,
        pauseSource: source, waitingReason: '已在本机暂停，进度仍由远端存档保存',
        updatedAt: now, clearNextActionAt: true);
    final committed = await db.setSettingsAtomically({
      ...stateSettingValues(state.copyWith(activeGameId: '',
          sessions: Map<String, CedarGameSession>.from(state.sessions)
            ..[existing.gameId] = paused, clearExecution: true, updatedAt: now)),
      executionFenceSettingKey: 'cancel-pause-${_uuid.v4()}',
      controlRevisionKey: _uuid.v4(),
    }, expectedSettings: {...expectedSettings, stateSettingKey: raw});
    if (committed) await CedarPlayTransitionLog(db).record(source: source,
        reason: 'task_complete_pause', before: existing.phase.key, after: 'paused');
    return committed;
  }

  /// Release a previously parked unknown write from the active slot. The
  /// receipt and session stay untouched; ordinary user Pause is never resumed.
  Future<bool> releaseParkedUnresolvedWrite() async {
    final fence=await db.captureBrainWorkFence(settingKeys:[userControlRevisionKey]);
    if(fence==null)return false;
    final handle=await db.database;
    return handle.transaction((txn) async {
      if(!await fence.matches(txn) || (await BrainWorkFence.value(txn,CedarTimedPlayTaskStore.activeKey)).isNotEmpty ||
          (await BrainWorkFence.value(txn,CedarPlaySessionStore.key)).isNotEmpty)return false;
      final state=await readStateInTransaction(txn),session=state.activeSession;
      if(session==null || !session.isParkedUnresolvedWrite || state.execution!=null)return false;
      await writeSettingsInTransaction(txn,{
        ...stateSettingValues(state.copyWith(activeGameId:'',updatedAt:DateTime.now())),
        executionFenceSettingKey:'park-unresolved-${_uuid.v4()}',controlRevisionKey:_uuid.v4(),
      });
      return true;
    });
  }

  /// A fresh autonomous choice may revisit a naturally completed solo period.
  /// It cannot turn user Pause or an unknown write into an automatic resume.
  Future<bool> activateSelectedSoloAfterBudget(String gameId,String executionId) async {
    final handle=await db.database;
    return handle.transaction((txn) async {
      if(await BrainWorkFence.value(txn,executionFenceSettingKey)!=executionId ||
          (await BrainWorkFence.value(txn,CedarTimedPlayTaskStore.activeKey)).isNotEmpty ||
          (await BrainWorkFence.value(txn,'$uncertainWritePrefix$gameId')).isNotEmpty)return false;
      final state=await readStateInTransaction(txn),session=state.activeSession;
      if(session==null || session.gameId!=gameId || !session.canRevisitAfterBudget)return false;
      final now=DateTime.now();
      final resumed = resumedSession(session, now).copyWith(
        invitationApproved: session.mode == CedarParticipationMode.unknown ? false : null);
      await writeSettingsInTransaction(txn,stateSettingValues(state.copyWith(
        sessions:{...state.sessions,gameId:resumed},updatedAt:now)));
      return true;
    });
  }

  /// Parks a server wait that supplied neither `next_call` nor a resume time.
  /// The remote save remains resumable, while the empty active slot allows the
  /// Agent to choose another game instead of deadlocking the whole arcade.
  Future<void> restoreTimedRemoteWait(String taskId, {BrainWorkFence? workFence}) async {
    final sql = await db.database;
    await sql.transaction((txn) async {
      if (!await BrainWorkFence.workAllowed(txn) ||
          (workFence != null && !await workFence.matches(txn))) return;
      final task = CedarTimedPlayTaskStore.decode(await BrainWorkFence.value(txn, CedarTimedPlayTaskStore.activeKey));
      if (task?['id'] != taskId) return;
      final state = await readStateInTransaction(txn);
      final session = state.sessions[task!['gameId']];
      if (state.activeGameId.isNotEmpty || state.execution != null || session == null ||
          session.id != task['sessionId'] || session.phase != CedarActivityPhase.paused ||
          session.pauseSource != 'remote_wait_unroutable') return;
      final now = DateTime.now();
      await writeSettingsInTransaction(txn, stateSettingValues(state.copyWith(
        activeGameId: session.gameId,
        sessions: Map<String,CedarGameSession>.from(state.sessions)..[session.gameId] =
          session.copyWith(phase: CedarActivityPhase.waitingRemote, updatedAt: now), updatedAt: now)));
    });
  }

  Future<bool> parkUnroutableRemoteWait() async {
    final state = await loadState();
    final session = state.activeSession;
    if (session == null || !session.isUnroutableRemoteWait) return false;
    final now = DateTime.now();
    final parked = session.copyWith(
      phase: CedarActivityPhase.paused,
      waitingReason: '服务端没有提供下一调用或唤醒时间，已暂存远端进度并释放当前游戏',
      pauseSource: 'remote_wait_unroutable',
      clearNextActionAt: true,
      updatedAt: now,
    );
    return _saveState(state.copyWith(activeGameId:'',
      sessions:Map<String,CedarGameSession>.from(state.sessions)..[session.gameId]=parked,
      clearExecution:true,updatedAt:now),extra:{
        executionFenceSettingKey:'park-unroutable-wait-${_uuid.v4()}',controlRevisionKey:_uuid.v4()});
  }

  Future<void> resumeGame([String gameId = '']) async {
    await applyControl(operation: 'resume', gameId: gameId);
  }

  static final _switchGameAdvice = RegExp(
    r'换个游戏|换一个游戏|玩玩别的|玩点别的|玩一下别的|试试别的游戏|别再玩(?:这个|《烛》)',
  );

  Future<void> rememberUserAdvice(String text, {
    String answeredQuestion = '',
    bool allowSessionAdvice = true,
    String gameId = '',
    String sourceId = '',
    DateTime? sourceAt,
  }) async {
    final original = text;
    // Multiple catalog targets must not silently fall back to the active game.
    final state = await loadState();
    final session = gameId.isEmpty ? state.activeSession : state.sessions[gameId];
    if (session == null) return;
    text = CedarGameAdvicePolicy.scoped(text, gameId: session.gameId, title: session.gameTitle);
    final switchGame = _switchGameAdvice.hasMatch(text) &&
        !RegExp(r'(?:不用|不必|不要)换|别换|不想换').hasMatch(text);
    final scoped = allowSessionAdvice || gameId.isNotEmpty;
    if (!scoped && !switchGame) return;
    final correction = scoped && CedarGameCorrection.accepts(text);
    final retract = scoped && CedarGameCorrection.retracts(text,
        gameNames: [session.gameId, session.gameTitle]);
    final replied = answeredQuestion.isNotEmpty && answeredQuestion == session.puzzle.questionId && session.phase == CedarActivityPhase.waitingUser;
    if (!replied && !switchGame && !correction && !retract &&
        !CedarGameAdvicePolicy.isLikelyAdvice(text, named: gameId.isNotEmpty)) {
      return;
    }
    final avoid = switchGame && gameId.isEmpty &&
        session.mode.playsAlone ? session.gameId : null;
    if (!session.continuable && avoid == null && !correction && !retract) return;
    final now = DateTime.now();
    final note = CedarGameAdvicePolicy.bounded(replied ? original : text);
    final record = !correction && !retract && !replied && !switchGame;
    final written = (sourceAt ?? now).millisecondsSinceEpoch;
    if (record && !CedarGameAdvicePolicy.fresh(written, now.millisecondsSinceEpoch)) return;
    final active = session.activeAdvice(now);
    final values = [...active.where((item) => item != note), note];
    final notes = !record ? active : values.skip(
        (values.length - CedarGameAdvicePolicy.maxNotes)
            .clamp(0, values.length).toInt()).toList();
    final corrections = retract ? <CedarGameCorrection>[] : correction
        ? CedarGameCorrection.append(session.ruleCorrections, CedarGameCorrection(
            CedarGameCorrection.normalize(text), sourceId.length <= 160 ? sourceId : '',
            (sourceAt ?? now).millisecondsSinceEpoch)) : session.ruleCorrections;
    await _saveState(state.copyWith(
      switchAwayFromGameId: avoid,
      sessions: Map<String, CedarGameSession>.from(state.sessions)
        ..[session.gameId] = session.copyWith(adviceNotes: notes,
          adviceAt: {for (final text in notes) text: record && text == note
              ? written : session.adviceAt[text]!},
          puzzle: replied ? CedarPuzzleState(preference: session.puzzle.preference, note: note) : null,
          phase: replied ? CedarActivityPhase.active : null, nextActor: replied ? 'companion' : null,
          nextActionAt: replied ? now : null, waitingReason: replied ? '' : null,
          ruleCorrections: corrections, updatedAt: now), updatedAt: now));
  }

  Future<bool> releaseDeferredSoloGame(DateTime now) async {
    final fence = await db.captureBrainWorkFence(settingKeys: [
      userControlRevisionKey, executionFenceSettingKey, CedarTimedPlayTaskStore.activeKey,
    ]);
    if (fence == null) return false;
    final handle = await db.database;
    return handle.transaction((txn) async {
      if (!await fence.matches(txn) ||
          (await BrainWorkFence.value(txn, CedarTimedPlayTaskStore.activeKey)).isNotEmpty) return false;
      final state = await readStateInTransaction(txn);
      final session = state.activeSession;
      if (session == null || state.execution != null ||
          !state.defersAutonomousGame(session.gameId, now) ||
          (session.phase == CedarActivityPhase.active &&
              CedarSoloChoice.needsResolution(session)) ||
          !session.mode.playsAlone ||
          session.hasContinuationCall || session.hasPendingTerminalDelivery ||
          session.hasPendingRoomMessage || session.ownRoomAliases.isNotEmpty ||
          (await BrainWorkFence.value(txn, '$uncertainWritePrefix${session.gameId}')).isNotEmpty) return false;
      // Finish the optional solo period without changing any remote save.
      final sessions = Map<String, CedarGameSession>.from(state.sessions);
      if (session.needsContinuation && session.nextActor == 'companion') {
        sessions[session.gameId] = session.copyWith(
          phase: CedarActivityPhase.paused, pauseSource: 'solo_variety', updatedAt: now,
        );
      } else if (session.phase != CedarActivityPhase.completed &&
          session.phase != CedarActivityPhase.failed) {
        return false;
      }
      await writeSettingsInTransaction(txn, stateSettingValues(state.copyWith(
        activeGameId: '', sessions: sessions, updatedAt: now,
      )));
      return true;
    });
  }

  Future<void> resume() async {
    await applyControl(operation: 'resume');
  }

  static CedarGameSession resumedSession(CedarGameSession existing, DateTime now) {
    if (existing.phase != CedarActivityPhase.paused) return existing;
    final restoredPhase = switch (existing.nextActor) {
      'user' || 'shared' => CedarActivityPhase.waitingUser,
      'wait' => CedarActivityPhase.waitingRemote,
      'finished' => CedarActivityPhase.completed,
      _ when existing.mode.requiresInvitation && !existing.invitationApproved =>
        CedarActivityPhase.awaitingInvitation,
      _ when existing.lastAction.isEmpty => CedarActivityPhase.guideReady,
      _ => CedarActivityPhase.active,
    };
    return existing.copyWith(
      phase: restoredPhase,
      pauseSource: '',
      waitingReason: switch (restoredPhase) {
        CedarActivityPhase.awaitingInvitation => '等待你同意后再开始',
        CedarActivityPhase.waitingUser => '等待你参与下一步',
        CedarActivityPhase.waitingRemote => '等待游戏允许继续',
        CedarActivityPhase.completed => '本局已经结束',
        _ => '',
      },
      nextActionAt: restoredPhase == CedarActivityPhase.active ||
              (existing.mode.supportsSharedParticipation &&
                  existing.invitationApproved &&
                  existing.hasContinuationCall &&
                  const <CedarActivityPhase>{
                    CedarActivityPhase.waitingUser,
                    CedarActivityPhase.waitingRemote,
                  }.contains(restoredPhase))
          ? now
          : null,
      clearNextActionAt: restoredPhase != CedarActivityPhase.active &&
          !(existing.mode.supportsSharedParticipation &&
              existing.invitationApproved &&
              existing.hasContinuationCall &&
              const <CedarActivityPhase>{
                CedarActivityPhase.waitingUser,
                CedarActivityPhase.waitingRemote,
              }.contains(restoredPhase)),
      updatedAt: now,
    );
  }

  Future<void> clear() async {
    final fence = await db.captureBrainWorkFence();
    if (fence == null) return;
    final handle = await db.database;
    await handle.transaction((txn) async {
      if (!await fence.matches(txn)) return;
      final now = DateTime.now();
      await CedarTimedPlayTaskStore.cancelPendingInTransaction(txn, reason: 'changed_game', now: now);
      final task = CedarTimedPlayTaskStore.decode(await BrainWorkFence.value(txn, CedarTimedPlayTaskStore.activeKey));
      if (task != null) {
        final period = CedarPlaySession.decode(await BrainWorkFence.value(txn, CedarPlaySessionStore.key));
        final taskUsed = (task['usedMs'] as num?)?.toInt() ?? 0;
        final periodUsed = period?.taskId == task['id'] ? period?.usedMs ?? 0 : 0;
        await CedarTimedPlayTaskStore.finishInTransaction(txn, task,
            usedMs: periodUsed > taskUsed ? periodUsed : taskUsed, reason: 'changed_game',
            now: now, onlyIfActive: true, endPeriod: true);
      }
      await writeSettingsInTransaction(txn, {
        stateSettingKey: '', sessionSettingKey: '', CedarPlaySessionStore.key: '',
        executionFenceSettingKey: 'cancel-clear-${_uuid.v4()}', controlRevisionKey: _uuid.v4(),
        userControlRevisionKey: _uuid.v4(),
        realtimeDiagnosticsSettingKey: jsonEncode(const <String, Object?>{
          'activeSession': false, 'roomMessageBodiesIncluded': false,
          'continuationParamsIncluded': false, 'roomIdentityIncluded': false,
        }),
      });
    });
  }

  Future<void> save(CedarGameSession session) async {
    final state = await loadState();
    await _saveState(state.copyWith(
      activeGameId: session.gameId,
      sessions: Map<String, CedarGameSession>.from(state.sessions)
        ..[session.gameId] = session,
      updatedAt: DateTime.now(),
    ));
  }

  String promptContext(
    CedarGameSession session, {
    CedarToyActivityState? state,
    String playProtocol = '',
    bool includeRuleCorrections = false,
  }) {
    return '${guidePrompt(session, playProtocol)}\n\n'
        '${sessionPrompt(session, state: state, includeRuleCorrections: includeRuleCorrections)}';
  }

  String guidePrompt(CedarGameSession session, String playProtocol) => '''【完整真实指南 · 只授权 game=${session.gameId}】
${session.guide}
${playProtocol.trim().isEmpty ? '' : '【Cedar 实时玩家操作 schema】\n${playProtocol.trim()}'}
${CedarPlayerProtocolContract.actionSignaturesFor(session.gameId)}
游戏余额与规则：区分可下注的游戏币/筹码和兑换奖品所需的赢取额度。不要从筹码总数推断能够兑奖；需要时先查询当前余额、额度与奖品条件。规划与战报都沿用远端返回的名称和数值。规则未知时查指南，不把旧战报当规则。''';

  String sessionPrompt(
    CedarGameSession session, {
    CedarToyActivityState? state,
    bool includeRuleCorrections = false,
  }) {
    final queued = state?.queuedSwitches.map((item) => item.targetGameId).join(',') ?? '';
    final notices = state?.notices
            .map((item) => '${item.sourceGameId}->${item.targetGameId}:${item.suggestedAction}')
            .join(',') ??
        '';
    final execution = state?.execution;
    var latestPlatformEvent = '';
    for (final event in session.events.reversed) {
      if (!event.kind.startsWith('platform_')) continue;
      latestPlatformEvent = '${event.action}:${event.summary}';
      break;
    }
    final recentEpisode = session.events
        .where((event) => const <String>{'outcome', 'failure'}.contains(event.kind))
        .toList(growable: false)
        .reversed
        .take(4)
        .toList(growable: false)
        .reversed
        .map((event) =>
            '${event.action.isEmpty ? 'event' : event.action}:${_bounded(event.summary, 420)}')
        .join(' | ');
    return '''
【CEDAR_ACTIVITY_SESSION · REAL LOCAL STATE】
game=${session.gameId}
mode=${session.mode.key}
phase=${session.phase.key}
next_actor=${session.nextActor}
invitation_approved=${session.invitationApproved}
continuation_action=${session.continuationNeedsReview ? '原续步已失效，请按新指南核对局面' : session.continuationAction}
continuation_params=${session.continuationParamsJson}
pending_room_message=${session.pendingRoomMessage}
terminal_delivery_pending=${session.hasPendingTerminalDelivery}
terminal_summary=${session.pendingTerminalSummary}
recent_game_episode=$recentEpisode
${session.mode == CedarParticipationMode.puzzle ? '解谜笔记：${session.puzzle.note}；上一调查目标：${session.puzzle.goal}。有新证据可以继续；未取得新线索时避免重复猜测。只有真的通过聊天求助才等待主人。' : ''}
recent_user_game_advice=${session.activeAdvice().join(' | ')}
${includeRuleCorrections ? CedarGameCorrection.prompt(session.ruleCorrections) : ''}
latest_platform_event=$latestPlatformEvent
recent_submitted_inputs=${session.events.where((e) => e.inputJson.isNotEmpty).toList().reversed.take(6).map((e) => '${e.action}: ${e.inputJson}').join(' | ')}
last_action=${session.lastAction}
last_outcome=${session.lastOutcome}
viewer_url=${session.viewerUrl}
queued_switches=$queued
cross_game_notices=$notices
execution=${execution == null ? '' : '${execution.gameId}:${execution.action}'}
${CedarSaveSlotPolicy.promptGuidance(session.guide, session.lastOutcome)}
【END CEDAR_ACTIVITY_SESSION】
'''.trim();
  }

  Future<bool> _saveState(
    CedarToyActivityState state, {
    String executionId = '',
    Map<String, String> extra = const {},
    BrainWorkFence? workFence,
    GenerationAttemptFence? attemptFence,
    bool requireIdle=false,
  }) async {
    await beforeStateCommit?.call();
    final origin=state.sourceFence,base=state.sourceSnapshot;
    if(origin==null || base==null)return false;
    final handle=await db.database;
    return handle.transaction((txn)async {
      if(!await origin.matches(txn) || workFence!=null && !await workFence.matches(txn) ||
          attemptFence!=null && !await attemptFence.matches(txn))return false;
      if(executionId.isNotEmpty && await BrainWorkFence.value(txn,executionFenceSettingKey)!=executionId)return false;
      final current=await readStateInTransaction(txn);
      if(requireIdle && current.execution!=null)return false;
      final merged=CedarStateMerge.merge(base,state.toJson(),current.toJson());
      if(merged==null)return false;
      final joined = CedarToyActivityState.fromJson(merged);
      final next = joined.sessions.length > maxSessions &&
              joined.sessions.keys.any((id) => !current.sessions.containsKey(id))
          ? await _boundedSessions(txn, joined) : joined;
      // Even a terminal-looking record may still own an unresolved write.
      // Recheck the actual number of retained slots under the write fence.
      if (executionId.isNotEmpty && current.execution?.gameId == 'catalog' &&
          next.sessions.length > maxAutonomousSessions &&
          next.sessions.length > current.sessions.length) {
        return false;
      }
      await writeSettingsInTransaction(txn,{...stateSettingValues(next),...extra});
      return true;
    });
  }

  static Map<String, String> stateSettingValues(CedarToyActivityState state) {
    final active = state.activeSession;
    // Keep diagnostics useful without copying room ids, continuation params,
    // outcomes, or message bodies into the redacted report path.
    return <String, String>{
      stateSettingKey: jsonEncode(state.toJson()),
      sessionSettingKey: active == null ? '' : jsonEncode(active.toJson()),
      realtimeDiagnosticsSettingKey: jsonEncode(<String, Object?>{
        'activeSession': active != null,
        'phase': active?.phase.key ?? 'none',
        'mode': active?.mode.key ?? 'none',
        'nextActor': active?.nextActor ?? 'none',
        'lastAction': active?.lastAction ?? 'none',
        'continuationPending': active?.hasContinuationCall ?? false,
        'continuationIsLongPoll':
            active != null && active.continuationWaitScope.trim().isNotEmpty,
        'pendingRoomMessage': active?.hasPendingRoomMessage ?? false,
        'pendingTerminalDelivery':
            active?.hasPendingTerminalDelivery ?? false,
        'seenRoomMessageCount': active?.seenRoomMessageKeys.length ?? 0,
        'ownAliasCount': active?.ownRoomAliases.length ?? 0,
        'roomMessageBodiesIncluded': false,
        'continuationParamsIncluded': false,
        'roomIdentityIncluded': false,
        'executionActive': state.execution != null,
        'executionAgeMs': state.execution == null
            ? 0
            : DateTime.now().difference(state.execution!.startedAt).inMilliseconds,
      }),
    };
  }

  CedarToyActivityState? _repairRealtimeState(CedarToyActivityState state) {
    var changed = false;
    final now = DateTime.now();
    final sessions = Map<String, CedarGameSession>.from(state.sessions);
    for (final entry in state.sessions.entries) {
      var session = entry.value;
      final declaredPuzzle = session.guideComplete &&
          CedarPuzzleState.declaredMode(session.guide) == CedarParticipationMode.puzzle;
      if ((declaredPuzzle || !session.useRevisedGuide && CedarPuzzleState.knownGames.contains(session.gameId)) &&
          session.puzzle.preference == 'auto' && session.mode != CedarParticipationMode.puzzle) {
        session = session.copyWith(mode: CedarParticipationMode.puzzle);
        sessions[entry.key] = session;
        changed = true;
      }
      final actor = McpTurnStateResolver.resolve(session.lastOutcome);
      if (session.mode.supportsSharedParticipation &&
          session.invitationApproved &&
          session.continuable &&
          session.phase != CedarActivityPhase.paused &&
          session.lastAction == 'rooms' &&
          !session.hasContinuationCall) {
        final roomId = CedarExecutableCallPolicy.uniqueTransportValue(
          key: 'room_id',
          structuredContent: null,
          text: session.lastOutcome,
        );
        if (roomId.isNotEmpty) {
          // A restored room listing is not proof that it is still the human's
          // turn. Hydrate the sole room through a read-only state call before
          // showing or acting on a stale local actor label.
          changed = true;
          sessions[entry.key] = session.copyWith(
            phase: CedarActivityPhase.waitingRemote,
            nextActor: 'wait',
            waitingReason: '正在同步 Cedar 真实房间状态',
            continuationAction: 'state',
            continuationParamsJson: jsonEncode(<String, Object?>{
              'room_id': roomId,
              'full_state': true,
              'wait': false,
            }),
            continuationWaitScope: 'restore_room_state_once',
            nextActionAt: now,
            updatedAt: now,
          );
          continue;
        }
      }
      if (session.mode.playsAlone &&
          session.continuable &&
          session.phase != CedarActivityPhase.paused &&
          actor == null && session.puzzle.serverTurn.isEmpty &&
          session.puzzle.questionId.isEmpty && !session.hasContinuationCall &&
          session.phase == CedarActivityPhase.waitingUser &&
          const <String>{'user', 'shared'}.contains(session.nextActor)) {
        // Repair the historical local classifier bug. In a solo activity the
        // companion remains the player unless Cedar supplied an explicit
        // structured actor/wait/terminal fact.
        changed = true;
        sessions[entry.key] = session.copyWith(
          nextActor: 'companion',
          phase: CedarActivityPhase.active,
          waitingReason: '',
          nextActionAt: now,
          updatedAt: now,
        );
        continue;
      }
      if (!session.mode.supportsSharedParticipation ||
          !session.invitationApproved ||
          !session.continuable ||
          session.phase == CedarActivityPhase.paused ||
          session.lastOutcome.trim().isEmpty) {
        continue;
      }
      final rawContinuation = McpContinuationCallResolver.resolve(
        session.lastOutcome,
      );
      final continuation = rawContinuation == null ||
              (rawContinuation.game.isNotEmpty &&
                  rawContinuation.game != session.gameId)
          ? null
          : rawContinuation;
      final roomBatch = McpRoomMessageResolver.resolve(
        session.lastOutcome,
        knownOwnAliases: session.ownRoomAliases,
      );
      final previouslySeen = session.seenRoomMessageKeys.toSet();
      final newMessages = roomBatch.messages
          .where((item) =>
              !item.fromCompanion && !previouslySeen.contains(item.fingerprint))
          .toList(growable: false);
      final nextActor = actor?.nextActor ?? session.nextActor;
      final nextPhase = switch (nextActor) {
        'user' || 'shared' => CedarActivityPhase.waitingUser,
        'wait' => CedarActivityPhase.waitingRemote,
        'finished' => CedarActivityPhase.completed,
        _ => CedarActivityPhase.active,
      };
      final shouldWake = nextActor == 'companion' || continuation != null;
      final seen = <String>{
        ...session.seenRoomMessageKeys,
        ...roomBatch.messages.map((item) => item.fingerprint),
      }.toList(growable: false);
      final pending = newMessages.isEmpty
          ? session.pendingRoomMessage
          : newMessages.last.author.isEmpty
              ? newMessages.last.message
              : '${newMessages.last.author}：${newMessages.last.message}';
      final needsRepair = nextActor != session.nextActor ||
          nextPhase != session.phase ||
          (continuation != null && !session.hasContinuationCall) ||
          newMessages.isNotEmpty ||
          roomBatch.ownAliases.length != session.ownRoomAliases.length;
      if (!needsRepair) continue;
      changed = true;
      sessions[entry.key] = session.copyWith(
        nextActor: nextActor,
        phase: nextPhase,
        waitingReason: switch (nextPhase) {
          CedarActivityPhase.waitingUser => '等待你参与下一步',
          CedarActivityPhase.waitingRemote => '等待游戏允许继续',
          CedarActivityPhase.completed => '本局已经结束',
          _ => '',
        },
        continuationAction: continuation?.action,
        continuationParamsJson:
            continuation == null ? null : jsonEncode(continuation.params),
        continuationWaitScope: continuation?.waitScope,
        pendingRoomMessage: pending,
        seenRoomMessageKeys:
            seen.length <= 64 ? seen : seen.sublist(seen.length - 64),
        ownRoomAliases: roomBatch.ownAliases.toList(growable: false),
        nextActionAt: shouldWake ? now : session.nextActionAt,
        updatedAt: now,
      );
    }
    if (!changed) return null;
    return state.copyWith(sessions: sessions, updatedAt: now);
  }

  CedarToyActivityState? _repairPlayerGuides(CedarToyActivityState state) {
    var changed = false;
    final sessions = <String, CedarGameSession>{};
    for (final entry in state.sessions.entries) {
      final safeGuide = CedarToyClient.playerSafeGuide(entry.value.guide);
      if (safeGuide != entry.value.guide) changed = true;
      sessions[entry.key] = entry.value.copyWith(guide: safeGuide);
    }
    if (!changed) return null;
    return state.copyWith(
      sessions: sessions,
      updatedAt: DateTime.now(),
    );
  }

  CedarToyActivityState? _repairCatalogTitles(
    CedarToyActivityState state,
    String catalog,
  ) {
    if (catalog.isEmpty) return null;
    var changed = false;
    final sessions = Map<String, CedarGameSession>.from(state.sessions);
    for (final entry in state.sessions.entries) {
      final title = CedarCatalogParser.titleFor(catalog, entry.key);
      if (title.isEmpty || entry.value.gameTitle == title) continue;
      sessions[entry.key] = entry.value.copyWith(gameTitle: title);
      changed = true;
    }
    return changed
        ? state.copyWith(sessions: sessions, updatedAt: DateTime.now())
        : null;
  }

  CedarToyActivityState _withExtractedNotices(
    CedarToyActivityState state,
    CedarGameSession session, {
    CedarGameEvent? onlyEvent,
  }) {
    final sourceEvents = onlyEvent == null ? session.events : <CedarGameEvent>[onlyEvent];
    final notices = <CedarCrossGameNotice>[...state.notices];
    final known = notices.map((item) => item.id).toSet();
    for (final event in sourceEvents) {
      for (final reference in crossGameReferences(event.summary)) {
        final target = reference.gameId;
        final action = reference.action;
        if (target.isEmpty || target == session.gameId) continue;
        final id = 'cross-${event.id}-$target-$action';
        if (!known.add(id)) continue;
        notices.add(CedarCrossGameNotice(
          id: id,
          sourceGameId: session.gameId,
          targetGameId: target,
          suggestedAction: action,
          summary: _bounded(event.summary, 800),
          createdAt: event.createdAt,
        ));
      }
    }
    return state.copyWith(
      notices: notices.length <= maxNotices
          ? notices
          : notices.sublist(notices.length - maxNotices),
    );
  }

  static List<CedarGameReference> crossGameReferences(String text) => RegExp(
        r'''play\s*\(\s*game\s*=\s*["']([A-Za-z0-9_.:-]{1,80})["']\s*,\s*action\s*=\s*["']([A-Za-z0-9_.:-]{1,80})["']''',
        caseSensitive: false,
      )
          .allMatches(text)
          .map((match) => CedarGameReference(
                gameId: match.group(1) ?? '',
                action: match.group(2) ?? '',
              ))
          .where((item) => item.gameId.isNotEmpty && item.action.isNotEmpty)
          .toList(growable: false);

  static List<String> catalogMentionedGameIds(
    String userText,
    String catalog, {
    bool includeExcluded=false,
  }) {
    if (!RegExp(r'(玩|来|进|加入|开|创建|存档|房间|一局|棋|游戏)')
            .hasMatch(userText) ||
        catalog.trim().isEmpty) return const <String>[];
    final matches = <String>[];
    final entries = CedarCatalogParser.parse(catalog);
    for (final entry in entries) {
      final id = entry.id;
      final title = entry.title;
      if ((id.isNotEmpty && userText.toLowerCase().contains(id.toLowerCase())) ||
          _mentionsCatalogTitle(userText, title) ||
          _mentionsCatalogTitle(userText, entry.description) ||
          CedarCatalogParser.displayAliases(id)
              .any((alias) => userText.contains(alias))) {
        if (includeExcluded || !CedarConversationTarget.excluded(userText,id,title)) matches.add(id);
      }
    }
    return matches.toSet().toList(growable: false);
  }

  static String catalogMentionedGameId(String userText, String catalog) {
    final matches = catalogMentionedGameIds(userText, catalog);
    return matches.length == 1 ? matches.single : '';
  }

  static bool catalogMentionsGame(String userText, String catalog) =>
      catalogMentionedGameIds(userText, catalog,includeExcluded:true).isNotEmpty;

  static bool _mentionsCatalogTitle(String userText, String title) {
    if (title.isEmpty) return false;
    if (userText.contains(title)) return true;
    final titleRunes = title.runes.toList(growable: false);
    for (var length = titleRunes.length - 1; length >= 4; length -= 1) {
      final prefix = String.fromCharCodes(titleRunes.take(length));
      if (userText.contains(prefix)) return true;
    }
    return false;
  }

  static bool requestsImmediateGameEntry(String userText) {
    final clean = userText.trim();
    if (clean.isEmpty) return false;
    final explicitlyDeferred = RegExp(
      r'(以后|有空|改天|哪天|下次|偶尔|可以考虑|可以玩玩|推荐你)',
    ).hasMatch(clean);
    final explicitlyImmediate = RegExp(
      r'(现在|马上|立刻|这就|赶紧|立即)',
    ).hasMatch(clean);
    if (explicitlyDeferred && !explicitlyImmediate) return false;
    return explicitlyImmediate ||
        RegExp(r'(?:^|[，。！？\s])(?:去|来).{0,20}玩').hasMatch(clean) ||
        RegExp(r'(?:玩|进|进入|加入|开|创建).{0,20}(?:吧|一下|一局|存档|房间)')
            .hasMatch(clean) ||
        RegExp(r'^(?:去)?玩\S+').hasMatch(clean);
  }

  // Trim only after the three-way merge. A stale caller must not remove a
  // concurrently resumed session or one that owes a response to the owner.
  static Future<CedarToyActivityState> _boundedSessions(
      DatabaseExecutor txn, CedarToyActivityState state) async {
    final kept = Map<String, CedarGameSession>.from(state.sessions);
    final oldest = kept.values.where(state._mayRetire).toList()
      ..sort((a,b) => a.updatedAt.compareTo(b.updatedAt));
    for (final item in oldest) {
      if (kept.length <= maxSessions) break;
      if ((await BrainWorkFence.value(txn, '$uncertainWritePrefix${item.gameId}')).isEmpty) {
        kept.remove(item.gameId);
      }
    }
    return state.copyWith(sessions: kept);
  }

  static List<CedarGameEvent> _append(
      List<CedarGameEvent> existing, CedarGameEvent event) {
    final values = <CedarGameEvent>[
      ...existing.map((item) => item.withoutInlineMedia()),
      event,
    ];
    return values.length <= maxEvents
        ? values
        : values.sublist(values.length - maxEvents);
  }

  static String _bounded(String value, int limit) =>
      value.length <= limit ? value : '${value.substring(0, limit)}…';

  static McpContinuationCall? _continuationCall(McpToolOutcome outcome) {
    final structured = McpContinuationCallResolver.resolveStructured(
      outcome.structuredContent,
    );
    if (structured != null) return structured;
    for (final block in outcome.content) {
      if (block.kind != McpContentKind.text || block.text.trim().isEmpty) {
        continue;
      }
      final resolved = McpContinuationCallResolver.resolve(block.text);
      if (resolved != null) return resolved;
    }
    return null;
  }

  static McpContinuationCall? _duelObserver(McpToolOutcome outcome) {
    final structured = CedarDuelObserverResolver.resolveStructured(
      outcome.structuredContent,
    );
    if (structured != null) return structured;
    for (final block in outcome.content) {
      if (block.kind != McpContentKind.text || block.text.trim().isEmpty) {
        continue;
      }
      final resolved = CedarDuelObserverResolver.resolve(block.text);
      if (resolved != null) return resolved;
    }
    return null;
  }

  static McpContinuationCall? _savedContinuation(CedarGameSession session) {
    if (!session.hasContinuationCall) return null;
    try {
      final decoded = jsonDecode(session.continuationParamsJson);
      if (decoded is! Map) return null;
      return McpContinuationCall(
        game: session.gameId,
        action: session.continuationAction,
        params: decoded.map(
          (key, value) => MapEntry(key.toString(), value),
        ),
        waitScope: session.continuationWaitScope,
      );
    } catch (_) {
      return null;
    }
  }

  static McpRoomMessageBatch _roomMessages(
    McpToolOutcome outcome, {
    Iterable<String> knownOwnAliases = const <String>[],
  }) {
    var aliases = knownOwnAliases.toSet();
    final messages = <McpRoomMessageSignal>[];
    final seen = <String>{};
    void merge(McpRoomMessageBatch batch) {
      aliases = <String>{...aliases, ...batch.ownAliases};
      for (final message in batch.messages) {
        if (seen.add(message.fingerprint)) messages.add(message);
      }
    }

    merge(McpRoomMessageResolver.resolveStructured(
      outcome.structuredContent,
      knownOwnAliases: aliases,
    ));
    for (final block in outcome.content) {
      if (block.kind != McpContentKind.text || block.text.trim().isEmpty) {
        continue;
      }
      merge(McpRoomMessageResolver.resolve(
        block.text,
        knownOwnAliases: aliases,
      ));
    }
    return McpRoomMessageBatch(messages: messages, ownAliases: aliases);
  }

  static String? _viewerUrl(McpToolOutcome outcome) {
    final candidates = <String>[
      for (final item in outcome.content)
        if (item.kind == McpContentKind.resourceLink) item.uri,
      if (outcome.structuredContent != null)
        ...RegExp(r'https://[^\s"}]+')
            .allMatches(jsonEncode(outcome.structuredContent))
            .map((match) => match.group(0) ?? ''),
    ];
    for (final raw in candidates) {
      final uri = Uri.tryParse(raw.trim());
      if (uri == null || uri.scheme != 'https') continue;
      if (uri.host == 'toy.cedarstar.org' ||
          uri.host.endsWith('.cedarstar.org')) return uri.toString();
    }
    return null;
  }
}
