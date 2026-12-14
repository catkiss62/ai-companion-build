import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/policy/island_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'sprite topic detection routes questions and requests without imposing local quote semantics',
    () {
      for (final words in ['岛上那套立绘现在多少钱？', '鱼缸岛给自己做一套立绘吧', '看看鲸鱼岛行走动画做好没']) {
        expect(IslandSprites.intent(words), isNotNull);
      }
      expect(IslandSprites.intent('用生图画张鱼缸岛立绘发给我'), isNull);
      expect(IslandSprites.intent('画一幅立绘'), isNull);
    },
  );
  test(
    'official gallery and sprite tools keep their own quote and owner wording',
    () {
      for (final verb in ['sprite_set', 'gallery_confirm']) {
        final args = {
          'world': {'do': verb, 'quote': 'from-plugin'},
          'owner_words': '按刚聊的做吧',
        };
        final verdict = IslandPolicy.evaluate(
          'tool',
          'fishbowl_isle_act',
          args,
          profile: {'canSpend': false, 'coinLeft': '0'},
          context: {'ownerWords': '按刚聊的做吧', 'ownerApproval': true},
        );
        expect(verdict.blocked, isFalse);
        expect(verdict.payload, args);
      }
    },
  );
}
