import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../models/desire_state.dart';
import '../models/proactive_feedback.dart';
import '../models/thought.dart';
import 'desire_engine.dart';
import 'proactive_presentation.dart';

class ProactiveSelectionResult {
  const ProactiveSelectionResult({
    required this.intent,
    required this.sourceType,
    required this.intentKind,
    required this.repeatDepth,
    required this.repetitionPenalty,
    required this.waitingBoost,
    required this.adjustmentBucket,
    required this.changedRawWinner,
    required this.repetitionChangedWinner,
    required this.waitingChangedWinner,
    required this.rawSourceType,
    required this.rawIntentKind,
    required this.rawRepeatDepth,
    required this.rawRepetitionPenalty,
    required this.sourceRepeatDepth,
    required this.sourceRepetitionPenalty,
    required this.sampledNearTie,
    required this.samplingCandidateCount,
    required this.samplingUnit,
    required this.topAdjustedScore,
    required this.selectedAdjustedScore,
    required this.selectedOriginalScore,
    required this.behaviorKind,
    required this.cooldownPenalty,
    required this.recentFreshCount,
    required this.recentVisibleCount,
    required this.freshnessShortfall,
    required this.freshnessBalanceBoost,
    required this.oldContextPenalty,
    required this.opportunityBoost,
  });

  final DesireIntent intent;
  final String sourceType;
  final String intentKind;
  final int repeatDepth;
  final double repetitionPenalty;
  final double waitingBoost;
  final String adjustmentBucket;
  final bool changedRawWinner;
  final bool repetitionChangedWinner;
  final bool waitingChangedWinner;
  final String rawSourceType;
  final String rawIntentKind;
  final int rawRepeatDepth;
  final double rawRepetitionPenalty;
  final int sourceRepeatDepth;
  final double sourceRepetitionPenalty;
  final bool sampledNearTie;
  final int samplingCandidateCount;
  final double samplingUnit;
  final double topAdjustedScore;
  final double selectedAdjustedScore;
  final double selectedOriginalScore;
  final String behaviorKind;
  final double cooldownPenalty;
  final int recentFreshCount;
  final int recentVisibleCount;
  final int freshnessShortfall;
  final double freshnessBalanceBoost;
  final double oldContextPenalty;
  final double opportunityBoost;

  // MCP presentation may be a social share. The initial claim is for play;
  // its result identifies any puzzle question actually written to chat.
  String get recordedIntentKind => behaviorKind == 'play_game' ? behaviorKind : intentKind;

  // A re-ranked or reclassified candidate should never inherit another
  // candidate's repetition history. Similar intent need not mean same topic.
  String repetitionHintFor(String finalIntentKind) {
    if (intentKind != finalIntentKind || repeatDepth == 0) return '';
    return '近期已有 $repeatDepth 次连续主动联系与本次意图同类，未必是同一件事。结合具体内容决定是否想说，也可以等一等。';
  }
}

class _ScoredIntent {
  const _ScoredIntent({
    required this.original,
    required this.adjusted,
    required this.sourceType,
    required this.intentKind,
    required this.repeatDepth,
    required this.repetitionPenalty,
    required this.waitingBoost,
    required this.adjustmentBucket,
    required this.sourceRepeatDepth,
    required this.sourceRepetitionPenalty,
    required this.behaviorKind,
    required this.cooldownPenalty,
    required this.freshnessBalanceBoost,
    required this.oldContextPenalty,
    required this.opportunityBoost,
  });

  final DesireIntent original;
  final DesireIntent adjusted;
  final String sourceType;
  final String intentKind;
  final int repeatDepth;
  final double repetitionPenalty;
  final double waitingBoost;
  final String adjustmentBucket;
  final int sourceRepeatDepth;
  final double sourceRepetitionPenalty;
  final String behaviorKind;
  final double cooldownPenalty;
  final double freshnessBalanceBoost;
  final double oldContextPenalty;
  final double opportunityBoost;
}

/// Re-ranks real Desire/Thought candidates without creating a second motive
/// system. Repetition is friction rather than a ban, and waiting boosts are
/// bounded so an old share can get a decision opportunity without bypassing
/// the normal outbound Gate.
class ProactiveSelectionPolicy {
  const ProactiveSelectionPolicy._();

  static ProactiveSelectionResult? select({
    required List<DesireIntent> candidates,
    required Map<String, CompanionThought> thoughtsById,
    List<ProactiveFeedback>? recentFeedback,
    List<String> recentIntentKinds = const [],
    List<String> recentSourceTypes = const [],
    List<String> recentTopicKeys = const [],
    required DateTime now,
    Map<String, DateTime> readySinceByThoughtId = const {},
    List<Map<String, Object?>> recentBehaviors = const [],
    Map<String, DateTime> lastSatisfiedAtByLane = const {},
    DateTime? satisfactionLedgerStartedAt,
    double samplingUnit = 0.0,
    bool night = false,
  }) {
    if (candidates.isEmpty) return null;
    // Keep the timed feedback together. Kind/topic lists alone can still
    // score repetition but cannot prove that a cooldown covers the same send.
    assert(recentFeedback == null ||
        (recentIntentKinds.isEmpty && recentTopicKeys.isEmpty));
    final recent = (recentFeedback?.map((f) => f.intentKind) ?? recentIntentKinds)
        .map((value) => value.trim())
        .where((value) => value.isNotEmpty)
        .take(8)
        .toList(growable: false);
    final recentSources = recentSourceTypes
        .map((value) => value.trim())
        .where((value) => value.isNotEmpty)
        .take(8)
        .toList(growable: false);
    final recentTopics = (recentFeedback?.map((f) => f.topicKey) ?? recentTopicKeys)
        .map((value) => canonicalTopic(value))
        .where((value) => value.isNotEmpty)
        .take(8)
        .toList(growable: false);
    final balanceSources = recentSources.map(_balanceSource).toList(growable: false);
    final visibleFreshCount = balanceSources.where(_isFreshSource).length;
    final visibleFreshTarget = (recentSources.length / 2).ceil();
    final visibleFreshShortfall =
        (visibleFreshTarget - visibleFreshCount).clamp(0, 4).toInt();
    // External offers can be appended after the sorted drive candidates.
    // Protect rest when it actually leads, including ties, before boosts.
    final rawWinner = candidates.reduce((best, next) =>
        next.score > best.score || next.score == best.score && _isRest(next)
            ? next : best);

    List<_ScoredIntent> score({
      required bool repetition,
      required bool waiting,
    }) {
      final values = <_ScoredIntent>[];
      for (final candidate in candidates) {
        final thought = candidate.thoughtId == null
            ? null
            : thoughtsById[candidate.thoughtId!];
        final effectiveCandidate = normalizeLegacyGameThreadIntent(
          candidate,
          thought: thought,
        );
        final sourceType = sourceTypeFor(
          thought: thought,
          reasonSource: effectiveCandidate.reasonSource,
        );
        final intentKind = ProactivePresentationPolicy.classify(
          intent: effectiveCandidate,
          sourceType: sourceType,
        ).key;
        final behaviorKind = behaviorKindFor(
          effectiveCandidate,
          sourceType: sourceType,
        );
        final repeatDepth = _repeatDepth(recent, intentKind);
        final sourceRepeatDepth = _repeatDepth(recentSources, sourceType);
        final topicKey = canonicalTopic(
          thought?.topicKey ?? '',
          reasonSource: candidate.reasonSource,
        );
        final topicRepeatDepth = topicKey.isEmpty
            ? 0
            : _repeatDepth(recentTopics, topicKey);
        final repeatedNewestTopicDepth = recentTopics.isEmpty
            ? 0
            : _repeatDepth(recentTopics, recentTopics.first);
        final intentPenalty = repetition
            ? switch (repeatDepth) {
                0 => 0.0,
                1 => 0.10,
                2 => 0.18,
                _ => 0.26,
              }
            : 0.0;
        final cooldownPenalty = repetition
            ? _behaviorCooldownPenalty(
                candidate: effectiveCandidate,
                thought: thought,
                behaviorKind: behaviorKind,
                sourceType: sourceType,
                intentKind: intentKind,
                intentPenalty: intentPenalty,
                feedback: recentFeedback ?? const [],
                recent: recentBehaviors,
                now: now,
              )
            : 0.0;
        final topicPenalty = repetition
            ? switch (topicRepeatDepth) {
                0 => 0.0,
                1 => 0.08,
                2 => 0.16,
                _ => 0.24,
              }
            : 0.0;
        final repetitionPenalty = intentPenalty + topicPenalty;
        final sourceRepetitionPenalty = repetition
            ? switch (sourceRepeatDepth) {
                0 => 0.0,
                1 => 0.04,
                2 => 0.08,
                _ => 0.12,
              }
            : 0.0;
        final rawWaitingData = waiting && !night
            ? _waitingBoost(
                candidate: effectiveCandidate,
                thought: thought,
                now: now,
                readySince: candidate.thoughtId == null
                    ? null
                    : readySinceByThoughtId[candidate.thoughtId!],
              )
            : const (value: 0.0, bucket: 'none');
        // Age must not turn an already repeated old topic back into the
        // strongest candidate. It may still win when it is the only option.
        final waitingData = topicRepeatDepth > 0
            ? const (value: 0.0, bucket: 'none')
            : rawWaitingData;
        final repeatedNewestDepth = recent.isEmpty
            ? 0
            : _repeatDepth(recent, recent.first);
        final repeatedSourceDepth = balanceSources.isEmpty
            ? 0
            : _repeatDepth(balanceSources, balanceSources.first);
        final diversityBoost = repetition && !night &&
                ((repeatedNewestDepth >= 2 && intentKind != recent.first) ||
                    (repeatedSourceDepth >= 2 &&
                        _balanceSource(sourceType) != balanceSources.first) ||
                    (repeatedNewestTopicDepth >= 2 &&
                        topicKey.isNotEmpty &&
                        topicKey != recentTopics.first))
            ? 0.04
            : 0.0;
        final freshCandidate = _isFreshCandidate(
          effectiveCandidate,
          sourceType: sourceType,
        );
        final freshnessBalanceBoost = repetition && !night &&
                visibleFreshShortfall > 0 &&
                freshCandidate
            ? (0.06 + visibleFreshShortfall * 0.04)
                .clamp(0.0, 0.18)
                .toDouble()
            : 0.0;
        final oldContextPenalty = repetition &&
                visibleFreshShortfall > 0 &&
                (sourceType == 'memory' || sourceType == 'user_history')
            ? (visibleFreshShortfall * 0.03)
                .clamp(0.0, 0.12)
                .toDouble()
            : 0.0;
        final actionLane = satisfactionLaneFor(
          behaviorKind: behaviorKind,
          action: effectiveCandidate.wantAction,
        );
        final opportunityBoost = repetition && !night
            ? _opportunityBoost(
                candidate: effectiveCandidate,
                lane: actionLane,
                lastSatisfiedAt: lastSatisfiedAtByLane[actionLane],
                ledgerStartedAt: satisfactionLedgerStartedAt,
                now: now,
              )
            : 0.0;
        final adjustedScore = (candidate.score -
                repetitionPenalty +
                -sourceRepetitionPenalty +
                -cooldownPenalty +
                -oldContextPenalty +
                waitingData.value +
                diversityBoost +
                freshnessBalanceBoost +
                opportunityBoost)
            .clamp(0.0, 1.0)
            .toDouble();
        final bucket = (repetitionPenalty > 0 ||
                    sourceRepetitionPenalty > 0) &&
                waitingData.value > 0
            ? 'mixed'
            : repetitionPenalty > 0
                ? repeatDepth >= 3
                    ? 'repeat_3_plus'
                    : 'repeat_$repeatDepth'
                : sourceRepetitionPenalty > 0
                    ? sourceRepeatDepth >= 3
                        ? 'source_repeat_3_plus'
                        : 'source_repeat_$sourceRepeatDepth'
                : waitingData.bucket;
        values.add(
          _ScoredIntent(
            original: candidate,
            adjusted: DesireIntent(
              drive: effectiveCandidate.drive,
              score: adjustedScore,
              reason: effectiveCandidate.reason,
              wantAction: effectiveCandidate.wantAction,
              thoughtId: effectiveCandidate.thoughtId,
              reasonSource: effectiveCandidate.reasonSource,
            ),
            sourceType: sourceType,
            intentKind: intentKind,
            repeatDepth: repeatDepth,
            repetitionPenalty: repetitionPenalty,
            waitingBoost: waitingData.value,
            adjustmentBucket: bucket,
            sourceRepeatDepth: sourceRepeatDepth,
            sourceRepetitionPenalty: sourceRepetitionPenalty,
            behaviorKind: behaviorKind,
            cooldownPenalty: cooldownPenalty,
            freshnessBalanceBoost: freshnessBalanceBoost,
            oldContextPenalty: oldContextPenalty,
            opportunityBoost: opportunityBoost,
          ),
        );
      }
      values.sort((a, b) {
        final byScore = b.adjusted.score.compareTo(a.adjusted.score);
        if (byScore != 0) return byScore;
        if (_isRest(a.adjusted) != _isRest(b.adjusted)) {
          return _isRest(a.adjusted) ? -1 : 1;
        }
        return candidates.indexOf(a.original).compareTo(
              candidates.indexOf(b.original),
            );
      });
      return values;
    }

    final repetitionOnly = score(repetition: true, waiting: false).first;
    final waitingOnly = score(repetition: false, waiting: true).first;
    final scored = score(repetition: true, waiting: true);
    final rawRestWinner = _isRest(rawWinner);
    final top = rawRestWinner
        ? scored.firstWhere((value) => identical(value.original, rawWinner))
        : scored.first;
    // All sources are scored. A second game must not give the same
    // interruption another ticket in the near-tie draw. Keep the strongest.
    var gameIncluded = false;
    bool oneGame(_ScoredIntent value) {
      if (!_gameStory(value.adjusted)) return true;
      if (gameIncluded) return false;
      gameIncluded = true;
      return true;
    }
    var samplePool = night || _isRest(top.adjusted)
        ? <_ScoredIntent>[top]
        : scored
            .where(
              (value) =>
                  !_isRest(value.adjusted) &&
                  value.adjusted.score >= 0.52 &&
                  top.adjusted.score - value.adjusted.score <= 0.08,
            )
            .where(oneGame)
            .take(4)
            .toList(growable: false);
    if (samplePool.isEmpty) samplePool = <_ScoredIntent>[top];
    final safeUnit = samplingUnit.clamp(0.0, 0.999999999).toDouble();
    final selected = _sampleNearTie(samplePool, safeUnit);
    final raw = scored.firstWhere(
      (value) => identical(value.original, rawWinner),
    );
    return ProactiveSelectionResult(
      intent: selected.adjusted,
      sourceType: selected.sourceType,
      intentKind: selected.intentKind,
      repeatDepth: selected.repeatDepth,
      repetitionPenalty: selected.repetitionPenalty,
      waitingBoost: selected.waitingBoost,
      adjustmentBucket: selected.adjustmentBucket,
      // Different offers can share an action and drive without a thought id.
      changedRawWinner: !identical(selected.original, rawWinner),
      repetitionChangedWinner: !identical(repetitionOnly.original, rawWinner),
      waitingChangedWinner: !identical(waitingOnly.original, rawWinner),
      rawSourceType: raw.sourceType,
      rawIntentKind: raw.intentKind,
      rawRepeatDepth: raw.repeatDepth,
      rawRepetitionPenalty: raw.repetitionPenalty,
      sourceRepeatDepth: selected.sourceRepeatDepth,
      sourceRepetitionPenalty: selected.sourceRepetitionPenalty,
      sampledNearTie: samplePool.length > 1 && !identical(selected, top),
      samplingCandidateCount: samplePool.length,
      samplingUnit: safeUnit,
      topAdjustedScore: top.adjusted.score,
      selectedAdjustedScore: selected.adjusted.score,
      selectedOriginalScore: selected.original.score,
      behaviorKind: selected.behaviorKind,
      cooldownPenalty: selected.cooldownPenalty,
      recentFreshCount: visibleFreshCount,
      recentVisibleCount: recentSources.length,
      freshnessShortfall: visibleFreshShortfall,
      freshnessBalanceBoost: selected.freshnessBalanceBoost,
      oldContextPenalty: selected.oldContextPenalty,
      opportunityBoost: selected.opportunityBoost,
    );
  }

  static bool _isRest(DesireIntent intent) =>
      intent.drive == DriveKey.fatigue || intent.wantAction == 'rest';

  // A game action can consume the heartbeat and incur another-play friction
  // without completing a step, let alone contacting the user.
  static const _gameAttempts = {
    'no_available_game': 'blocked',
    'invalid_game_choice': 'failed',
    'game_refused': 'blocked',
    'parameter_rejected': 'failed',
    'puzzle_question_not_delivered': 'failed',
  };

  static String gameOutcomeStatus(String state) {
    final attempt = _gameAttempts[state];
    if (attempt != null) return attempt;
    if (const {
      'not_due', 'no_continuation', 'waiting', 'action_in_progress', 'valley_occupied',
      'resume_checkpoint_missing', 'autonomous_session_already_active',
      'autonomous_session_complete', 'play_clock_changed', 'user_task_active',
    }.contains(state) || state.startsWith('continuation_')) return 'wait';
    if (state.endsWith('failed')) return 'failed';
    if (state.contains('not_authorized') || state.contains('missing') ||
        state == 'anti_addiction_locked') return 'blocked';
    return 'completed';
  }

  static String behaviorKindFor(
    DesireIntent intent, {
    String sourceType = '',
  }) {
    if (intent.wantAction == 'wait') {
      return 'wait';
    }
    if (intent.wantAction == 'discover_interest') {
      return 'public_web_discovery';
    }
    if (intent.wantAction == 'prepare_public_web_share' ||
        sourceType == 'public_web') {
      return 'public_web_share';
    }
    if (sourceType == 'mcp' &&
        (intent.wantAction == 'share_thought' ||
            intent.wantAction == 'wildcard_share') &&
        intent.reasonSource.toLowerCase().startsWith('mcp/cedar_game:')) {
      return 'game_share';
    }
    if (const <String>{
      'play_game',
      'play_game_session',
      'resume_game_session',
      'resume_game',
      'self_reset_and_resume',
    }.contains(intent.wantAction)) return 'play_game';
    if (intent.drive == DriveKey.fatigue || intent.wantAction == 'rest') {
      return 'rest';
    }
    return 'proactive_message';
  }

  /// +236 changed newly reviewed leisure threads from attachment to
  /// curiosity. Existing installs can still carry a strong pre-upgrade
  /// `self_drive/thread` Thought, so normalize it at the competition boundary
  /// instead of waiting days for lifecycle decay.
  static DesireIntent normalizeLegacyGameThreadIntent(
    DesireIntent intent, {
    CompanionThought? thought,
  }) {
    final legacyGameThread = thought?.source == 'self_drive/thread' &&
        isGameTopic(thought?.topicKey ?? '') &&
        intent.drive == DriveKey.attachment;
    if (!legacyGameThread) return intent;
    return DesireIntent(
      drive: DriveKey.curiosity,
      score: intent.score,
      reason: intent.reason,
      wantAction:
          intent.wantAction == 'reach_out' ? 'check_in' : intent.wantAction,
      thoughtId: intent.thoughtId,
      reasonSource: intent.reasonSource,
    );
  }

  static bool isGameTopic(String topicKey) =>
      canonicalTopic(topicKey).startsWith('game:');

  static bool _gameStory(DesireIntent intent) =>
      intent.reasonSource == 'fishbowl_share' ||
      intent.reasonSource.startsWith('valley-share:') ||
      (intent.reasonSource.startsWith('mcp/cedar_game:') &&
          (intent.wantAction == 'share_thought' || intent.wantAction == 'wildcard_share'));

  // The feedback and behavior windows have different lengths and can contain
  // unrelated actions. Only match an actual send in the leading social run.
  static bool _overlapsOtherShare(
    Map<String, Object?> event,
    List<ProactiveFeedback> feedback,
    DateTime now,
  ) {
    final source = (event['behavior_kind'], event['source_type']);
    if (source != ('game_share', 'mcp') &&
        source != ('proactive_message', 'valley_share') &&
        source != ('public_web_share', 'public_web')) return false;
    final start = event['started_at'];
    final end = event['finished_at'];
    if (start is! int || end is! int || end > now.millisecondsSinceEpoch) {
      return false;
    }
    for (final item in feedback.take(8)) {
      if (item.intentKind != 'social_share') break;
      final sent = item.sentAt.millisecondsSinceEpoch;
      if (sent < start || sent > end) continue;
      final topic = item.topicKey.trim().toLowerCase();
      if (topic.isNotEmpty &&
          sha256.convert(utf8.encode(topic)).toString() == event['topic_hash']) {
        return true;
      }
    }
    return false;
  }

  static double _behaviorCooldownPenalty({
    required DesireIntent candidate,
    required CompanionThought? thought,
    required String behaviorKind,
    required String sourceType,
    required String intentKind,
    required double intentPenalty,
    required List<ProactiveFeedback> feedback,
    required List<Map<String, Object?>> recent,
    required DateTime now,
  }) {
    if (behaviorKind == 'rest' || behaviorKind == 'wait') return 0;
    final topicKey = canonicalTopic(
      thought?.topicKey ?? '',
      reasonSource: candidate.reasonSource,
    );
    final topicHash = topicKey.isEmpty
        ? ''
        : sha256.convert(utf8.encode(topicKey)).toString();
    var penalty = 0.0;
    for (final event in recent) {
      final startedAt = DateTime.fromMillisecondsSinceEpoch(
        (event['started_at'] as num?)?.toInt() ?? 0,
      );
      final age = now.difference(startedAt);
      if (age.isNegative || age > const Duration(hours: 24)) continue;
      final previousBehavior = event['behavior_kind']?.toString() ?? '';
      final previousStatus = event['status']?.toString() ?? '';
      var previousIntent = event['intent_kind']?.toString() ?? '';
      final reason = event['reason_tag'];
      final repeatPlay = previousBehavior == 'play_game' && behaviorKind == 'play_game';
      final playRetry = repeatPlay && _gameAttempts[reason] == previousStatus;
      // A cooldown is evidence that an action really happened, not that it was
      // merely selected. Gate waits, unavailable tools, failures and rest must
      // not pretend that a topic was already handled.
      if ((previousStatus != 'completed' && !playRetry) ||
          previousBehavior == 'rest' ||
          previousBehavior == 'wait') {
        continue;
      }
      if (previousBehavior == 'play_game') {
        if (repeatPlay) {
          // Retain the previous pacing of another attempt, even on refusal.
          previousIntent = intentKind;
        } else if (const {'puzzle_ask', 'delivered', 'send_uncertain'}.contains(reason)) {
          // Puzzle help writes to private chat before notifying. A missing
          // notification does not undo that contact. Other shares have
          // their own game_share receipt and must not be inferred from play.
          previousIntent = 'social_share';
        } else if (previousIntent == 'play_game' || _gameAttempts.containsKey(reason) ||
            const {'played_one_step', 'game_query', 'guide_ready',
              'guide_refreshed', 'invitation_staged'}.contains(reason)) {
          // Pre-upgrade rows can say social_share even for local work.
          // Preserve ambiguous historical rows unless the result is known.
          continue;
        }
      }
      if (previousBehavior == 'public_web_discovery' &&
          behaviorKind == previousBehavior &&
          age < const Duration(minutes: 90)) {
        return 1.0;
      }
      if (previousBehavior == 'public_web_share' &&
          behaviorKind == previousBehavior &&
          age < const Duration(hours: 3)) {
        return 1.0;
      }
      if (previousBehavior == 'game_share' &&
          behaviorKind == previousBehavior &&
          age < const Duration(minutes: 90)) {
        return 1.0;
      }
      if (topicHash.isNotEmpty &&
          event['topic_hash'] == topicHash &&
          _sharesTopicCooldown(previousBehavior, behaviorKind) &&
          age < const Duration(hours: 6)) {
        return 1.0;
      }
      if (previousIntent == intentKind &&
          age < const Duration(minutes: 90)) {
        // Keep the larger of the two charges for this send. Another event
        // can still impose its full cooldown, regardless of iteration order.
        final overlaps = _gameStory(candidate) &&
            intentKind == 'social_share' &&
            intentPenalty > 0 &&
            _overlapsOtherShare(event, feedback, now);
        final remaining = overlaps ? 0.18 - intentPenalty : 0.18;
        if (remaining > penalty) penalty = remaining;
      }
      if ((event['source_type']?.toString() ?? '') == sourceType &&
          age < const Duration(minutes: 60)) {
        penalty = penalty < 0.10 ? 0.10 : penalty;
      }
    }
    return penalty;
  }

  static bool _sharesTopicCooldown(String previous, String current) {
    const userVisible = <String>{
      'proactive_message',
      'public_web_share',
      'game_share',
    };
    if (previous == 'public_web_discovery' ||
        current == 'public_web_discovery') {
      return previous == current;
    }
    return userVisible.contains(previous) && userVisible.contains(current);
  }

  static _ScoredIntent _sampleNearTie(
    List<_ScoredIntent> values,
    double unit,
  ) {
    if (values.length <= 1) return values.first;
    final floor = values.last.adjusted.score;
    final weights = values
        .map(
          (value) => (0.5 +
                  ((value.adjusted.score - floor) / 0.08)
                      .clamp(0.0, 1.0))
              .toDouble(),
        )
        .toList(growable: false);
    final total = weights.fold<double>(0.0, (sum, value) => sum + value);
    var cursor = unit * total;
    for (var i = 0; i < values.length; i++) {
      cursor -= weights[i];
      if (cursor < 0) return values[i];
    }
    return values.last;
  }

  static String sourceTypeFor({
    CompanionThought? thought,
    required String reasonSource,
  }) {
    final source = (thought?.source ?? reasonSource).trim().toLowerCase();
    if (thought == null) {
      if (source.startsWith('valley-share:')) return 'valley_share';
      if (source.startsWith('creative_share:')) return 'creative_share';
      if (source.startsWith('qq_group_share:')) return 'qq_group_share';
    }
    if (source.startsWith('public_web_candidate:') ||
        source.startsWith('public_web_pending:')) {
      return 'public_web';
    }
    if (source.startsWith('mcp/') || source.startsWith('mcp:')) return 'mcp';
    if (source.startsWith('screen_observation') ||
        source.startsWith('screen/')) {
      return 'screen_observation';
    }
    final provenance = thought?.provenance ??
        ThoughtProvenancePolicy.fromSource(reasonSource);
    return switch (provenance) {
      ThoughtProvenance.realUserMessage => 'user_history',
      ThoughtProvenance.awareness => 'awareness',
      ThoughtProvenance.memory => 'memory',
      ThoughtProvenance.selfExperience => 'self_experience',
      ThoughtProvenance.inference => 'inference',
      ThoughtProvenance.publicWebCandidate => 'public_web',
      ThoughtProvenance.internal => source == 'drive_state'
          ? 'drive_state'
          : 'internal',
    };
  }

  // The fine-grained source is used for same-source friction. Keep existing
  // diversity and freshness balances so a new label grants no extra boost.
  static String _balanceSource(String source) =>
      const {'creative_share', 'qq_group_share', 'valley_share'}.contains(source) ? 'internal' : source;

  static bool _isFreshSource(String sourceType) => const {
        'public_web',
        'awareness',
        'self_experience',
        'internal',
        'inference',
        'mcp',
        'screen_observation',
      }.contains(sourceType);

  static bool _isFreshCandidate(
    DesireIntent candidate, {
    required String sourceType,
  }) {
    if (candidate.wantAction == 'discover_interest' ||
        candidate.wantAction == 'prepare_public_web_share') {
      return true;
    }
    return _isFreshSource(_balanceSource(sourceType));
  }

  static int _repeatDepth(List<String> recent, String intentKind) {
    var count = 0;
    for (final item in recent) {
      if (item != intentKind) break;
      count++;
    }
    return count;
  }

  static String satisfactionLaneFor({
    required String behaviorKind,
    required String action,
  }) {
    if (behaviorKind == 'proactive_message') return action;
    return behaviorKind;
  }

  static String canonicalTopic(
    String topicKey, {
    String reasonSource = '',
  }) {
    final topic = topicKey.trim().toLowerCase();
    final source = reasonSource.trim().toLowerCase();
    String normalizeGame(String raw) {
      final value = raw
          .split(':')
          .first
          .trim()
          .replaceAll(RegExp(r'[^a-z0-9_\-\u4e00-\u9fff]+'), '_');
      const aliases = <String, String>{
        '钓鱼': 'fishing',
        '鱼塘': 'fishing',
        '瓶中生态': 'bottle_ecosystem',
        '生态瓶': 'bottle_ecosystem',
      };
      return aliases[value] ?? value;
    }

    if (source.startsWith('valley-share:')) return source;
    if (source.startsWith('mcp/cedar_game:')) {
      final game = normalizeGame(source.substring('mcp/cedar_game:'.length));
      if (game.isNotEmpty && game != 'desire') return 'game:$game';
    }
    if (topic.startsWith('cedar_game:')) {
      final game = normalizeGame(topic.substring('cedar_game:'.length));
      if (game.isNotEmpty) return 'game:$game';
    }
    if (topic.startsWith('shared.activity.')) {
      final game = normalizeGame(topic.substring('shared.activity.'.length));
      if (game.isNotEmpty) return 'game:$game';
    }
    if (const <String>{'钓鱼', '鱼塘', 'fishing'}.contains(topic)) {
      return 'game:fishing';
    }
    if (const <String>{'瓶中生态', '生态瓶', 'bottle_ecosystem'}.contains(topic)) {
      return 'game:bottle_ecosystem';
    }
    return topic;
  }

  static double _opportunityBoost({
    required DesireIntent candidate,
    required String lane,
    required DateTime? lastSatisfiedAt,
    required DateTime? ledgerStartedAt,
    required DateTime now,
  }) {
    if (candidate.score < 0.48 || lane == 'rest' || lane == 'wait') return 0;
    final anchor = lastSatisfiedAt ?? ledgerStartedAt;
    if (anchor == null || anchor.isAfter(now)) return 0;
    final age = now.difference(anchor);
    if (age >= const Duration(hours: 72)) return 0.06;
    if (age >= const Duration(hours: 24)) return 0.04;
    if (age >= const Duration(hours: 12)) return 0.02;
    return 0;
  }

  static ({double value, String bucket}) _waitingBoost({
    required DesireIntent candidate,
    required CompanionThought? thought,
    required DateTime now,
    DateTime? readySince,
  }) {
    final kind = ProactivePresentationPolicy.classify(intent: candidate);
    final shareLike = kind.key == 'share_thought' ||
        kind.key == 'social_share' ||
        candidate.wantAction == 'wildcard_share';
    if (!shareLike || thought == null) {
      return (value: 0.0, bucket: 'none');
    }
    final anchor = readySince ?? thought.lastFedAt ?? thought.bornAt;
    final age = now.difference(anchor);
    if (age >= const Duration(hours: 24)) {
      return (value: 0.16, bucket: 'wait_24h_plus');
    }
    if (age >= const Duration(hours: 12)) {
      return (value: 0.13, bucket: 'wait_12h');
    }
    if (age >= const Duration(hours: 4)) {
      return (value: 0.08, bucket: 'wait_4h');
    }
    if (age >= const Duration(minutes: 90)) {
      return (value: 0.04, bucket: 'wait_90m');
    }
    return (value: 0.0, bucket: 'none');
  }
}
