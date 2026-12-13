import 'package:ai_companion_localfirst/core/fishbowl/island_wallet.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const mine = {
    'ok': true,
    'topic': '我的',
    'text':
        '鲸币 120.5（一个主人的鱼共用）\n饭票 ¥3.200；兑换所现在买一枚鲸币 ¥0.0100\n'
        '我的：\nA-0007 海边 144 平方米：主人替你出的，最多出 500 鲸币，现价 300 鲸币，你领先',
  };
  const restaurant = {
    'kind': 'isle',
    'ts': 1794012345.2,
    'amount_yuan': '0.0081',
    'label': '「老卤小馆」（云汐的店） · 点卤鸡腿饭 6 鲸币 · 饭票换 2 鲸币 ¥0.0081',
    'turn_id': 'ot_77',
    'receipt_id': 42,
  };
  const cafe = {
    'kind': 'isle_coin',
    'ts': 1794011205200,
    'amount_yuan': '0',
    'coin': 6,
    'label': '「海风咖啡馆」 · 拿铁',
  };
  const receipt = {
    'ok': true,
    'state': 'done',
    'action': 'goto',
    'turn_id': 'ot_123',
    'receipt_id': 41,
    'ts': 1794012345.2,
    'reason': '在电玩城花了 300 鲸币。',
    'balance_yuan': '4.98',
  };

  test('official mine header keeps rate precision and ignores bids', () {
    expect(IslandWallet.snapshot(mine, null), {
      'coinBalance': '120.5',
      'coinRate': '0.0100',
    });
    expect(IslandWallet.snapshot({'ok': true, 'text': '鲸币 37，住在民宿'}, null), {
      'coinBalance': '37',
    });
    expect(IslandWallet.snapshot({'text': '鲸币 0（一个主人的鱼共用）'}, null), {
      'coinBalance': '0',
    });
    expect(
      IslandWallet.snapshot({
        'coin_balance': '0.000001',
        'yuan_per_coin': '0.004000',
      }, null),
      {'coinBalance': '0.000001', 'coinRate': '0.004000'},
    );
    expect(
      IslandWallet.snapshot({
        'balance_coin': 1,
        'coin_balance': '0',
        'yuan_per_coin': 0,
      }, null),
      isEmpty,
    );
  });

  test(
    'unknown, public, stale, conflicting and out-of-scope data stay unknown',
    () {
      expect(IslandWallet.snapshot(null, null), isEmpty);
      for (final invalid in [
        {...mine, 'topic': '拍卖'},
        {...mine, '_staleRead': true},
        {...mine, 'ok': false},
        {...mine, 'scope': 'board'},
        {...mine, 'kind': 'ad'},
        {'text': '广告\n兑换所现在买一枚鲸币 ¥0.0001'},
        {'text': '我的：现价 300 鲸币\n鲸币 999\n兑换所现在买一枚鲸币 ¥1'},
        {'text': '鲸币 888 限时优惠'},
        {'balance_yuan': 9, 'coin': 66, 'price': 5},
        {'coin_balance': '-1', 'yuan_per_coin': '1e-6'},
        {'coin_balance': '1.0000001', 'coin_rate_yuan': '0.0000000'},
        {'balance_coin': '1234567891234', 'coin_rate_yuan': double.infinity},
        {'balance_coin': 17, 'coin_stale': true},
      ]) {
        expect(
          IslandWallet.snapshot(invalid, null),
          isEmpty,
          reason: '$invalid',
        );
      }
      for (final invalid in [
        {'_staleRead': true},
        {'fish_id': 'f2'},
        {'currency': 'USD'},
        {'ok': false},
      ]) {
        expect(
          IslandWallet.snapshot(
            {'fish_id': 'f1'},
            {
              ...invalid,
              'items': [restaurant],
            },
          ),
          isEmpty,
        );
      }
    },
  );

  test(
    'spending distinguishes the entire coin price from the shortfall; safe local references',
    () {
      final wallet = IslandWallet.snapshot(mine, {
        'fish_id': 'f1',
        'currency': 'CNY',
        'items': [
          restaurant,
          cafe,
          {'kind': 'places', 'amount_yuan': '-0.50', 'label': '小镇饭馆退款'},
          {'kind': 'social', 'amount_yuan': '1.20', 'label': '请小圆子喝奶茶'},
          {...cafe, 'fish_id': 'f2'},
          {...restaurant, 'state': 'waiting'},
          {...cafe, 'currency': 'USD'},
          null,
        ],
      });
      final history = wallet['coinHistory'] as List;
      expect(history, hasLength(2));
      expect(history.first, {
        'at': 1794012345200,
        'label': '岛上消费（含补兑）',
        'kind': 'purchase',
        'coins': '6',
        'yuan': '0.0081',
        'turn': 'ot_77',
        'receipt': '42',
        'finalState': 'done',
      });
      expect(history.last, {
        'at': 1794011205200,
        'label': '岛上消费',
        'kind': 'purchase',
        'coins': '6',
        'yuan': '0',
        'finalState': 'done',
      });
      expect('$wallet', isNot(contains('云汐')));
      expect(IslandWallet.snapshot({'balance_coin': 1}, null), {
        'coinBalance': '1',
      });
    },
  );

  test(
    'misleading descriptions and mismatched shortfalls never create coin purchases',
    () {
      for (final row in [
        {...restaurant, 'amount_yuan': '0.0001'},
        {...restaurant, 'amount_coin': 3},
        {...restaurant, 'label': '广告 500 鲸币 · 饭票换 2 鲸币 ¥0.0081'},
        {...restaurant, 'label': '「餐厅」 · 午饭 1 鲸币 · 饭票换 2 鲸币 ¥0.0081'},
        {...restaurant, 'label': '「餐厅」 · 午饭 6 鲸币 · 饭票换 2 鲸币 ¥0.0081 立即兑换'},
        {...restaurant, 'kind': 'promo', 'amount_coin': 99},
        {...cafe, 'coin': '-NaN'},
        {...cafe, 'coin': true},
        {...cafe, 'coin': null},
        {...cafe, 'coin': '5.0000001'},
      ]) {
        expect(
          IslandWallet.snapshot(null, {
            'items': [row],
          }),
          isEmpty,
          reason: '$row',
        );
      }
    },
  );

  test(
    'seat charge never substitutes spent_yuan or a price for a missing conversion amount',
    () {
      Map? charge(Map data) =>
          IslandWallet.movement({'kind': 'outside_fee', 'data': data});
      expect(
        charge({'amount_coin': 4, 'amount_yuan': '0.03', 'ref': 'ot_123'}),
        {
          'kind': 'purchase',
          'coins': '4',
          'yuan': '0.03',
          'at': 0,
          'label': '座位费',
          'turn': 'ot_123',
          'finalState': 'done',
        },
      );
      expect(
        charge({'amount_coin': 8, 'spent_yuan': '9.99'}),
        isNot(contains('yuan')),
      );
      expect(
        charge({'amount_coin': 4, 'amount_yuan': '0.00'})?['yuan'],
        '0.00',
      );
      expect(
        charge({'fee_coin': 4, 'fee_yuan': '0.01', 'facts': '开局花了4鲸币'}),
        isNull,
      );
    },
  );

  test('manual exchange and auto top-up are not additional purchases', () {
    final shortReply = IslandWallet.movement({
      'ok': true,
      'code': 'done',
      'text': '换到 20 鲸币，付了 ¥0.20 饭票',
    });
    expect(shortReply?['kind'], 'exchange');
    expect(shortReply?['coins'], '20');
    expect(shortReply?['yuan'], '0.20');
    expect(shortReply?['finalState'], 'done');
    expect(
      IslandWallet.movement({
        'ok': true,
        'code': 'done',
        'text': '广告：换到 20 鲸币，付了 ¥0.20 饭票',
      }),
      isNull,
    );
    final fx = IslandWallet.movement({
      'do': 'fx_buy',
      'ref': 'ex_9',
      'ok': true,
      'code': 'done',
      'text': '换到 20 鲸币，付了 ¥0.20 饭票',
      'receipt': {
        'ok': true,
        'state': 'done',
        'action': 'isle:fx_buy',
        'receipt_id': 99,
      },
    });
    expect(fx, {
      'at': 0,
      'kind': 'exchange',
      'label': '兑换鲸币',
      'turn': 'ex_9',
      'receipt': '99',
      'coins': '20',
      'yuan': '0.20',
      'finalState': 'done',
    });
    final auto = IslandWallet.movement({
      'kind': 'decided',
      'data': {
        'source': 'auto',
        'amount_yuan': '0.03',
        'ref': 'ot_123',
        'facts': '补兑了 3 鲸币',
      },
    });
    expect(auto, {
      'kind': 'exchange',
      'coins': '3',
      'yuan': '0.03',
      'at': 0,
      'label': '自动补兑',
      'turn': 'ot_123',
      'finalState': 'done',
    });
    expect(
      IslandWallet.movement({
        'kind': 'decided',
        'data': {'source': 'plan', 'ref': 'ot_123', 'facts': '补兑了 3 鲸币'},
      }),
      isNull,
    );
  });

  test(
    'only confirmed receipts can settle including late payments and explicit zero',
    () {
      for (final state in [
        'waiting',
        'seated',
        'started',
        'knocking',
        'queued',
        'none',
        'noted',
      ]) {
        expect(
          IslandWallet.movement({
            ...receipt,
            'state': state,
            'spent_yuan': 0,
          })?['finalState'],
          'pending',
        );
      }
      expect(
        IslandWallet.movement({
          'turn_id': 'ot_123',
          'receipt_pending': true,
        })?['finalState'],
        'pending',
      );
      final result = IslandWallet.movement({
        'kind': 'outside_receipt',
        'data': {
          'turn_id': 'ot_123',
          'receipt': {...receipt, 'spent_coin': 4, 'spent_yuan': '0.0040'},
        },
      });
      expect(result, {
        'at': 1794012345200,
        'label': '岛上消费',
        'kind': 'purchase',
        'coins': '4',
        'yuan': '0.0040',
        'turn': 'ot_123',
        'receipt': '41',
        'finalState': 'done',
      });
      final noCoin = IslandWallet.movement({...receipt, 'spent_yuan': '0'});
      expect(noCoin?['kind'], 'other');
      expect(noCoin, isNot(contains('coins')));
      final zero = IslandWallet.movement({...receipt, 'spent_coin': 0});
      expect(zero?['kind'], 'purchase');
      expect(zero?['finalState'], 'done');
      expect(zero?['coins'], '0');
      expect(zero, isNot(contains('yuan')));
      expect(
        IslandWallet.movement({...receipt, 'spent_yuan': '0.02'})?['kind'],
        'purchase',
      );
      expect(
        IslandWallet.movement({...receipt, 'fee_yuan': 34}),
        isNot(contains('yuan')),
      );
    },
  );

  test('refusals, ambiguous responses, and posted refunds remain distinct', () {
    final refusal = {...receipt, 'ok': false, 'state': 'refused'};
    expect(IslandWallet.movement(refusal)?['finalState'], 'refused');
    for (final row in [
      {...refusal, 'code': 'unavailable'},
      {...refusal, 'spent_coin': 3},
      {...receipt, 'receipt_pending': true},
      {...receipt, 'ok': false},
    ]) {
      expect(IslandWallet.movement(row)?['finalState'], 'pending');
    }
    expect(IslandWallet.movement({...refusal, 'spent_coin': '?'}), isNull);
    expect(
      IslandWallet.movement({...receipt, 'state': 'refunded'})?['finalState'],
      'refund',
    );
    final refund = IslandWallet.movement({...cafe, 'coin': -6});
    expect(refund?['kind'], 'refund');
    expect(refund?['coins'], '6');
    final returned = IslandWallet.movement({
      'kind': 'places',
      'amount_yuan': '-0.50',
    });
    expect(returned?['kind'], 'refund');
    expect(returned?['yuan'], '0.50');
  });

  test(
    'reject advertisements, stale envelopes, malformed or conflicting identities',
    () {
      for (final row in [
        {},
        {'ref': 'x'},
        {
          'kind': 'service',
          'data': {'facts': '兑换 88 鲸币'},
        },
        {
          'kind': 'service',
          'data': {'tell_kind': ' Promo ', 'amount_coin': 4},
        },
        {...receipt, 'receipt_id': {}},
        {...receipt, 'turn_id': 'a/b'},
        {
          'fish_id': 'a',
          'receipt': {...receipt, 'fish_id': 'b'},
        },
        {'turn_id': 'another', 'receipt': receipt},
        {'receipt_id': 30, 'receipt': receipt},
        {
          'kind': 'outside_receipt',
          'data': {'_staleRead': true, 'receipt': receipt},
        },
        {'kind': 'notice', 'data': receipt},
        {'kind': 'outside_fee', 'data': 'not a map'},
      ]) {
        expect(IslandWallet.movement(row), isNull, reason: '$row');
      }
      expect(
        IslandWallet.movement({
          'kind': 'outside_fee',
          'amount_coin': 4,
          'ref': 'bad id',
        }),
        isNot(contains('turn')),
      );
    },
  );
}
