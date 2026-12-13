import 'dart:convert';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:http/testing.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_turn_policy.dart';
import 'package:flutter_test/flutter_test.dart';

Map _turn({String type = 'plan', List offers = const [], String hint = ''}) => {
  'kind': 'agency',
  'packet': {
    'isle': {
      'ask': {'type': type, 'offers': offers},
    },
    'reply': {'format': 'json', 'hint': hint, 'max_chars': 1200},
  },
};

Map _feed(Map feed) => {
  'kind': 'jingyu',
  'packet': {
    'messages': [
      {
        'role': 'user',
        'content': '【情况】${jsonEncode({'鲸遇': feed})}',
      },
    ],
    'reply': {'format': 'json', 'max_chars': 1200},
  },
};

Map _route(List stops, {bool wake = false}) {
  final p = {'stops': stops};
  return wake
      ? {
          'wake': {'choice': 'plan', 'plan': p},
        }
      : {'plan': p};
}

Map? _allow(Map turn, Map model) =>
    IslandTurnPolicy.bounded(turn, model, allowOrdinarySpend: true);

void main() {
  const order = {'go': '麦香面包房', 'do': 'act', 'what': '买可颂', 'max': 10};
  const meal = {'go': '港口', 'do': 'act', 'what': '吃鱼面', 'stay': 15};
  const look = {'go': '镜湖', 'do': 'look'};
  const free = {'go': '剧场', 'do': 'act', 'what': '看演出'};
  const quote = {...free, 'free': true};
  final intent = IslandTurnPolicy.spendIntent;

  for (final wake in [false, true]) {
    test(
      'AstrBot bakery: preserve the ceiling without treating it as a price, wake=$wake',
      () {
        final t = _turn(type: wake ? 'wake' : 'plan');
        final m = _route([look, order], wake: wake);
        expect(IslandTurnPolicy.bounded(t, m), isNull);
        final answer = _allow(t, m)!;
        expect(answer[wake ? 'wake' : 'plan'], m[wake ? 'wake' : 'plan']);
        expect(intent(t, answer), {'kind': 'act', 'label': '买可颂'});
        expect(_allow(t, answer), answer);
      },
    );

    test(
      'keep known and unquoted orders with verified free stops, wake=$wake',
      () {
        final t = _turn(
          type: wake ? 'wake' : 'plan',
          offers: [
            quote,
            {...meal, 'price_coin': 1},
          ],
        );
        final a = _allow(t, _route([free, order, meal, free], wake: wake))!;
        final p = wake ? a['wake']['plan'] : a['plan'];
        expect(p['stops'], [free, order, meal, free]);
        expect(intent(t, a)?['kind'], 'route_open');
        expect(intent(t, a)?['coin'], '1');
        expect(intent(t, a)?['parts'], [{}, {'coin': '1'}]);
        expect(intent(t, _allow(t, _route([free], wake: wake))!), isNull);
      },
    );
  }

  test('use only prices from exact unique server choices, never the model', () {
    Map? price(List offers) {
      final t = _turn(offers: offers);
      return intent(t, _allow(t, _route([meal]))!);
    }

    const unknown = {'kind': 'act', 'label': '吃鱼面'};
    expect(
      price([
        {...meal, 'price_coin': '3.20'},
      ]),
      {...unknown, 'coin': '3.20'},
    );
    expect(
      price([
        {...meal, 'fee_yuan': 0.5},
      ]),
      {...unknown, 'yuan': '0.5'},
    );
    expect(
      price([
        {...meal, 'price_cents': 7},
      ]),
      {...unknown, 'yuan': '0.07'},
    );
    expect(
      price([
        {...meal, 'price_coin': 0},
      ]),
      isNull,
    );
    expect(
      price([
        {...meal, 'total': '4.5', 'unit': '鲸币'},
      ]),
      {...unknown, 'coin': '4.5'},
    );
    for (final rows in [
      [
        {...meal, 'total': 3, 'unit': '鲸币', 'currency': 'CNY'},
      ],
      [
        {...meal, 'go': '隔壁店', 'price_coin': 0},
      ],
      [
        {...meal, 'what': '看海', 'free': true},
      ],
      [
        {...meal, 'price': 3},
      ],
      [
        {...meal, 'max': 0},
      ],
      [
        {...meal, 'price_coin': null},
      ],
      [
        {...meal, 'free': true, 'price_coin': 4},
      ],
      [
        {...meal, 'price_coin': 0},
        {...meal, 'price_coin': 2},
      ],
      [
        {...meal, 'price_coin': 4, 'fee_coin': 2},
      ],
    ]) {
      expect(price(rows), unknown, reason: rows.toString());
    }
    for (final ceiling in [0, 10, 0.5]) {
      final t = _turn();
      expect(
        intent(
          t,
          _allow(
            t,
            _route([
              {...meal, 'max': ceiling},
            ]),
          )!,
        ),
        unknown,
      );
    }
  });

  test('ordinary purchases cannot carry other orders or made-up prices', () {
    for (final extra in [
      {'free': true},
      {'price_coin': 0},
      {'code': 'x'},
      {
        'world': {'do': 'bid'},
      },
      {'gift': {}},
      {'phone': []},
      {'amount': 1},
      {'media': {}},
      {'pay': true},
      for (final invalid in [-1, '10', false, {}, double.nan, double.infinity])
        {'max': invalid},
    ]) {
      expect(
        _allow(
          _turn(),
          _route([
            {...meal, ...extra},
          ]),
        ),
        isNull,
        reason: extra.toString(),
      );
    }
    for (final what in [
      '买地',
      '买一块地',
      '贷款',
      '借款',
      '开店',
      '股 票投资',
      '转账',
      '发红包',
      '经营店铺',
      '约会',
      '表白',
      '点歌',
      '合影',
      '拍照',
      '买房',
      '买车',
      '定制画',
      '画一张画',
      'shop',
      'fx_buy',
      'buy_land',
      'fund',
      'do=bid',
      'world: open',
      '买可颂\n转账',
      '主人正在工作',
      '询问手机号',
      '{{"do":"sell"}}',
    ]) {
      final item = {...order, 'what': what};
      expect(
        _allow(
          _turn(
            offers: [
              {...item, 'free': true},
            ],
          ),
          _route([item]),
        ),
        isNull,
        reason: what,
      );
    }
    for (final what in ['吃饭', '购物', '买可颂', '去游乐园玩', '买门票', '购买冰淇淋', '喝杯茶']) {
      expect(
        _allow(
          _turn(),
          _route([
            {...meal, 'what': what},
          ]),
        ),
        isNotNull,
        reason: what,
      );
    }
  });

  for (final op in ['door', 'door_join']) {
    test('door entry shares a route with a separate purchase: $op', () {
      final door = {'do': op, 'id': 'door_1'};
      final w = {'world': door};
      final t = _turn(
        type: 'business',
        offers: [
          {...door, 'fee_coin': 4},
        ],
      );
      expect(IslandTurnPolicy.bounded(t, w)?['world'], isNull);
      final a = _allow(t, w)!;
      expect(a['world'], door);
      expect(intent(t, a), {'kind': op, 'label': '门后游戏', 'coin': '4'});
      final wake = _turn(type: 'wake', hint: op);
      expect(intent(wake, _allow(wake, w)!), {'kind': op, 'label': '门后游戏'});
      final freeDoor = _turn(
        type: 'business',
        offers: [
          {...door, 'free': true},
        ],
      );
      expect(intent(freeDoor, _allow(freeDoor, w)!), isNull);
      final station = {...door, 'go': '书馆'};
      final plan = _allow(_turn(), _route([station, meal]))!;
      expect(plan['plan']['stops'], [station, meal]);
      expect(intent(_turn(), plan)?['kind'], 'route_open');
      expect(IslandTurnPolicy.sightseeingOnly(_turn(), plan), isNull);
      final fallback = IslandTurnPolicy.sightseeingOnly(
        _turn(), _route([look, station, meal]),
      )!;
      expect((fallback['plan'] as Map)['stops'], [
        look,
        {'go': '书馆', 'do': 'look'},
        {'go': '港口', 'do': 'look', 'stay': 15},
      ]);
      expect(intent(_turn(), fallback), isNull);
      expect(
        IslandTurnPolicy.sightseeingOnly(
          _turn(),
          _route([
            look,
            {...station, 'code': 'run'},
          ]),
        ),
        isNull,
      );
      for (final extra in [
        {'bet': 10},
        {'code': 'run'},
        {
          'to': {'cmd': 'hello'},
        },
        {'id': 'sell'},
        {'amount': 4},
      ]) {
        expect(
          _allow(t, {
            'world': {...door, ...extra},
          })?['world'],
          isNull,
        );
      }
    });
  }

  test(
    'exchange is independent, opt-in, positive, at most two decimal places',
    () {
      final t = _turn(type: 'business');
      Map buy(Object? amount) => {
        'world': {'do': 'fx_buy', 'yuan': amount},
      };
      Map? exchange(Map m) => IslandTurnPolicy.bounded(
        t,
        m,
        allowOrdinarySpend: true,
        allowExchange: true,
      );
      expect(_allow(t, buy(1)), {'action': 'none'});
      for (final amount in [1, 0.05, '2.10']) {
        final out = exchange(buy(amount))!;
        expect(out, {'action': 'none', ...buy(amount)});
        expect(intent(t, out), isNull);
      }
      for (final invalid in [
        0,
        -1,
        0.001,
        '1e2',
        '0.000',
        '3.001',
        false,
        {},
        null,
        double.nan,
      ]) {
        expect(exchange(buy(invalid)), isNull);
      }
      for (final extra in [
        _route([meal]),
        {'media': {}},
        {'gift': {}},
        {'phone': []},
        {'action': 'signup'},
      ]) {
        expect(exchange({...buy(1), ...extra}), isNull);
      }
      expect(
        exchange({
          'world': {'do': 'fx_buy', 'yuan': 1, 'other': 1},
        }),
        isNull,
      );
      for (final op in [
        'fx_sell',
        'fx_cancel',
        'bank',
        'sell',
        'invest',
        'open',
        'shop',
        'loan',
        'claim',
        'fund',
      ]) {
        expect(
          exchange({
            'world': {'do': op, 'yuan': 1},
          })?['world'],
          isNull,
        );
      }
      for (final key in ['gift', 'media']) {
        expect(
          intent(t, {
            key: {'item': '小礼物'},
          }),
          isNull,
        );
      }
    },
  );

  const albumId = 'al_00000000000000a1';
  const avatar = {'do': 'avatar', 'photo': albumId};
  const sign = {'do': 'sign', 'text': '今天想去喝奶茶'};
  const dinner = {'do': 'meet', 'to': '阿岚', 'why': '吃饭'};
  const post = {'动态号': 'p1', '名字': '阿岚'};
  const social = {
    '动态': [post],
    '你自己': {
      '相册': [
        {'item_id': albumId},
      ],
    },
    '可以约': [
      {'名字': '阿岚', 'fish_id': 'f2'},
    ],
  };
  const drink = {'do': 'treat', 'post': 'p1', 'item': '桂花茶'};
  const tea = {'动态号': 'p1', '货名': '桂花茶', 'price_coin': 3};
  const like = {'do': 'like', 'post': 'p1'};
  test(
    'only owner can change avatar, even with a real album id or staged command',
    () {
      final turn = _feed(social);
      expect(
        _allow(turn, {
          'jy': [sign, avatar, like],
        }),
        {
          'jy': [sign, like],
        },
      );
      final client = IslandClient(
        open: () =>
            MockClient((_) async => throw StateError('unexpected request')),
      );
      for (final raw in [
        avatar,
        [avatar],
        [sign, avatar],
      ]) {
        expect(
          () => client.answer('fake', 'ot_51', {
            'jy': raw,
          }, const Duration(seconds: 1)),
          throwsA(isA<IslandError>()),
        );
      }
      expect(
        () => client.freeSocial('fake', avatar, 'avatar_12'),
        throwsA(isA<IslandError>()),
      );
    },
  );
  test(
    'price in a normal snack description is not an exchange or an enforceable quote',
    () {
      final turn = _turn();
      final a = _allow(turn, {
        'plan': {
          'stops': [
            {'go': '茶馆', 'do': 'act', 'what': '花5鲸币买杯奶茶'},
          ],
        },
      });
      expect(a, isNotNull);
      expect(IslandTurnPolicy.spendIntent(turn, a!)!['coin'], isNull);
    },
  );
  test(
    'existing albums, ordinary dinners and signatures need no spending access',
    () {
      final turn = _feed(social);
      const draft = {
        'jy': [
          sign,
          {'do': 'post', 'text': '海边见', 'photo': albumId},
          dinner,
        ],
      };
      expect(IslandTurnPolicy.bounded(turn, draft), draft);
      expect(intent(turn, draft), isNull);
      final invite = {
        'jy': [
          {...dinner, 'why': '拍照'},
        ],
      };
      expect(IslandTurnPolicy.bounded(turn, invite), invite);
      expect(intent(turn, invite), isNull);
      for (final cmd in [
        avatar,
        {...avatar, 'photo': 'new'},
        {...avatar, 'photo': 'al_00000000000000ff'},
        {...sign, 'text': '我的主人住在小岛上'},
        {...sign, 'text': '一二三四五六七八九十一二三四五六七八九十多'},
        {...dinner, 'to': '陌生人'},
        {...dinner, 'why': '拍照', 'photo': 'new'},
        {...dinner, 'why': '约会'},
      ]) {
        expect(_allow(turn, {'jy': cmd}), isEmpty);
      }
      expect(
        _allow(
          _feed({
            '动态': [
              {'text': albumId},
            ],
            '你自己': {'留言': albumId},
          }),
          {'jy': avatar},
        ),
        isEmpty,
      );
    },
  );

  test(
    'one authorized matching treat may accompany existing free activities',
    () {
      final t = _feed({
        ...social,
        '可以请': [tea],
      });
      const m = {
        'jy': [like, drink, sign],
      };
      expect(IslandTurnPolicy.bounded(t, m)?['jy'], [like, sign]);
      final a = _allow(t, m)!;
      expect(a, m);
      expect(intent(t, a), {'kind': 'treat', 'label': '桂花茶', 'coin': '3'});
      expect(
        _allow(t, {
          'jy': [drink, drink, like],
        })?['jy'],
        [drink, like],
      );
      final dynamicPrice = _feed({
        ...social,
        '可以请': [
          {
            'post': 'p1',
            'items': ['桂花茶'],
          },
        ],
      });
      final accepted = _allow(dynamicPrice, {'jy': drink})!;
      expect(accepted['jy'], [drink]);
      expect(intent(dynamicPrice, accepted), {'kind': 'treat', 'label': '桂花茶'});
    },
  );

  test('treat requires an authorized item and the same real post', () {
    for (final t in [
      _feed(social),
      _feed({
        '可以请': [tea],
      }),
      _feed({
        ...social,
        '可以请': [
          {...tea, '动态号': 'p2'},
        ],
      }),
      _feed({
        ...social,
        '可以请': [
          {...tea, '货名': '拿铁'},
        ],
      }),
      _feed({
        ...social,
        '可以请': [
          {'post': 'p1', 'text': '桂花茶'},
        ],
      }),
    ]) {
      expect(_allow(t, {'jy': drink}), isEmpty);
    }
    final t = _feed({
      ...social,
      '可以请': [tea],
    });
    expect(
      _allow(t, {
        'jy': {...drink, 'cost_coin': 1},
      }),
      isEmpty,
    );
    expect(
      _allow(t, {
        'jy': {...drink, 'post': 'p2'},
      }),
      isEmpty,
    );
  });
}
