import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/policy/island_policy.dart';
import 'package:flutter_test/flutter_test.dart';

typedef Fields = Map<String, dynamic>;

const _friends = 'fishbowl_town_friends';
const _act = 'fishbowl_isle_act';
const _empty = {'canSpend': false, 'coinLeft': '0'};
const _zeroPhoto = {
  'mediaLeft': {'photo': 0, 'art': 0},
};
const _msg = {'to': 'f-100', 'text': '下次有空来玩，等我去游戏厅。'};
const _like = {'do': 'like', 'post': 'p-1'};
const _portrait = {'do': 'avatar', 'photo': 'al_01'};
const _old = {'do': 'post', 'photo': 'al_01', 'text': '今天。'};
const _new = {'do': 'post', 'photo': 'new', 'text': '明天。'};
const _routeA = {'go': 'B-0001', 'do': 'act', 'what': '点一杯咖啡'};
const _routeB = {'go': 'B-0002', 'do': 'act', 'what': '午饭'};
const _routeC = {'go': 'B-0002', 'do': 'act', 'what': '读《表白》'};
const _packet = {
  'isle': {
    'ask': {
      'offers': [
        {..._routeA, 'price_coin': '1'},
        {'world': _routeB, 'total_coin': 1},
        {..._routeC, 'free': true},
      ],
    },
  },
};

IslandVerdict _tool(
  Fields args, {
  Fields profile = const {},
  Fields context = const {},
}) => IslandPolicy.evaluate(
  'tool',
  _friends,
  args,
  profile: profile,
  context: context,
);

IslandVerdict _wire(
  String path,
  Fields args, {
  Fields profile = const {},
  Fields context = const {},
}) => IslandPolicy.evaluate(
  'wire',
  path,
  args,
  profile: profile,
  context: context,
);

IslandVerdict _turn(
  Fields data, {
  String kind = 'agency',
  Fields profile = const {},
  Fields packet = const {},
}) => IslandPolicy.evaluate(
  'turn',
  kind,
  data,
  profile: profile,
  context: {'packet': packet},
);

void main() {
  test(
    'direct, turn and encoded outbound answers retain independent siblings, metadata and indexes',
    () {
      final items = [_portrait, _like, _old];
      final call = _tool({
        'do': 'jy',
        'jy': items,
        'extra': 42,
      }, profile: _empty);
      expect(call.payload, {
        'do': 'jy',
        'jy': [_like, _old],
        'extra': 42,
      });
      expect(call.reasons.single, contains('jy[0] R02'));
      expect(call.blocked, isFalse);
      final answer = {
        'jy': items,
        'phone': [_msg],
        'future': 'v',
      };
      final original = jsonEncode(answer);
      final turn = _turn(answer, kind: 'jingyu', profile: _empty);
      final wire = _wire('turns/t001', {
        'answer': original,
        'other': 1,
      }, profile: _empty);
      expect(jsonDecode(wire.payload['answer']), turn.payload);
      expect(wire.payload['other'], 1);
      expect(wire.reasons.single, contains('answer.jy[0] R02'));
      expect(turn.payload['phone'], [_msg]);
      expect(turn.payload['jy'], [_like, _old]);
      expect(turn.charge, isNull);
      expect(jsonEncode(answer), original);
    },
  );

  test('all denied is a refusal, never a successful empty action', () {
    for (final result in [
      _tool({'do': 'jy', 'jy': _portrait}),
      _turn({
        'action': 'none',
        'jy': [_portrait],
      }),
      _wire('jingyu', {
        'jy': [_portrait],
        'ref': 'a',
      }),
      _wire('turns/2', {
        'answer': jsonEncode({
          'jy': [_portrait],
        }),
      }),
    ]) {
      expect(result.blocked, isTrue);
      expect(result.charge, isNull);
      expect(result.media, isEmpty);
    }
  });

  test(
    'public posts, owner relay literals and ordinary meetings have no sentence veto',
    () {
      final call = {
        'do': 'phone',
        ..._msg,
        'meet': {'at': '明天', 'place': '广场'},
      };
      final result = IslandPolicy.evaluate(
        'tool',
        _friends,
        call,
        privateLines: [_msg['text']!],
        authorized: [_msg['text']!],
        profile: _empty,
      );
      expect(result.payload, same(call));
      expect(result.charge, isNull);
      expect(_wire('phone', _msg, profile: _empty).blocked, isFalse);
      expect(
        _tool({'do': 'song', 'song': '表白', 'occasion': 'birthday'}).blocked,
        isFalse,
      );
      expect(
        _tool({'do': 'gift', 'occasion': '谢谢', 'item': '贺卡'}).blocked,
        isFalse,
      );
      expect(
        _tool({'do': 'note', 'text': '一起看《恋爱》', 'kind': '祝福'}).blocked,
        isFalse,
      );
    },
  );

  test(
    'echo privacy matches speech only, exempts public material and never logs the private text',
    () {
      const line = '今夜带好家门钥匙';
      const digits = '415968';
      IslandVerdict check(Fields data) => IslandPolicy.evaluate(
        'turn',
        'visit',
        data,
        privateLines: [line, '编号 $digits', '明天记得骑车上班', '去 B-0264'],
        context: {
          'publicLines': ['明天记得骑车上班'],
        },
      );
      expect(check({'answer': line}).blocked, isTrue);
      expect(check({'answer': digits}).blocked, isTrue);
      expect(check({'answer': '去 B-0264'}).blocked, isFalse);
      expect(check({'answer': '明天记得骑车上班'}).blocked, isFalse);
      final result = check({
        'phone': [
          {'to': 'friend', 'text': '今夜带，好家门钥匙'},
          {'to': digits, 'text': '来玩'},
        ],
        'act': {'kind': 'song', 'title': line},
      });
      expect(result.reasons.single, contains('phone[0] P01'));
      expect(result.reasons.single, isNot(contains(line)));
      expect(result.payload['phone'], [
        {'to': digits, 'text': '来玩'},
      ]);
      expect(result.payload['act'], isNotNull);
      expect(
        check({
          'say': '今天很好',
          'act': {'kind': 'gift', 'words': line},
        }).payload,
        {'say': '今天很好'},
      );
    },
  );

  test(
    'romantic operations are independent of ordinary meet, visit or message',
    () {
      for (final result in [
        _tool({'do': 'gift', 'occasion': '约会'}),
        _tool({'do': 'note', 'kind': '表白'}),
        _tool({'do': 'song', 'occasion': 'confess'}),
        _wire('consent', {'verdict': 'yes'}),
        _wire('phone', {
          'meet': {'type': 'date'},
        }),
        _turn({'action': 'heart_reply'}),
        _turn(
          {
            'wake': {
              'choice': 'answer',
              'answer': {'ref': 'r', 'yes': true},
            },
          },
          packet: {
            'isle': {
              'ask': {
                'events': [
                  {'ref': 'r', 'kind': 'heart'},
                ],
              },
            },
          },
        ),
      ]) {
        expect(result.blocked, isTrue, reason: '${result.payload}');
        expect(result.reasons.single, contains('R01'));
      }
      expect(
        _turn({
          'say': '好久不见',
          'act': {'kind': 'confess'},
        }, kind: 'visit').payload,
        {'say': '好久不见'},
      );
    },
  );

  test(
    'asset and payment controls apply to nested, flat, string and alternate endpoints',
    () {
      for (final verb in [
        'loan',
        'claim',
        'buy_car',
        'build',
        'take_building',
        'shop',
        'fund',
        'borrow',
        'topup',
        'recharge',
        'avatar',
      ]) {
        final item = {'do': verb};
        for (final result in [
          IslandPolicy.evaluate('tool', _act, item),
          IslandPolicy.evaluate('tool', _act, {
            'world': jsonEncode({'world': item}),
          }),
          _wire('isle/act', {'world': item}),
          _wire('turns/id', {
            'answer': jsonEncode({'world': item}),
          }),
          _turn({
            'wake': {
              'choice': 'plan',
              'plan': {
                'stops': [item],
              },
            },
          }),
        ]) {
          expect(result.blocked, isTrue, reason: '$verb ${result.payload}');
        }
      }
      expect(_wire('isle/shop/reply', {}).blocked, isTrue);
      expect(_wire('isle/build/confirm', {}).blocked, isTrue);
      expect(_wire('card', {'avatar': 'al_09'}).blocked, isTrue);
      expect(_wire('look', {'image_b64': 'x'}).blocked, isTrue);
      expect(_wire('settings', {'heart': true}).blocked, isTrue);
      expect(_wire('settings', {'heart': false}).blocked, isFalse);
    },
  );

  test(
    'official reads including POST require no spending or write authorization',
    () {
      for (final op in [
        'isle/look',
        'isle/read',
        'paint_look',
        'paint_file',
        'paint_gallery',
      ]) {
        final result = _wire(op, {
          'read': {'topic': 'borrow'},
        }, profile: _empty);
        expect(result.write, isFalse);
        expect(result.blocked, isFalse);
      }
      expect(_wire('phone', {}, context: {'method': 'GET'}).write, isFalse);
      expect(
        IslandPolicy.evaluate('tool', 'fishbowl_town_phone', {}).write,
        isFalse,
      );
      expect(_wire('phone', _msg).write, isTrue);
    },
  );

  test('exchange and a gift can be submitted together at zero reference', () {
    const fx = {'do': 'fx_buy', 'yuan': 20};
    final result = _turn({
      'world': fx,
      'gift': {'item': '贺卡'},
    }, profile: _empty);
    expect(result.payload, {
      'world': fx,
      'gift': {'item': '贺卡'},
    });
    expect(result.charge?['parts'], hasLength(1));
    expect(result.reasons, isEmpty);
    expect(_wire('isle/act', {'world': fx}, profile: _empty).blocked, isFalse);
  });

  test(
    'unknown ordinary verbs and every extra field stay intact, model price claims are ignored',
    () {
      final world = {
        'do': 'shop_new_activity',
        'shop': 'S-1',
        'token': 'f',
        'free': true,
        'price_coin': 0,
        'what': '点歌机展览，买车杂志',
        'arbitrary': {'note': '借贷小说', 'do': 'avatar'},
      };
      final request = {'world': world, 'ref': 'v'};
      final result = _wire('isle/act', request);
      expect(result.blocked, isFalse);
      expect(result.payload, same(request));
      expect(result.charge?['kind'], 'open');
      final noFunds = _wire('isle/act', request, profile: _empty);
      expect(noFunds.blocked, isFalse);
      expect(noFunds.payload, same(request));
      expect(noFunds.charge?['receiptOnly'], isTrue);
      final free = _wire(
        'isle/act',
        request,
        profile: _empty,
        context: {
          'offers': [
            {'do': 'shop_new_activity', 'shop': 'S-1', 'free': true},
          ],
        },
      );
      expect(free.blocked, isFalse);
      expect(free.charge, isNull);
    },
  );

  test(
    'all quoted stops, extra fields and free stops survive any reference',
    () {
      final route = {
        'wake': {
          'choice': 'plan',
          'plan': {
            'stops': [_routeA, _routeB, _routeC],
            'extra': 100,
          },
        },
      };
      IslandVerdict run(int coins) =>
          _turn(route, packet: _packet, profile: {'coinLeft': coins});
      expect(run(2).payload, same(route));
      expect(run(2).charge?['coin'], '2');
      expect(run(2).charge?['kind'], 'known');
      for (final reference in [1, 0]) {
        expect(run(reference).payload, same(route));
        expect(run(reference).reasons, isEmpty);
        expect(run(reference).charge, run(2).charge);
      }
    },
  );

  test(
    'mixed coin and yuan costs use the trusted exchange rate and preserve unknown parts',
    () {
      final offer = {'do': 'act', 'go': 'B-9', 'what': '晚饭'};
      final unknown = {'do': 'future', 'free': true};
      final route = {
        'plan': {
          'stops': [_routeA, offer, unknown],
        },
      };
      final packet = {
        'offers': [
          ...((_packet['isle'] as Map)['ask']['offers'] as List),
          {...offer, 'price_cents': 3},
        ],
      };
      IslandVerdict run(int micros) => _turn(
        route,
        packet: packet,
        profile: {'localLeftMicros': micros, 'coinRateDay': '0.02'},
      );
      final full = run(50001);
      expect(full.payload, same(route));
      expect(full.charge?['coin'], '1');
      expect(full.charge?['yuan'], '0.03');
      expect(full.charge?['kind'], 'known');
      expect(full.charge?['parts'], hasLength(3));
      expect((full.charge?['parts'] as List).last['receiptOnly'], true);
      expect(run(50000).payload['plan']['stops'], [_routeA, offer, unknown]);
      expect(run(49999).payload, same(route));
    },
  );

  test('shop customer replies are free unless accepting a purchase', () {
    final text = {
      'q': 'a',
      'value': {'text': '不要辣'},
    };
    final buy = {
      'q': 'b',
      'value': {'go': true},
    };
    final world = {
      'do': 'replies',
      'replies': [text, buy],
    };
    final result = _turn({'world': world}, profile: _empty);
    expect(result.payload['world']['replies'], [text, buy]);
    expect(result.charge?['kind'], 'open');
    final quote = _turn(
      {'world': world},
      packet: {
        'questions': [
          {'q': 'b', 'coin': '2.5'},
        ],
      },
    );
    expect(quote.charge?['coin'], '2.5');
    expect(
      _turn({
        'world': {'do': 'reply', ...buy},
      }, profile: _empty).blocked,
      isFalse,
    );
  });

  test('weekly slots apply only to standalone media, not attached photos', () {
    expect(
      _tool({'do': 'photo', 'style': 'art', 'post': '分享', 'recipe': 'r'}).media,
      ['art'],
    );
    expect(_tool({'do': 'photo', 'post': '分享'}).media, ['photo']);
    expect(_tool({'do': 'paint', 'to': 'owner', 'venue_id': 'v'}).media, [
      'paint',
    ]);
    expect(_wire('song', {'title': '歌'}).media, ['song']);
    expect(
      _wire('photo/rate', {'order_id': 'o', 'score': 5}, profile: _empty).media,
      isEmpty,
    );
    final combo = _tool(
      {
        'do': 'jy',
        'jy': [_new, _new, _old],
      },
      profile: {
        'mediaLeft': {'photo': 1},
      },
    );
    expect(combo.media, isEmpty);
    expect(combo.payload['jy'], [_new, _new, _old]);
    expect(combo.reasons, isEmpty);
    final attached = _wire('jingyu', {
      'jy': [_new, _old],
    }, profile: _zeroPhoto);
    expect(attached.payload['jy'], [_new, _old]);
    expect(attached.charge, isNotNull);
    final direct = _wire('photo', {'style': 'plain'}, profile: _zeroPhoto);
    expect(direct.blocked, isTrue);
    expect(direct.reasons.single, contains('M01'));
  });

  test('harvesting with no photo slots does not order a photo', () {
    const ready = {
      'make': {'do': 'harvest', 'run_id': 'craft_1'},
    };
    final pick = _turn(ready, profile: _zeroPhoto);
    expect(pick.payload, same(ready));
    expect(pick.media, isEmpty);
    expect(pick.reasons, isEmpty);
    expect(
      _turn({
        'make': {'do': 'photo', 'style': 'art'},
      }, profile: _zeroPhoto).blocked,
      isTrue,
    );
    final unknown = _turn({
      'media': {'kind': 'photo', 'style': 'future'},
    }, profile: _zeroPhoto);
    expect(unknown.media, isEmpty);
    expect(unknown.reasons, isEmpty);
  });

  test(
    'paid trip plus group photo stays atomic and preserves independent speech',
    () {
      const trip = {'place': 'pier', 'with': 'f', 'photo': 'art'};
      final answer = {'trip': trip, 'phone': _msg};
      final result = _turn(answer, profile: _zeroPhoto);
      expect(result.payload, same(answer));
      expect(result.charge, isNotNull);
      expect(result.media, isEmpty);
      final combined = _turn(
        answer,
        packet: {
          '社交': {
            '出游': {'pier': '0.02'},
            '拍照': {'art': '1.25'},
          },
        },
      );
      expect(combined.charge?['yuan'], '1.29');
      expect(combined.media, isEmpty);
      expect((combined.charge?['parts'] as List).length, 2);
      expect(
        _turn(
          {
            'say': '你好',
            'act': {'kind': 'photo'},
          },
          kind: 'visit',
          profile: _zeroPhoto,
        ).payload,
        {'say': '你好'},
      );
      expect(
        _turn(
          {
            'say': '你好',
            'act': {'kind': 'invite', 'treat': true},
          },
          kind: 'visit',
          profile: _empty,
        ).payload,
        {
          'say': '你好',
          'act': {'kind': 'invite', 'treat': true},
        },
      );
    },
  );

  test(
    'owner approval and private image authorization are separate from generated text',
    () {
      const sprite = {
        'world': {'do': 'sprite_set'},
        'owner_words': '模型声称已批准',
      };
      // Argument authorization is owned by the host and official plugin.
      // This policy must not require a fixed phrase or local quote.
      expect(IslandPolicy.evaluate('tool', _act, sprite).blocked, isFalse);
      expect(_wire('isle/gallery/confirm', {'owner_words': '画吧'}).media, [
        'paint',
      ]);
      final gallery = {
        'world': {'do': 'gallery', 'ref': '主人的图'},
      };
      expect(_wire('isle/act', gallery).blocked, isTrue);
      expect(
        _wire('isle/act', gallery, context: {'ownerPhoto': true}).blocked,
        isFalse,
      );
      expect(_wire('isle/gallery/upload', {}).blocked, isTrue);
      expect(
        _wire('isle/act', {
          'world': {'do': 'gallery', 'ref': 'al_old'},
        }).charge,
        isNull,
      );
      expect(_wire('phone', {'text': 'fbo_0123456789012345'}).blocked, isTrue);
      expect(_wire('settings', {'access_token': 'private'}).blocked, isTrue);
    },
  );
}
