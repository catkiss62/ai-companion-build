import 'package:ai_companion_localfirst/core/wishes/companion_wish.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_engine.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_exchange_review.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_review_material.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_short_reply.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_video_facts.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final start = DateTime(2026, 1, 1);
  final now = start.add(const Duration(hours: 2));
  CompanionWish wish(
    String kind, {
    bool story = false,
    String participation = 'user',
  }) => CompanionWish(
    id: 'w',
    goal: '我想听听你家猫的糗事',
    reason: '好奇它淘气的时候',
    criterion: story ? '看见猫并听一件糗事' : '分享一件糗事',
    route: 'user',
    completionKind: kind,
    needsStory: story,
    participation: participation,
    createdAt: start,
    updatedAt: start,
  );
  final story = WishEvidence(
    id: 'chat:u',
    kind: 'user_text',
    text: '昨天它把自己锁在了柜子里',
    at: now,
  );
  final photo = WishEvidence(
    id: 'photo:p',
    kind: 'user_photo',
    text: '窗台上有一只橘猫',
    vision: '窗台上有一只橘猫',
    at: now.subtract(const Duration(minutes: 5)),
  );
  CompanionWish settle(
    CompanionWish w,
    WishEvidence e, {
    bool support = false,
  }) => WishPolicy.apply(
    wishes: [w],
    payload: {
      'updates': [
        {
          'id': 'w',
          'state': 'completed',
          'evidence_id': e.id,
          'quote': e.text,
          'confidence': .97,
          'same_target': true,
          'observed': true,
          'progress': '用户分享了原本想听的内容',
          if (support)
            'supporting_text': {'evidence_id': story.id, 'quote': story.text},
        },
      ],
    },
    evidence: [story, photo],
    catalogIds: {},
    now: now,
    canGenerate: false,
  ).single;

  group('R29.7.19 short contributions', () {
    const clause = '给江上这幅画起个名字';
    CompanionWish naming({bool both = false}) => CompanionWish(
      id: 'name', goal: '我想听你给画起的名字', reason: '想留作纪念',
      criterion: both ? '双方各自$clause' : clause,
      route: 'user', completionKind: 'user_text', participation: both ? 'both' : 'user',
      createdAt: start, updatedAt: start,
    );

    CompanionWish review(String text, {bool both = false, bool local = true,
        bool clipped = false, String kind = 'user_text', Map<String, Object?> patch = const {}}) {
      final w = naming(both: both);
      final answer = WishEvidence(id: 'chat:answer', kind: kind, text: text,
          truncated: clipped, at: now);
      final groups = WishReviewMaterial.candidates([w], [answer], {
        if (local) w.id: [answer.id],
      });
      final ids = {answer.id};
      final payload = WishReviewMaterial.resolveReferences({
        'updates': [{
          'id': w.id, 'state': 'completed', 'same_target': true, 'observed': true,
          'confidence': .97, 'evidence_id': local ? 'S1' : answer.id, 'quote': text,
          'wish_quote': clause, 'progress': '用户给江上这幅画起了名字', ...patch,
        }],
      }, groups, ids);
      expect(WishReviewMaterial.responseError([w], payload, ids), isNull);
      return WishPolicy.apply(wishes: [w], payload: payload, evidence: [answer],
          candidateGroups: groups, catalogIds: {}, now: now, canGenerate: false).single;
    }

    test('the same intact answer with or without punctuation can fulfil a user-only criterion', () {
      for (final text in ['晚渡', '晚渡。', '晚渡！！']) {
        final done = review(text);
        expect(done.state, 'completed');
        expect(done.evidenceIds, contains('chat:answer'));
        expect(done.evidenceQuote, text);
        expect(review(text, both: true).active, isTrue);
        expect(review(text, local: false).active, isTrue);
        expect(review(text, clipped: true).active, isTrue);
        expect(review(text, kind: 'assistant_text').active, isTrue);
        expect(review(text, patch: {'same_target': false}).active, isTrue);
        expect(review(text, patch: {'wish_quote': '给雪山画取名'}).active, isTrue);
      }
      for (final text in ['好', '好！！', '可以。', '……']) {
        expect(review(text).active, isTrue);
      }
      expect(review('明天再说', patch: {'observed': false}).active, isTrue);
      expect(review('晚渡是另一幅画的名字', patch: {'quote': '晚渡'}).active, isTrue);
    });

    test('proactive wording and exchange settlement both require a real quoted contribution', () {
      bool draft(String text, {String? quote, bool delivered = true}) =>
          WishShortReply.verifiedDraft(text, {'delivered': delivered, 'quote': quote ?? text});
      for (final title in ['归巢', '归巢！']) {
        expect(draft(title), isTrue);
        final both = naming(both: true);
        final inputs = [
          WishEvidence(id: 'chat:user', kind: 'user_text', text: '晚渡', at: now),
          WishEvidence(id: 'chat:reply', kind: 'assistant_text', text: title, at: now, proactive: true),
        ];
        final verdict = {
          'id': both.id, 'outcome': 'complete', 'why': '双方都给江上这幅画取了名字',
          'required_parties': 'both', 'exchange_fulfils_agreement': true, 'same_target': true,
          'user_ref': 'S1', 'user_quote': '晚渡', 'reply_ref': 'S2', 'reply_quote': title,
        };
        expect(WishExchangeReview.decision(both, inputs, verdict, now)?['state'], 'completed');
        expect(WishExchangeReview.decision(both, [inputs.first], verdict, now), isNull);
        final ack = WishEvidence(id: 'chat:ack', kind: 'assistant_text', text: '好！', at: now);
        expect(WishExchangeReview.decision(both, [inputs.first, ack],
            {...verdict, 'reply_quote': ack.text}, now), isNull);
        expect(WishExchangeReview.decision(both, [inputs.first, ack], {
          ...verdict, 'outcome': 'open', 'why': '她只答应了，还没有给出名字', 'reply_quote': ack.text,
        }, now)?['state'], 'unchanged');
      }
      expect(draft('好！'), isFalse);
      expect(draft('明天再补名字。', delivered: false), isFalse);
      expect(draft('我没给它取名归巢。', quote: '归巢'), isFalse);
      expect(draft('归巢', quote: '晚渡'), isFalse);
    });
  });

  test('cannot disguise reciprocal demand as a single share', () {
    final draft = {
      'goal': '我想我们各自分享一次糗事',
      'criterion': '双方都说一件糗事',
      'reason': '想交换趣事',
      'completion_kind': 'user_text',
      'route': 'user',
      'participation': 'user',
      'companion_action': 'discussion',
      'source_ids': [story.id],
    };
    List<CompanionWish> propose() => WishPolicy.apply(
      wishes: [],
      payload: {'new_wish': draft},
      evidence: [story],
      catalogIds: {},
      now: now,
      canGenerate: true,
    );
    expect(propose(), isEmpty);
    draft['goal'] = '我想听你讲猫的糗事，再告诉我它的小名';
    draft['criterion'] = '用户讲一件糗事和小名';
    expect(propose().single.participation, 'user');
  });

  test(
    'a share can close without an assistant answer, agreed exchange cannot',
    () {
      expect(settle(wish('user_text'), story).state, 'completed');
      expect(
        settle(wish('user_text', participation: 'both'), story).active,
        isTrue,
      );
    },
  );
  test(
    'original visual plus story needs both pieces from user, photo alone needs no followup',
    () {
      final both = CompanionWish.fromJson(
        wish('user_visual', story: true).toJson(),
      );
      expect(settle(both, photo).active, isTrue);
      expect(settle(both, story, support: true).active, isTrue);
      final done = settle(both, photo, support: true);
      expect(done.state, 'completed');
      expect(done.evidenceIds, containsAll([story.id, photo.id]));
      expect(settle(wish('user_visual'), photo).state, 'completed');
    },
  );
  test(
    'repair only an identifiable false resume; keep original terms and never mark complete',
    () {
      final h = {
        'id': 'v',
        'title': '小橘猫的午餐',
        'number': 1,
        'read_at': start.millisecondsSinceEpoch,
      };
      final facts = WishVideoFacts([h]);
      final w = CompanionWish.fromJson({
        ...wish('user_text', participation: '').toJson(),
        'goal': '想和你把「小橘猫」视频后半段看完，然后各自说一句喜欢的地方。',
      });
      final fixed = facts.repair(w);
      expect(fixed.videoId, 'v');
      expect(fixed.goal, isNot(contains('后半段')));
      expect(fixed.goal, contains('喜欢的地方'));
      expect(fixed.previousCriterion, w.criterion);
      expect(fixed.active, isTrue);
      expect(facts.contradicts('后半截还没看完呢', start, context: w.goal), isTrue);
      expect(facts.contradicts('想回看后半段', start, id: 'v'), isFalse);
      expect(facts.match('小橘猫的午餐 P2', start), isNull);
      expect(
        WishVideoFacts([
          h,
          {...h, 'number': 2, 'id': 'v2'},
        ]).repair(w),
        same(w),
      );
      expect(facts.match('刚才那个视频', start), isNull);
    },
  );
}
