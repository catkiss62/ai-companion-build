import 'package:ai_companion_localfirst/core/wishes/companion_wish.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_engine.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final start = DateTime(2026, 11, 1);
  final wish = CompanionWish(id: 'pet', goal: '想看看你遇到的猫', reason: '',
    route: 'user', criterion: '拍张猫的照片给我看', completionKind: 'user_photo',
    createdAt: start, updatedAt: start);
  final assent = WishEvidence(id: 'yes', kind: 'assistant_text', text: '行，就用狗狗照片实现这个愿望。',
    at: start.add(const Duration(days: 1)));
  final delivery = WishEvidence(id: 'photo', kind: 'user_photo', text: '路边的狗狗',
    vision: '路边的狗狗', at: start.add(const Duration(days: 2)));
  CompanionWish review(List<WishEvidence> evidence, {String result = 'photo', bool observed = true}) {
    return WishPolicy.apply(wishes: [wish], evidence: evidence, canGenerate: false,
      catalogIds: {}, now: start.add(const Duration(days: 4)), payload: {
        'updates': [
          {'id': wish.id, 'state': 'completed', 'same_target': false, 'confidence': .96,
           'observed': observed, 'evidence_id': result, 'quote': '路边的狗狗',
           'agreement': {'evidence_id': 'yes', 'quote': '就用狗狗照片实现这个愿望'}}
        ]
      }).single;
  }

  test('accepted substitute keeps original criterion and records both sources', () {
    final saved = review([assent, delivery]);
    expect(saved.state, 'completed');
    expect(saved.criterion, wish.criterion);
    expect(saved.evidenceIds, containsAll(['yes', 'photo']));
  });
  test('a promise, missing acceptance or later unrelated acceptance cannot complete', () {
    expect(review([assent]).active, true);
    expect(review([delivery]).active, true);
    expect(review([assent, delivery], observed: false).active, true);
    for (final candidate in [
      WishEvidence(id: 'yes', kind: 'user_text', text: assent.text, at: assent.at),
      WishEvidence(id: 'yes', kind: 'assistant_text', text: '狗也可爱，猫以后再拍吧', at: assent.at),
      WishEvidence(id: 'yes', kind: 'assistant_text', text: assent.text, at: start),
      WishEvidence(id: 'yes', kind: 'assistant_text', text: assent.text, at: start.add(const Duration(days: 3))),
    ]) {
      expect(review([candidate, delivery]).active, true);
    }
  });
  test('agreed film substitution accepts the delivered reflection and keeps the initial wish', () {
    final movie = CompanionWish(id: 'film', goal: '一起聊一部太空科幻片',
      reason: '', route: 'user', criterion: '交流看片时走神的那个片段',
      completionKind: 'user_text', createdAt: start, updatedAt: start);
    final agreement = WishEvidence(id: 'reply', kind: 'assistant_text',
      text: '不在太空也行，我们就聊这部。', at: start.add(const Duration(days: 1)));
    final actual = WishEvidence(id: 'seen', kind: 'user_text',
      text: '走廊灯灭的时候，我走神想起以前的家。', at: start.add(const Duration(days: 2)));
    CompanionWish check({required bool observed}) => WishPolicy.apply(
      wishes: [movie], evidence: [agreement, actual], catalogIds: {}, canGenerate: false,
      now: start.add(const Duration(days: 3)), payload: {'updates': [
        {'id': movie.id, 'state': 'completed', 'observed': observed,
         'same_target': false, 'confidence': .95, 'evidence_id': actual.id,
         'quote': actual.text, 'agreement': {'evidence_id': agreement.id, 'quote': agreement.text}},
      ]}).single;
    expect(check(observed: false).active, isTrue);
    final done = check(observed: true);
    expect(done.state, 'completed');
    expect(done.criterion, movie.criterion);
    expect(done.evidenceIds, containsAll([agreement.id, actual.id]));
  });

}
