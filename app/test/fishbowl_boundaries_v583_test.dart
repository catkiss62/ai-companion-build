import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/policy/island_policy.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _Row = Map<String, dynamic>;

void main() {
  const isle = 'fishbowl_isle_act';
  const noDaily = {'canSpend': false, 'coinLeft': '0'};
  const register = {'do': 'build', 'car': '春风', 'plate': 'yes'};

  test('official world commands and shop labels have different meanings', () {
    for (final action in [
      'shop',
      'open',
      'claim',
      'withdraw',
      'sell',
      'fund',
    ]) {
      final draft = {
        'plan': {
          'stops': [
            {'go': '游戏屋', 'do': 'act', 'what': action},
          ],
        },
      };
      final turn = IslandPolicy.evaluate('turn', 'agency', draft);
      expect(turn.payload, same(draft), reason: '$action ${turn.reasons}');
      final answer = {'answer': jsonEncode(draft)};
      final wire = IslandPolicy.evaluate(
        'wire',
        'turns/t',
        answer,
        kind: 'agency',
      );
      expect(wire.payload, same(answer), reason: '$action ${wire.reasons}');
      final asset = IslandPolicy.evaluate('tool', isle, {'do': action});
      expect(asset.reasons.single, contains('A01'));
    }
  });

  test(
    'ordinary customer, personal rental and payment activity is passed through',
    () {
      for (final row in <_Row>[
        {'do': 'rent', 'what': 'house', 'days': 3},
        {'do': 'rent', 'what': '车', 'car': '春风'},
        {'do': 'payment', 'currency': '鲸币'},
        {'do': 'buy', 'what': '面包', 'car': null},
        {'do': 'register', 'event': '试驾', 'car': '春风'},
        {'do': 'bank', 'save': 20, 'loan': false},
        {
          'do': 'reply',
          'q': 'q1',
          'value': {'text': '微辣'},
          'actions': [],
        },
        {'do': 'shop_claim', 'item': '纪念品'},
        {'do': 'shop_withdraw', 'order': 'customer-1'},
        {'do': 'read', 'kind': '恋爱', 'title': '漫游'},
        {'do': 'paint', 'kind': 'heart', 'title': '爱心'},
        {'do': 'walk', 'to': '电影院', 'type': 'date'},
        {
          ...register,
          'orders': [
            {'id': 'invoice-1'},
          ],
        },
      ]) {
        final tool = IslandPolicy.evaluate('tool', isle, row);
        expect(tool.payload, same(row), reason: '$row ${tool.reasons}');
        final envelope = {'world': row};
        final wire = IslandPolicy.evaluate('wire', 'isle/act', envelope);
        expect(wire.payload, same(envelope), reason: '$row ${wire.reasons}');
      }
    },
  );

  test(
    'plate registration stays an asset in action slots, including a multi-stop plan',
    () {
      const other = {'do': 'build', 'car': '秋风', 'confirmation': 'v2'};
      for (final draft in <_Row>[
        register,
        {'world': register},
        {
          'actions': [register, other],
        },
        {
          'plan': {
            'stops': [
              register,
              {'world': other},
            ],
          },
        },
        {
          'wake': {
            'plan': {
              'steps': [
                {'world': jsonEncode(register)},
              ],
            },
          },
        },
        {'world': register, 'say': '准备出发。'},
        {
          ...register,
          'plan': {
            'stops': [
              {'do': 'walk', 'to': '海滨'},
            ],
          },
        },
      ]) {
        final turn = IslandPolicy.evaluate(
          'turn',
          'agency',
          draft,
          profile: noDaily,
        );
        expect(turn.payload, same(draft), reason: '$draft ${turn.reasons}');
        expect(turn.plateKey, isNotNull, reason: '$draft');
        expect(turn.charge, isNull);
        final answer = {'answer': jsonEncode(draft)};
        final wire = IslandPolicy.evaluate(
          'wire',
          'turns/t',
          answer,
          kind: 'agency',
          profile: noDaily,
        );
        expect(wire.payload, same(answer), reason: '$draft ${wire.reasons}');
        expect(wire.plateKey, isNotNull, reason: '$draft');
        expect(wire.charge, isNull);
      }
    },
  );

  test('a named car uses the official personal branch, including removal', () {
    for (final action in <_Row>[
      {...register, 'what': '车型'},
      {...register, 'what': '造车'},
      {
        ...register,
        'car': 2048,
        'plate': {'token': 1},
      },
      {...register, 'car': ''},
      {'do': 'demolish', 'car': '春风'},
      {
        ...register,
        'actions': [
          {'do': 'new_feature'},
        ],
      },
    ]) {
      final request = {'world': action};
      final verdict = IslandPolicy.evaluate('wire', 'isle/act', request);
      expect(
        verdict.payload,
        same(request),
        reason: '$action ${verdict.reasons}',
      );
      expect(verdict.blocked, false);
    }
    final mixed = IslandPolicy.evaluate('wire', 'isle/act', {
      'world': {
        ...register,
        'actions': [
          {'do': 'loan'},
          {'do': 'walk', 'to': '广场'},
        ],
      },
    });
    expect(mixed.blocked, false);
    expect(mixed.payload['world'], {
      ...register,
      'actions': [
        {'do': 'walk', 'to': '广场'},
      ],
    });
    expect(mixed.reasons.single, contains('A01'));
  });
  test(
    'actual purchases, shop management and private authority remain explicit',
    () {
      for (final row in <_Row>[
        {'do': 'buy', 'what': 'car', 'name': '春风'},
        {'do': 'shop_buy_car', 'model': '春风'},
        {'do': 'shop_loan'},
        {'do': 'shop_open'},
        {'do': 'buy', 'car': '春风'},
        {'do': 'buy', 'what': 'land'},
        {'do': 'buy', 'what': '花园', 'asset': 'land'},
        {'do': 'buy', 'what': '春风', 'asset': 'car'},
        {'do': 'act', 'what': 'buy', 'asset': 'car'},
        {'do': 'buy', 'what': '面包', 'asset': 'loan'},
        {'do': 'act', 'what': '面包', 'asset': 'borrow'},
        {'do': 'bank', 'what': '查询', 'asset': 'loan'},
        {'do': 'register', 'what': 'land'},
        {'do': 'rent', 'unit_kind': 'stall'},
        {'do': 'rent', 'what': 'shop'},
        {'do': 'shop', 'actions': []},
        {'do': 'reply', 'role': 'keeper'},
        {'do': 'loan'},
        {'do': 'bid', 'auction': 'A-0812'},
        {'do': 'payment', 'payment_method': 'real'},
        {'do': 'topup'},
        {'do': 'avatar', 'photo': 'old'},
        {
          'do': 'phone',
          'meet': {'type': 'date'},
        },
        {'do': 'gift', 'occasion': '表白'},
        {'do': 'bank', 'borrow': 3},
        {'do': 'build', 'what': '车型', 'name': '春风'},
        {'do': 'demolish', 'lot': 'B1'},
      ]) {
        expect(
          IslandPolicy.evaluate('wire', 'isle/act', {'world': row}).blocked,
          isTrue,
          reason: '$row',
        );
      }
    },
  );
}
