import 'package:ai_companion_localfirst/core/agent/dsh_owner.dart';
import 'package:ai_companion_localfirst/core/fishbowl/policy/island_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const friends = 'fishbowl_town_friends';

  test('gallery has a minimal owner proof even without punctuation', () {
    for (final line in [
      '画吧 我的小名是咕咕',
      '画吧我的小名是咕咕',
      '我的小名是咕咕，画吧',
      '鱼缸岛，试画没问题，画吧，顺便说一句我明天要上班',
    ]) {
      expect(
        DshOwner.parse(line).orderWords('gallery_confirm', null, const []),
        '画吧',
        reason: line,
      );
    }
    for (final line in [
      '先别画吧',
      '你转述的「画吧」',
      '要是可以便宜点就画吧',
      '如果不超过 10 鲸币就画吧',
      '10个鲸币以内，画吧',
      '画吧？',
      '画吧，还是算了',
      '她说画吧',
      '画吧 但要等我确认',
      '画吧，我还没同意',
      '等我说画吧再画',
      '别急着画吧',
      '画吧还是等等？',
    ]) {
      expect(
        DshOwner.parse(line).orderWords('gallery_confirm', null, const []),
        isNull,
        reason: line,
      );
    }
    expect(
      DshOwner.parse(
        '好呀',
      ).orderWords('gallery_confirm', null, const ['小鲸鱼：这次试画报价是 20 鲸币，要开画吗？']),
      '好呀',
    );
  });

  test('a real reply to the right order type can confirm a full set', () {
    final o = DshOwner.parse('好呀');
    expect(o.orderWords('sprite_set', '好呀', const ['小鲸鱼：要给我画整套立绘吗？']), '好呀');
    expect(o.orderWords('sprite_set', '好呀', const ['小鲸鱼：画廊试画现在开始吗？']), isNull);
    expect(o.orderWords('sprite_set', '好呀', const []), isNull);
    for (final text in ['不要做一套立绘', '明天再做一套立绘', '我想知道做一套立绘的价格', '别做一套立绘']) {
      expect(
        DshOwner.parse(text).orderWords('sprite_set', '做一套立绘', const []),
        isNull,
        reason: text,
      );
    }
  });

  test('only the named hold changes, including a request with 都', () async {
    ({String text, bool spend, bool promise}) current = (
      text: '',
      spend: false,
      promise: false,
    );
    const both = {
      'hold': ['spend', 'promise'],
    };
    expect(
      await DshOwner.parse('以后消费都要先问我').reviewRules(both, () async => current),
      {
        'hold': ['spend'],
      },
    );
    current = (text: '', spend: false, promise: true);
    expect(
      await DshOwner.parse('以后消费都要先问我').reviewRules(both, () async => current),
      {
        'hold': ['promise', 'spend'],
      },
    );
    expect(
      await DshOwner.parse(
        '取消承诺暂停',
      ).reviewRules({'hold': []}, () async => current),
      {'hold': []},
    );
    expect(
      await DshOwner.parse(
        '看一下我之前设置的消费暂停',
      ).reviewRules(both, () async => current),
      isNull,
    );
    expect(
      await DshOwner.parse(
        '先别清空守则',
      ).reviewRules({'clear': true}, () async => current),
      isNull,
    );
    expect(
      await DshOwner.parse(
        '鱼缸岛，去港口',
      ).reviewRules({'text': '以后多去港口'}, () async => current),
      isNull,
    );
    expect(
      await DshOwner.parse(
        '鱼缸岛，你以后可以多去环岛看看。',
      ).reviewRules({'text': '以后多去环岛。', 'hold': []}, () async => current),
      {'text': '以后多去环岛。'},
    );
  });

  test(
    'a social hold applies to single-object and array shapes but not independent actions',
    () {
      const say = {'do': 'say', 'text': '不错', 'post': 'p1'};
      const like = {'do': 'like', 'post': 'p1'};
      const post = {'do': 'post', 'text': '晴天'};
      final noPost = DshOwner.parse('暂时不要发动态，可以点赞和评论');
      expect(noPost.dispatch({'do': 'jy', 'jy': post}), isNull);
      expect(
        noPost.dispatch({
          'do': 'jy',
          'jy': [like, post, say],
        })?['jy'],
        [like, say],
      );
      expect(noPost.deferMessage('海螺'), false);
      final named = DshOwner.parse('给海螺发私信，先别给「小松」发私信');
      expect(named.deferMessage('小松'), true);
      expect(named.deferMessage('海螺'), false);
      expect(DshOwner.parse('给海螺和小松分别发私信，说「今天不要发帖子」').holdMessages, false);
      expect(
        DshOwner.parse('给海螺发私信，说「先别发动态」').dispatch({'do': 'jy', 'jy': post}),
        isNotNull,
      );
      const solo = {
        'do': 'jy',
        'jy': {'do': 'post', 'text': '草稿'},
      };
      final quoted = DshOwner.parse('发条动态「到这里旅行真开心」').delivery(friends, solo);
      expect(quoted?.args['jy'], {'do': 'post', 'text': '到这里旅行真开心'});
    },
  );

  test(
    'a photo grant only authorizes its caption including the official transformation',
    () {
      final caption = '夜晚的港口  很美 ${List.filled(25, '🐳鲸鱼').join()}';
      final line = '鱼缸岛，拍一张照片发动态「$caption」';
      final allowed = DshOwner.parse(
        line,
      ).delivery(friends, {'do': 'photo', 'post': '草稿'})!;
      final wireText = String.fromCharCodes(
        caption.replaceAll('  ', ' ').runes.take(40),
      );
      bool denied(String route, Map<String, dynamic> data) =>
          IslandPolicy.evaluate(
            'wire',
            route,
            data,
            privateLines: [line, caption],
            authorized: allowed.authorized,
          ).blocked;
      expect(denied('photo', {'post': wireText}), isFalse);
      expect(denied('photo', {'post': '$wireText！'}), isTrue);
      expect(denied('photo', {'scene': wireText}), isTrue);
      expect(denied('social', {'do': 'note', 'text': caption}), isTrue);
      expect(denied('phone', {'text': caption}), isTrue);
    },
  );
}
