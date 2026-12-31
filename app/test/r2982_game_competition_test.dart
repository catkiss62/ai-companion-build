import 'dart:convert';

import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:ai_companion_localfirst/core/desire/proactive_selection_policy.dart';
import 'package:ai_companion_localfirst/core/diagnostics/proactive_policy_telemetry.dart';
import 'package:ai_companion_localfirst/core/grounding/operational_claim_grounding_guard.dart';
import 'package:ai_companion_localfirst/core/models/desire_state.dart';
import 'package:ai_companion_localfirst/core/models/proactive_feedback.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime(2026, 12, 31, 14);
  DesireIntent share(String source, double score) => DesireIntent(
    drive: DriveKey.social, score: score, reason: '候选', wantAction: 'share_thought',
    reasonSource: source,
  );
  final island = share('fishbowl_share', .71);
  final valley = share('valley-share:aabb', .73);
  final cedar = share('mcp/cedar_game:fishing:cast', .70);
  final other = share('drive_state', .69);
  const rest = DesireIntent(
    drive: DriveKey.fatigue, score: .9, reason: '休息', wantAction: 'rest',
  );
  ProactiveSelectionResult rank(List<DesireIntent> choices, [double unit = 0]) =>
      ProactiveSelectionPolicy.select(
        candidates: choices, thoughtsById: const {}, now: now, samplingUnit: unit,
      )!;

  test('one game slot after scoring, unrelated candidates and rest survive', () {
    final all = [island, valley, cedar, other];
    expect(rank(all).samplingCandidateCount, 2);
    expect(rank(all).sourceType, 'valley_share');
    expect(rank(all).intentKind, 'social_share');
    expect(rank(all, .9999).intent.reasonSource, other.reasonSource);
    expect(rank([island, cedar, valley]).samplingCandidateCount, 1);
    expect(rank([...all, rest]).intent.wantAction, 'rest');
    expect(rank([island, valley, share(cedar.reasonSource, .83)]).sourceType, 'mcp');
    expect(ProactivePolicyTelemetry.safeSourceType('valley_share'), 'valley_share');
    expect(ProactivePolicyTelemetry.safeOutcome('nominated'), 'nominated');
  });

  test('an identical social send contributes only the larger cross-source penalty', () {
    final at = now.subtract(const Duration(minutes: 40));
    const key = 'game:fishing';
    double total(String topic) {
      final r = ProactiveSelectionPolicy.select(
        candidates: [valley], thoughtsById: const {}, now: now,
        recentFeedback: [ProactiveFeedback(id:'a', proactiveMessageId:'one',
          sentAt:at, createdAt:at, intentKind:'social_share', topicKey:topic)],
        recentBehaviors: [{
          'behavior_kind':'game_share','source_type':'mcp','intent_kind':'social_share',
          'started_at':at.millisecondsSinceEpoch-1000,'finished_at':at.millisecondsSinceEpoch+1000,
          'topic_hash':sha256.convert(utf8.encode(key)).toString(),'status':'completed',
        }],
      )!;
      return r.repetitionPenalty + r.cooldownPenalty;
    }
    expect(total(key), closeTo(.18, .0001));
    expect(total('different'), closeTo(.28, .0001));
  });

  test('only a matching saved catch supports a fishing claim, never live play', () {
    bool supported(String text, {String? species}) =>
        OperationalClaimGroundingGuard.evaluate(text:text,savedValleyCatch:species).allowed;
    expect(supported('在拉拉米山谷钓了一条鲫鱼。'), isFalse);
    expect(supported('在拉拉米山谷钓了一条鲫鱼。', species:'鲫鱼'), isTrue);
    expect(supported('在游戏厅钓了一条鲫鱼。', species:'鲫鱼'), isFalse);
    expect(supported('在拉拉米山谷钓了一条草鱼。', species:'鲫鱼'), isFalse);
    expect(supported('刚才钓了一条鲫鱼。', species:'鲫鱼'), isFalse);
    expect(supported('钓了一条鲫鱼。游戏里通关了。', species:'鲫鱼'), isFalse);
    expect(supported('我正在钓鱼。', species:'鲫鱼'), isFalse);
  });
}
