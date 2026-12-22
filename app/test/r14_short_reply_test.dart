import 'package:ai_companion_localfirst/core/wishes/companion_wish.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_engine.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_review_material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final at = DateTime(2026, 12, 22, 9);
  CompanionWish wish(String id, String topic) => CompanionWish(
      id: id, goal: '我想一起玩$topic', reason: '之前说好了',
      route: 'user', criterion: '一起玩一次$topic', completionKind: 'shared_play',
      createdAt: at, updatedAt: at);
  final target = wish('w', '数字谜题');
  CompanionWish review(String answer, {String state = 'paused', String? original,
      String ask = '要一起玩数字谜题吗？', bool adjacent = true,
      bool quoted = false, bool ambiguous = false, bool truncated = false,
      bool checkMaterial = true}) {
    final items = [target, if (ambiguous) wish('b', '井字棋')];
    final evidence = [
      WishEvidence(id: 'chat:q', kind: 'assistant_text', text: ask,
          at: at.add(const Duration(seconds: 1)), truncated: truncated),
      WishEvidence(id: 'chat:u', kind: 'user_text', text: original ?? answer,
          at: at.add(const Duration(seconds: 2)), ownSpeechOnly: quoted,
          proposalIds: adjacent ? const ['chat:q'] : const []),
    ];
    final payload = <String, dynamic>{'updates': [
      {'id':'w', 'state':state, 'quote':answer, 'confidence':.98,
       'same_target':true, 'observed':true, 'evidence_id':'chat:u',
       'progress':'用户回应了数字谜题的邀请', 'wish_quote':'数字谜题'},
      if (ambiguous) {'id':'b','state':'unchanged','reason_code':'target_ambiguous','evidence_ids':[]},
    ]};
    if (checkMaterial) {
      expect(WishReviewMaterial.responseError(items, payload, {'chat:q','chat:u'}), isNull);
    }
    return WishPolicy.apply(wishes: items, evidence: evidence, payload: payload,
        now: at.add(const Duration(minutes: 1)), canGenerate: false, catalogIds: {},
        candidateGroups: WishReviewMaterial.candidates(items,evidence,{})).first;
  }
  test('a short refusal keeps both adjacent sources and never becomes a permanent decision', () {
    for (final answer in ['不玩', '算了', '算了。']) {
      final result = review(answer);
      expect(result.state, 'paused');
      expect(result.manualHold, isTrue);
      expect(result.evidenceQuote, answer);
      expect(result.evidenceIds, containsAll(['chat:q','chat:u']));
    }
    expect(review('算了', state: 'abandoned').state, 'paused');
    expect(review('今天不玩了', adjacent: false).state, 'paused');
  });
  test('no binding across questions, truncated sources, quotations or different subjects', () {
    for (final result in [
      review('不玩', ask:'要一起玩井字棋吗？'),
      review('不玩', ask:'我自己玩了数字谜题。'),
      review('不玩', adjacent:false), review('不玩', quoted:true),
      review('不玩', truncated:true), review('不玩', original:'群友说不玩'),
      review('算了', ask:'要玩数字谜题还是井字棋？', ambiguous:true),
      review('好呀'), review('不玩', state:'completed', checkMaterial:false),
    ]) {
      expect(result.state, 'active');
      expect(result.evidenceIds, isEmpty);
    }
  });
  test('a brief yes can record participation but never proves completion', () {
    for (final answer in ['好呀', '好']) {
      final result = review(answer, state:'active');
      expect(result.state, 'active');
      expect(result.notes.single.ids, containsAll(['chat:q','chat:u']));
      expect(review(answer, state:'completed', checkMaterial:false).state, 'active');
    }
  });
}
