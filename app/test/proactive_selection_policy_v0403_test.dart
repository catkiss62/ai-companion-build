import 'package:ai_companion_localfirst/core/desire/desire_core_policy.dart';
import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:ai_companion_localfirst/core/desire/proactive_selection_policy.dart';
import 'package:ai_companion_localfirst/core/diagnostics/proactive_policy_telemetry.dart';
import 'package:ai_companion_localfirst/core/models/desire_state.dart';
import 'package:ai_companion_localfirst/core/models/thought.dart';
import 'package:flutter_test/flutter_test.dart';

CompanionThought thought({
  required String id,
  required DriveKey drive,
  required String source,
  double strength = 0.65,
  DateTime? bornAt,
  String topicKey = '',
}) {
  final at = bornAt ?? DateTime.utc(2026, 8, 28, 8);
  return CompanionThought(
    id: id,
    text: 'bounded thought data for $id',
    driveKey: drive.name,
    kind: 'flit',
    strength: strength,
    bornAt: at,
    updatedAt: at,
    lastFedAt: at,
    source: source,
    topicKey: topicKey,
  );
}

DesireIntent intent({
  required DriveKey drive,
  required double score,
  required String action,
  CompanionThought? thought,
}) =>
    DesireIntent(
      drive: drive,
      score: score,
      reason: thought?.text ?? 'drive tendency',
      wantAction: action,
      thoughtId: thought?.id,
      reasonSource: thought?.source ?? 'drive_state',
    );

void main() {
  final now = DateTime.utc(2026, 8, 29, 8);

  test('R29.7.18 recognize old game-only results while preserving contacts and uncertain receipts', () {
    const offer = DesireIntent(drive: DriveKey.social, score: .69, reason: '岛上经历',
        wantAction: 'share_thought', reasonSource: 'fishbowl_share');
    double after(String reason, {String kind = 'social_share', int minutes = 30}) =>
        ProactiveSelectionPolicy.select(candidates: const [offer], thoughtsById: const {}, now: now,
          recentBehaviors: [{
            'behavior_kind': 'play_game', 'source_type': 'mcp', 'status': 'completed',
            'intent_kind': kind, 'reason_tag': reason,
            'started_at': now.subtract(Duration(minutes: minutes)).millisecondsSinceEpoch,
          }])!.intent.score;
    for (final tag in ['no_available_game', 'invalid_game_choice', 'played_one_step', 'guide_ready',
      'game_refused', 'invitation_staged', 'puzzle_question_not_delivered']) {
      expect(after(tag), closeTo(.69, .0001), reason: tag);
    }
    for (final tag in ['puzzle_ask', 'delivered', 'send_uncertain']) {
      for (final kind in ['social_share', 'play_game']) {
        expect(after(tag, kind: kind), closeTo(.51, .0001), reason: tag);
        expect(after(tag, kind: kind, minutes: 90), closeTo(.69, .0001), reason: tag);
      }
    }
    expect(after('unclassified_legacy_result'), closeTo(.51, .0001));
    expect(after(''), closeTo(.51, .0001));
  });

  test('R29.7.18 play, resume and reset are separate from a real game share', () {
    for (final action in ['play_game', 'play_game_session', 'resume_game_session',
      'resume_game', 'self_reset_and_resume', 'share_thought', 'wildcard_share']) {
      final choice = ProactiveSelectionPolicy.select(candidates: [
        DesireIntent(drive: DriveKey.curiosity, score: .75, reason: '活动',
            wantAction: action, reasonSource: 'mcp/cedar_game:fishing'),
      ], thoughtsById: const {}, now: now)!;
      final share = action == 'share_thought' || action == 'wildcard_share';
      expect(choice.behaviorKind, share ? 'game_share' : 'play_game');
      expect(choice.recordedIntentKind, share ? 'social_share' : 'play_game');
    }
  });

  test('R29.7.16 no offer is not a decision to wait', () {
    expect(ProactiveSelectionPolicy.select(candidates: const [], thoughtsById: const {}, now: now), isNull);
    final waiting = ProactiveSelectionPolicy.select(
        candidates: [intent(drive: DriveKey.curiosity, score: .75, action: 'wait')],
        thoughtsById: const {}, now: now);
    expect(waiting?.behaviorKind, 'wait');
  });

  test('R29.7.16 rest compares against all offers in either order', () {
    for (final source in ['fishbowl_share', 'creative_share:w']) {
      final offer = DesireIntent(drive: source == 'fishbowl_share' ? DriveKey.social : DriveKey.curiosity,
          score: .76, reason: '候选', wantAction: 'share_thought', reasonSource: source);
      for (final score in [.573, .76, .80]) {
        final rest = intent(drive: DriveKey.fatigue, action: 'rest', score: score);
        for (final candidates in [[rest, offer], [offer, rest]]) {
          final result = ProactiveSelectionPolicy.select(
              candidates: candidates, thoughtsById: const {}, samplingUnit: .999, now: now)!;
          expect(result.intent.reasonSource, score < .76 ? source : 'drive_state');
          expect(result.rawSourceType, result.sourceType);
          expect(result.changedRawWinner, isFalse);
          expect(result.samplingCandidateCount, 1);
        }
      }
    }
  });

  test('R29.7.16 a stronger offer can still lose to rest after the existing cooldown', () {
    final rest = intent(drive: DriveKey.fatigue, action: 'rest', score: .573);
    const offer = DesireIntent(drive: DriveKey.social, score: .76,
        reason: '岛上经历', wantAction: 'share_thought', reasonSource: 'fishbowl_share');
    for (final candidates in [[rest, offer], [offer, rest]]) {
      final result = ProactiveSelectionPolicy.select(
          candidates: candidates, thoughtsById: const {}, now: now, recentIntentKinds: const ['social_share'],
          recentBehaviors: [{
            'behavior_kind': 'play_game', 'status': 'completed', 'intent_kind': 'social_share',
            'started_at': now.subtract(const Duration(minutes: 12)).millisecondsSinceEpoch,
          }])!;
      expect(result.intent.wantAction, 'rest');
      expect(result.rawIntentKind, 'social_share');
      expect(result.changedRawWinner, isTrue);
      expect(result.repetitionHintFor(result.intentKind), isEmpty);
      expect(result.samplingCandidateCount, 1);
    }
  });

  test('R29.7.16 works and group experiences share general pacing but have distinct origins', () {
    DesireIntent offer(String source) => DesireIntent(drive: DriveKey.curiosity, score: .54,
        reason: '已核对的分享', wantAction: 'share_thought', reasonSource: source);
    const work = 'creative_share:first';
    const group = 'qq_group_share:item';
    final previous = ProactiveSelectionPolicy.sourceTypeFor(reasonSource: work);
    expect(previous, 'creative_share');
    expect(ProactivePolicyTelemetry.safeSourceType(previous), previous);
    expect(ProactivePolicyTelemetry.safeSourceType(group), 'none');
    ProactiveSelectionResult rank(List<String> sources, {int minutes = 40,
        String status = 'completed', int count = 1}) => ProactiveSelectionPolicy.select(
          candidates: sources.map(offer).toList(), thoughtsById: const {}, now: now,
          recentIntentKinds: status == 'completed' ? List.filled(count, 'curiosity') : const [],
          recentSourceTypes: status == 'completed' ? List.filled(count, previous) : const [],
          recentBehaviors: [{
            'behavior_kind': 'proactive_message', 'status': status, 'intent_kind': 'curiosity',
            'source_type': previous,
            'started_at': now.subtract(Duration(minutes: minutes)).millisecondsSinceEpoch,
          }],
        )!;
    final qq = rank([group]);
    expect(qq.sourceType, 'qq_group_share');
    expect(ProactivePolicyTelemetry.safeSourceType(qq.sourceType), qq.sourceType);
    expect(qq.repeatDepth, 1);
    expect(qq.sourceRepeatDepth, 0);
    expect(qq.sourceRepetitionPenalty, 0);
    expect(qq.repetitionPenalty, closeTo(.10, .0001));
    expect(qq.cooldownPenalty, closeTo(.18, .0001));
    expect(qq.intent.score, closeTo(.26, .0001));
    expect(qq.repetitionHintFor(qq.intentKind), contains('1 次'));
    expect(qq.repetitionHintFor('followup'), isEmpty);
    expect(rank([group], minutes: 120).intent.score, closeTo(.44, .0001));
    expect(rank([group], count: 2).intent.score, closeTo(.18, .0001));
    for (final source in [work, 'creative_share:another']) {
      final sameSource = rank([source]);
      expect(sameSource.sourceRepeatDepth, 1);
      expect(sameSource.intent.score, closeTo(.22, .0001));
    }
    final changed = rank([work, group]);
    expect(changed.intent.reasonSource, group);
    expect(changed.changedRawWinner, isTrue);
    final afterWeb = ProactiveSelectionPolicy.select(
        candidates: [offer(group)], thoughtsById: const {}, now: now,
        recentSourceTypes: const ['public_web'], recentIntentKinds: const ['social_share'],
        recentBehaviors: [{
          'behavior_kind': 'public_web_share', 'status': 'completed',
          'source_type': 'public_web', 'intent_kind': 'social_share',
          'started_at': now.subtract(const Duration(minutes: 40)).millisecondsSinceEpoch,
        }])!;
    expect(afterWeb.intent.score, closeTo(.54, .0001));
    expect(afterWeb.repetitionHintFor(afterWeb.intentKind), isEmpty);
    for (final status in ['selected', 'wait', 'blocked', 'failed']) {
      final untouched = rank([group], status: status);
      expect(untouched.intent.score, closeTo(.54, .0001));
      expect(untouched.repetitionHintFor(untouched.intentKind), isEmpty);
    }
  });

  test('consecutive miss-you is downranked but a real share may win', () {
    final attachment = thought(
      id: 'attachment',
      drive: DriveKey.attachment,
      source: 'internal',
    );
    final reflection = thought(
      id: 'reflection',
      drive: DriveKey.reflection,
      source: 'self_drive/memory',
      bornAt: now.subtract(const Duration(hours: 5)),
    );
    final result = ProactiveSelectionPolicy.select(
      candidates: [
        intent(
          drive: DriveKey.attachment,
          score: 0.78,
          action: 'reach_out',
          thought: attachment,
        ),
        intent(
          drive: DriveKey.reflection,
          score: 0.68,
          action: 'share_thought',
          thought: reflection,
        ),
      ],
      thoughtsById: {
        attachment.id: attachment,
        reflection.id: reflection,
      },
      recentIntentKinds: const ['miss_you', 'miss_you'],
      now: now,
    );

    expect(result, isNotNull);
    expect(result!.intent.thoughtId, reflection.id);
    expect(result.repetitionHintFor(result.intentKind), isEmpty);
    expect(result.sourceType, 'memory');
    expect(result.intentKind, 'followup');
    expect(result.repetitionChangedWinner, isTrue);
    expect(result.changedRawWinner, isTrue);
  });

  test('repeated topic key is downranked even when its label changes', () {
    final repeated = thought(
      id: 'repeated-topic',
      drive: DriveKey.reflection,
      source: 'internal',
      topicKey: 'old.loop',
    );
    final fresh = thought(
      id: 'fresh-topic',
      drive: DriveKey.curiosity,
      source: 'internal',
      topicKey: 'new.topic',
    );
    final result = ProactiveSelectionPolicy.select(
      candidates: [
        intent(drive: DriveKey.reflection, score: 0.75, action: 'share_thought', thought: repeated),
        intent(drive: DriveKey.curiosity, score: 0.68, action: 'ask_user', thought: fresh),
      ],
      thoughtsById: {repeated.id: repeated, fresh.id: fresh},
      recentIntentKinds: const ['curiosity'],
      recentTopicKeys: const ['old.loop', 'old.loop'],
      now: now,
    );

    expect(result, isNotNull);
    expect(result!.intent.thoughtId, fresh.id);
  });

  test('repetition is friction rather than a ban when no alternative exists', () {
    final attachment = thought(
      id: 'attachment-only',
      drive: DriveKey.attachment,
      source: 'internal',
    );
    final result = ProactiveSelectionPolicy.select(
      candidates: [
        intent(
          drive: DriveKey.attachment,
          score: 0.82,
          action: 'reach_out',
          thought: attachment,
        ),
      ],
      thoughtsById: {attachment.id: attachment},
      recentIntentKinds: const ['miss_you', 'miss_you', 'miss_you'],
      now: now,
    )!;

    expect(result.intent.thoughtId, attachment.id);
    expect(result.repeatDepth, 3);
    expect(result.repetitionPenalty, 0.26);
    expect(result.intent.score, closeTo(0.56, 0.0001));
  });

  test('an old ready web thought gets bounded opportunity without bypass', () {
    final attachment = thought(
      id: 'ordinary',
      drive: DriveKey.attachment,
      source: 'internal',
    );
    final web = thought(
      id: 'web',
      drive: DriveKey.curiosity,
      source: 'public_web_candidate:candidate-1',
      bornAt: now.subtract(const Duration(days: 2)),
    );
    final result = ProactiveSelectionPolicy.select(
      candidates: [
        intent(
          drive: DriveKey.attachment,
          score: 0.70,
          action: 'reach_out',
          thought: attachment,
        ),
        intent(
          drive: DriveKey.curiosity,
          score: 0.58,
          action: 'check_in',
          thought: web,
        ),
      ],
      thoughtsById: {attachment.id: attachment, web.id: web},
      recentIntentKinds: const [],
      readySinceByThoughtId: {
        web.id: now.subtract(const Duration(hours: 25)),
      },
      now: now,
    )!;

    expect(result.intent.thoughtId, web.id);
    expect(result.sourceType, 'public_web');
    expect(result.intentKind, 'social_share');
    expect(result.waitingBoost, 0.16);
    expect(result.intent.score, closeTo(0.74, 0.0001));
    expect(result.intent.score, lessThanOrEqualTo(1.0));
  });

  test('source classification is ready for internal, screen and future MCP', () {
    final cases = <String, String>{
      'self_drive/memory': 'memory',
      'self_reflection_run:abc': 'self_experience',
      'awareness/current_app': 'awareness',
      'screen_observation:abc': 'screen_observation',
      'inference/local': 'inference',
      'public_web_candidate:abc': 'public_web',
      'mcp/calendar': 'mcp',
      'internal': 'internal',
    };
    for (final entry in cases.entries) {
      expect(
        ProactiveSelectionPolicy.sourceTypeFor(
          thought: null,
          reasonSource: entry.key,
        ),
        entry.value,
      );
    }
  });

  test('fresh source is promoted when visible history is below half fresh', () {
    final memory = thought(
      id: 'old-memory-topic',
      drive: DriveKey.reflection,
      source: 'self_drive/memory',
      bornAt: now,
    );
    final awareness = thought(
      id: 'fresh-awareness-topic',
      drive: DriveKey.curiosity,
      source: 'perception/awareness',
      bornAt: now,
    );
    final result = ProactiveSelectionPolicy.select(
      candidates: [
        intent(
          drive: DriveKey.reflection,
          score: 0.72,
          action: 'share_thought',
          thought: memory,
        ),
        intent(
          drive: DriveKey.curiosity,
          score: 0.64,
          action: 'ask_user',
          thought: awareness,
        ),
      ],
      thoughtsById: {memory.id: memory, awareness.id: awareness},
      recentIntentKinds: const [],
      recentSourceTypes: const [
        'user_history',
        'memory',
        'user_history',
        'memory',
      ],
      now: now,
    )!;

    expect(result.intent.thoughtId, awareness.id);
    expect(result.recentFreshCount, 0);
    expect(result.recentVisibleCount, 4);
    expect(result.freshnessShortfall, 2);
    expect(result.freshnessBalanceBoost, closeTo(0.14, 0.0001));
    expect(result.oldContextPenalty, 0);
  });

  test('balanced visible history does not force a weaker fresh source', () {
    final memory = thought(
      id: 'balanced-memory-topic',
      drive: DriveKey.reflection,
      source: 'self_drive/memory',
    );
    final awareness = thought(
      id: 'balanced-awareness-topic',
      drive: DriveKey.curiosity,
      source: 'perception/awareness',
    );
    final result = ProactiveSelectionPolicy.select(
      candidates: [
        intent(
          drive: DriveKey.reflection,
          score: 0.72,
          action: 'share_thought',
          thought: memory,
        ),
        intent(
          drive: DriveKey.curiosity,
          score: 0.60,
          action: 'ask_user',
          thought: awareness,
        ),
      ],
      thoughtsById: {memory.id: memory, awareness.id: awareness},
      recentIntentKinds: const [],
      recentSourceTypes: const [
        'public_web',
        'memory',
        'awareness',
        'user_history',
      ],
      now: now,
    )!;

    expect(result.intent.thoughtId, memory.id);
    expect(result.freshnessShortfall, 0);
    expect(result.freshnessBalanceBoost, 0);
  });

  test('optional expansion preserves same-drive alternative Thoughts', () {
    final first = thought(
      id: 'first',
      drive: DriveKey.reflection,
      source: 'self_drive/memory',
      strength: 0.78,
    );
    final second = thought(
      id: 'second',
      drive: DriveKey.reflection,
      source: 'awareness/current_app',
      strength: 0.62,
    );
    final drives = <DriveKey, double>{
      for (final drive in DriveKey.values) drive: 0.30,
    };
    drives[DriveKey.reflection] = 0.58;
    final candidates = DesireCorePolicy.candidates(
      drives: drives,
      refractoryUntil: const {},
      thoughts: [first, second],
      now: now,
      includeThoughtAlternatives: true,
      wildcardAllowed: false,
    );
    final reflectionIds = candidates
        .where((candidate) => candidate.drive == DriveKey.reflection)
        .map((candidate) => candidate.thoughtId)
        .toSet();
    expect(reflectionIds, containsAll(<String?>{first.id, second.id}));
  });

  test('policy telemetry collapses arbitrary content into fixed enums', () {
    expect(ProactivePolicyTelemetry.safeSourceType('memory'), 'memory');
    expect(ProactivePolicyTelemetry.safeSourceType('Edge browser'), 'none');
    expect(ProactivePolicyTelemetry.safeOutcome('sent'), 'sent');
    expect(
      ProactivePolicyTelemetry.safeOutcome('fresh_source_promoted'),
      'fresh_source_promoted',
    );
    expect(ProactivePolicyTelemetry.safeOutcome('raw model text'), 'failed');
    expect(
      ProactivePolicyTelemetry.appSourceType(
        'accessibility_interactive_window',
      ),
      'accessibility',
    );
    expect(
      ProactivePolicyTelemetry.appSourceType('usage_stats_fallback'),
      'usage_stats',
    );
  });

  test('bounded sampling varies only among genuinely near candidates', () {
    final memory = thought(
      id: 'memory-near',
      drive: DriveKey.reflection,
      source: 'self_drive/memory',
      bornAt: now,
    );
    final awareness = thought(
      id: 'awareness-near',
      drive: DriveKey.curiosity,
      source: 'perception/awareness',
      bornAt: now,
    );
    ProactiveSelectionResult pick(double unit) =>
        ProactiveSelectionPolicy.select(
          candidates: [
            intent(
              drive: DriveKey.reflection,
              score: 0.68,
              action: 'share_thought',
              thought: memory,
            ),
            intent(
              drive: DriveKey.curiosity,
              score: 0.65,
              action: 'check_in',
              thought: awareness,
            ),
          ],
          thoughtsById: {memory.id: memory, awareness.id: awareness},
          recentIntentKinds: const [],
          now: now,
          samplingUnit: unit,
        )!;

    final lowRoll = pick(0.0);
    final sameLowRoll = pick(0.0);
    final highRoll = pick(0.999);
    expect(lowRoll.intent.thoughtId, sameLowRoll.intent.thoughtId);
    expect(lowRoll.intent.thoughtId, memory.id);
    expect(highRoll.intent.thoughtId, awareness.id);
    expect(highRoll.sampledNearTie, isTrue);
    expect(highRoll.samplingCandidateCount, 2);
  });

  test('sampling cannot promote a clearly weaker candidate or override rest', () {
    final strong = thought(
      id: 'strong',
      drive: DriveKey.reflection,
      source: 'self_drive/memory',
    );
    final weak = thought(
      id: 'weak',
      drive: DriveKey.curiosity,
      source: 'perception/awareness',
    );
    final clearWinner = ProactiveSelectionPolicy.select(
      candidates: [
        intent(
          drive: DriveKey.reflection,
          score: 0.74,
          action: 'share_thought',
          thought: strong,
        ),
        intent(
          drive: DriveKey.curiosity,
          score: 0.60,
          action: 'check_in',
          thought: weak,
        ),
      ],
      thoughtsById: {strong.id: strong, weak.id: weak},
      recentIntentKinds: const [],
      now: now,
      samplingUnit: 0.999,
    )!;
    expect(clearWinner.intent.thoughtId, strong.id);
    expect(clearWinner.samplingCandidateCount, 1);

    final rest = ProactiveSelectionPolicy.select(
      candidates: [
        intent(
          drive: DriveKey.fatigue,
          score: 0.73,
          action: 'rest',
        ),
        intent(
          drive: DriveKey.reflection,
          score: 0.70,
          action: 'share_thought',
          thought: strong,
        ),
      ],
      thoughtsById: {strong.id: strong},
      recentIntentKinds: const [],
      now: now,
      samplingUnit: 0.999,
    )!;
    expect(rest.intent.drive, DriveKey.fatigue);
    expect(rest.samplingCandidateCount, 1);
  });

  test('repeating one evidence source gives a different source room to win', () {
    final awareness = thought(
      id: 'awareness-repeat',
      drive: DriveKey.curiosity,
      source: 'perception/awareness',
    );
    final memory = thought(
      id: 'memory-alternative',
      drive: DriveKey.reflection,
      source: 'self_drive/memory',
    );
    final result = ProactiveSelectionPolicy.select(
      candidates: [
        intent(
          drive: DriveKey.curiosity,
          score: 0.70,
          action: 'check_in',
          thought: awareness,
        ),
        intent(
          drive: DriveKey.reflection,
          score: 0.66,
          action: 'share_thought',
          thought: memory,
        ),
      ],
      thoughtsById: {awareness.id: awareness, memory.id: memory},
      recentIntentKinds: const [],
      recentSourceTypes: const ['awareness', 'awareness', 'awareness'],
      now: now,
      samplingUnit: 0.0,
    )!;
    expect(result.intent.thoughtId, memory.id);
    expect(result.sourceType, 'memory');
  });
}
