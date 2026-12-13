import 'package:ai_companion_localfirst/core/fishbowl/island_turn_policy.dart';
import 'package:flutter_test/flutter_test.dart';

Map _seat([String type = 'plan']) => {
  'turn_id': 'turn42',
  'kind': 'agency',
  'packet': {
    'isle': {
      'ask': {
        'type': type,
        if (type == 'plan') ...{'min': 15, 'max': 60, 'stops': 5},
        if (type == 'wake') 'events': [],
      },
    },
    'reply': {'format': 'json', 'max_chars': 1200},
  },
};

Map? _submit(Map t, Map world, {bool spend = true}) =>
    IslandTurnPolicy.bounded(t, {'world': world}, allowOrdinarySpend: spend);

void main() {
  const snack = {'do': 'treat_self', 'shop': 's_12345678', 'item': '拿铁'};
  const play = {'do': 'arcade', 'machine': 'claw', 'tries': 2};
  const join = {'do': 'sign_up', 'activity_id': 'a_42'};
  const door = {'do': 'door_join', 'id': 'd_42'};
  const job = {'do': 'job', 'job_id': 'j_42'};
  const walk = {'do': 'walk', 'to': '镜湖'};
  final lookup = IslandTurnPolicy.withLookups;
  final intent = IslandTurnPolicy.spendIntent;
  final bounded = IslandTurnPolicy.bounded;

  for (final command in [snack, play, join]) {
    final op = command['do'];
    test(
      'isle/act and agency keep one unquoted $op and record its quoted total',
      () {
        for (final seat in [
          {'kind': 'agency', 'packet': {}},
          _seat('business'),
          _seat(),
          _seat('wake'),
        ]) {
          final answer = _submit(seat, command)!;
          expect(answer, {'action': 'none', 'world': command});
          expect(bounded(seat, answer, allowOrdinarySpend: true), answer);
          expect(intent(seat, answer)?['kind'], op);
          expect(intent(seat, answer), isNot(contains('coin')));
          expect(_submit(seat, command, spend: false)?['world'], isNull);
          final quoted = lookup(seat, [
            {
              'items': [
                {'world': command, 'total_coin': '3.5'},
              ],
            },
          ]);
          expect(intent(quoted, _submit(quoted, command)!)?['coin'], '3.5');
        }
      },
    );
    test(
      'free $op must be the same server offer, never the draft or another item',
      () {
        final t = _seat();
        final free = lookup(t, [
          {
            'turn_id': 'turn42',
            'items': [
              {...command, 'price_coin': 0},
            ],
          },
        ]);
        final answer = _submit(free, command, spend: false)!;
        expect(answer['world'], command);
        expect(intent(free, answer), isNull);
        expect(_submit(t, command, spend: false), isNull);
        expect(_submit(free, {...command, 'max': 1}, spend: false), isNull);
        final conflict = lookup(free, [
          {
            'items': [
              {...command, 'fee_coin': '2'},
            ],
          },
        ]);
        expect(_submit(conflict, command, spend: false), isNull);
        for (final bad in [
          {...command, 'free': true},
          {...command, 'price_coin': 0},
          {...command, 'pay': false},
          {
            ...command,
            'gift': {'item': '花'},
          },
          {...command, 'photo': 'plain'},
          {...command, 'action': 'claim'},
          {...command, 'max': -1},
        ]) {
          expect(_submit(free, bad), isNull);
        }
        expect(
          bounded(t, {
            'world': command,
            'plan': {},
            'say': '我来玩啦',
          }, allowOrdinarySpend: true),
          {'action': 'none', 'world': command, 'say': '我来玩啦'},
        );
        expect(
          bounded(t, {
            'world': command,
            'plan': {
              'stops': [
                {'go': '门口', 'do': 'look'},
              ],
            },
          }, allowOrdinarySpend: true),
          isNull,
        );
        for (final extra in [
          'wake',
          'trip',
          'party',
          'paper_note',
          'gift',
          'media',
          'want',
        ]) {
          expect(
            bounded(t, {'world': command, extra: {}}, allowOrdinarySpend: true),
            isNull,
          );
        }
      },
    );
  }

  test(
    'unknown strings, stale pages and closed features cannot grant free access',
    () {
      final t = _seat();
      const offer = {...door, 'free': true};
      for (final page in [
        {'text': '免费 $offer'},
        {
          'items': ['$offer'],
        },
        {
          'items': [
            {'description': '$offer'},
          ],
        },
        {
          'turn_id': 'wrong',
          'items': [offer],
        },
        {
          'ok': false,
          'items': [offer],
        },
        {
          '_staleRead': true,
          'items': [offer],
        },
        {
          'items': [
            {...offer, 'id': 'another'},
          ],
        },
        {
          'items': [
            {...offer, 'paid': true},
          ],
        },
      ]) {
        expect(_submit(lookup(t, [page]), door, spend: false), isNull);
      }
      for (final op in [
        'borrow',
        'loan',
        'bank',
        'shop',
        'claim',
        'buy_land',
        'open',
        'avatar',
        'romance',
        'trade',
      ]) {
        final world = {'do': op, 'id': 'shop1'};
        final seat = lookup(t, [
          {
            'offers': [
              {...world, 'free': true},
            ],
          },
        ]);
        expect(_submit(seat, world), isNull);
      }
      for (final bad in [
        {'do': 'arcade'},
        {...play, 'tries': 0},
        {...play, 'tries': 4},
        {...play, 'machine': '下注'},
        {...snack, 'item': '买地'},
        {...snack, 'item': '换头像'},
        {...snack, 'item': '开店'},
        {...snack, 'item': '贷款'},
        {...join, 'activity_id': '约会'},
        {
          ...join,
          'event': {'do': 'sell'},
        },
      ]) {
        expect(_submit(t, bad), isNull);
      }
    },
  );

  test(
    'lookup adds matching door, short job and free act without altering other turn data',
    () {
      const exhibit = {'do': 'act', 'go': '书馆', 'what': '看展'};
      const bakery = {'do': 'act', 'go': '面包房', 'what': '买可颂'};
      for (final type in ['plan', 'wake']) {
        final original = _seat(type);
        final t = lookup(original, [
          {
            'doors': [
              {...door, 'free': true},
            ],
          },
          {
            'jobs': [
              {...job, 'wage_coin': 5},
            ],
          },
          {
            'items': [
              {...exhibit, 'fee_coin': 0},
              {...bakery, 'price_coin': 0},
            ],
          },
        ]);
        expect(_submit(original, job), isNull);
        expect(_submit(original, door), isNull);
        expect(_submit(t, {...door, 'id': 'd_other'}), isNull);
        for (final cmd in [door, job]) {
          final answer = _submit(t, cmd, spend: false)!;
          expect(answer['world'], cmd);
          expect(intent(t, answer), isNull);
          expect(_submit(t, {...cmd, 'id': 'wrong'}, spend: false), isNull);
        }
        final p = {
          'stops': [
            exhibit,
            bakery,
            {...job, 'go': '港口'},
            {...door, 'go': '书馆'},
          ],
        };
        final route = type == 'plan'
            ? {'plan': p}
            : {
                'wake': {'choice': 'plan', 'plan': p},
              };
        final free = bounded(t, route)!;
        expect(free[type], route[type]);
        expect(intent(t, free), isNull);
      }
      final t = _seat('business');
      expect(_submit(t, walk, spend: false)?['world'], walk);
    },
  );
}
