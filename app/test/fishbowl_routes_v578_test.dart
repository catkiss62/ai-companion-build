// Two stations may each have a cost. Only the server's offers grant a free
// exception. These fixtures exercise decisions and real in-memory reservations.
import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_coin_ledger.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_turn_policy.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_wallet.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _bread = {'go': '麦香面包房', 'do': 'act', 'what': '买可颂', 'stay': 15};
const _meal = {'go': '港口', 'do': 'act', 'what': '吃鱼面', 'stay': 15};
const _tea = {'go': '茶铺', 'do': 'act', 'what': '热茶', 'stay': 15};
const _lake = {'go': '镜湖', 'do': 'look'};
Map _seat(List offers, {bool wake = false}) => {
  'kind': 'agency',
  'packet': {
    'fish_id': 'f',
    'isle': {
      'ask': {'type': wake ? 'wake' : 'plan', 'stops': 8, 'offers': offers},
    },
    'reply': {'format': 'json', 'max_chars': 1500},
  },
};

Map<String, Object?>? _plan(
  Map turn,
  List stops, {
  bool wake = false,
  bool spend = true,
}) {
  final plan = {'doing': '先去吃点东西', 'stops': stops};
  return IslandTurnPolicy.bounded(
    turn,
    wake
        ? {
            'wake': {'choice': 'plan', 'plan': plan},
          }
        : {'plan': plan},
    allowOrdinarySpend: spend,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final intent = IslandTurnPolicy.spendIntent;
  const first = {..._bread, 'price_coin': 1};
  const second = {..._meal, 'price_coin': 1};
  const free = {..._tea, 'free': true};
  const cash = {..._meal, 'price_yuan': '0.02'};

  for (final wake in [false, true]) {
    test('two 1-coin stations survive, wake=$wake', () {
      final t = _seat([first, second], wake: wake);
      final answer = _plan(t, [_bread, _meal], wake: wake)!;
      final p =
          (wake ? (answer['wake'] as Map)['plan'] : answer['plan']) as Map;
      expect(p['stops'], [_bread, _meal]);
      expect(p['doing'], '先去吃点东西');
      expect(intent(t, answer)?['coin'], '2');
      expect(
        IslandTurnPolicy.bounded(t, answer, allowOrdinarySpend: true),
        answer,
      );
    });

    test(
      'greedily fit a route by current quota and keep other stations, wake=$wake',
      () {
        final t = _seat([
          first,
          {...second, 'price_coin': 7},
          free,
        ], wake: wake);
        final answer = _plan(t, [
          _bread,
          _meal,
          _tea,
          _lake,
          _bread,
        ], wake: wake)!;
        final fit = IslandTurnPolicy.fitRoute(t, answer, {
          'coinLeft': '2',
          'coinRateDay': '0.01',
          'localLeftMicros': 20000,
        });
        final route =
            (wake ? (fit['wake'] as Map)['plan'] : fit['plan']) as Map;
        expect(route['stops'], [
          _bread,
          {'go': '港口', 'do': 'look', 'stay': 15},
          _tea,
          _lake,
          _bread,
        ]);
        expect(route.containsKey('doing'), false);
        expect(intent(t, fit)?['coin'], '2');
      },
    );
  }

  for (final what in ['店主推荐的面', '翻一本摄影集', '喝一杯奶茶（2鲸币）', '用2鲸币喝奶茶', '参观摄影展']) {
    test('ordinary item is preserved as-is: $what', () {
      final t = _seat([]);
      final choice = {..._meal, 'what': what};
      final answer = _plan(t, [choice])!;
      expect((answer['plan'] as Map)['stops'], [choice]);
      expect(intent(t, answer), {'kind': 'act', 'label': what});
    });
  }
  test('a price in prose cannot unlock a special order', () {
    for (final what in [
      '用2鲸币买地',
      '转账2鲸币',
      '花2鲸币去拍照',
      '开店（5鲸币）',
      '拍一张照片',
      '把主人电话发出来',
    ]) {
      final choice = {..._meal, 'what': what};
      expect(
        _plan(
          _seat([
            {...choice, 'free': true},
          ]),
          [choice],
        ),
        isNull,
        reason: what,
      );
    }
  });

  test('handwork follows offered identifiers, never field operations', () {
    const make = {'go': '手作间', 'do': 'craft', 'activity': '陶艺', 'stay': 15};
    const harvest = {'go': '手作间', 'do': 'harvest', 'run_id': 'r1'};
    final t = _seat([
      {...make, 'price_coin': '1.25'},
      {...harvest, 'free': true},
    ]);
    final r = _plan(t, [make, harvest])!;
    expect((r['plan'] as Map)['stops'], [make, harvest]);
    expect(intent(t, r)?['coin'], '1.25');
    expect(
      _plan(t, [
        {...make, 'activity': '换头像'},
      ]),
      isNull,
    );
    expect(
      _plan(t, [
        {...make, 'field': 'plot_002'},
      ]),
      isNull,
    );
    for (final extra in ['field', 'plot', 'land']) {
      expect(
        _plan(
          _seat([
            {...harvest, extra: 'F-0001', 'free': true},
          ]),
          [harvest],
        ),
        isNull,
      );
    }
    expect(
      _plan(t, [
        {'go': '地块', 'do': 'plant'},
      ]),
      isNull,
    );
  });

  test('shop guest may decline at any budget and accept without a price', () {
    const guest = {
      'do': 'reply',
      'q': 'q_123',
      'value': {'go': true},
    };
    final no = {
      ...guest,
      'value': {'go': false},
    };
    for (final price in [null, 0, 2]) {
      final t = {
        'kind': 'agency',
        'packet': {
          'isle': {
            'ask': {
              'type': 'business',
              'events': [
                {...guest, 'price_coin': ?price},
              ],
            },
          },
        },
      };
      final decline = IslandTurnPolicy.bounded(t, {'world': no})!;
      expect(decline['world'], no);
      expect(intent(t, decline), null);
      final accept = IslandTurnPolicy.bounded(t, {
        'world': guest,
      }, allowOrdinarySpend: true)!;
      expect(accept['world'], guest);
      expect(intent(t, accept) == null, price == 0);
      expect(intent(t, accept)?['coin'], price == 2 ? '2' : null);
      expect(
        IslandTurnPolicy.bounded(t, {'world': guest})?['world'] != null,
        price == 0,
      );
      expect(
        IslandTurnPolicy.bounded(t, {
          'world': {...guest, 'event': 3},
        }, allowOrdinarySpend: true)?['world'],
        null,
      );
    }
  });

  test(
    'separate replies within a batch, preserve declines and free questions',
    () {
      const yes = {
        'q': 'q_1',
        'value': {'go': true},
      };
      const no = {
        'q': 'q_2',
        'value': {'go': false},
      };
      const other = {
        'q': 'q_3',
        'value': {'go': true},
      };
      const group = {
        'do': 'replies',
        'replies': [yes, no, other],
      };
      final t = {
        'kind': 'agency',
        'packet': {
          'isle': {
            'ask': {
              'type': 'business',
              'questions': [
                {'do': 'reply', ...yes, 'price_coin': 3},
                {'do': 'reply', ...no, 'price_coin': 5},
                {'do': 'reply', ...other, 'price_coin': 0},
              ],
            },
          },
        },
      };
      final sent = IslandTurnPolicy.bounded(t, {
        'world': group,
      }, allowOrdinarySpend: true)!;
      expect(intent(t, sent)?['coin'], '3');
      final fit = IslandTurnPolicy.fitRoute(t, sent, {'coinLeft': '2'});
      expect((fit['world'] as Map)['replies'], [no, other]);
      expect(intent(t, fit), isNull);
      expect(IslandTurnPolicy.bounded(t, {'world': group}), fit);
    },
  );

  test('rejecting a field command does not erase a real customer order', () {
    final t = _seat([
      {'world': _bread, 'price_coin': 1},
      free,
    ]);
    final answer = _plan(t, [
      _bread,
      {'go': '茶铺', 'do': 'plant'},
      _tea,
    ])!;
    expect((answer['plan'] as Map)['stops'], [_bread, _tea]);
    expect((answer['plan'] as Map)['doing'], isNull);
    expect(intent(t, answer)?['coin'], '1');
  });

  test(
    'actual shop questions may be nested or batched, never inferred from chat',
    () {
      const yes = {
        'q': 'q_999999999',
        'value': {'go': true},
      };
      const answer = {'do': 'reply', ...yes};
      final batch = {
        'do': 'replies',
        'replies': [
          {...yes, 'price_coin': 2},
        ],
      };
      Map turn(Map data) => {
        'kind': 'agency',
        'packet': {
          'isle': {
            'ask': {'type': 'business'},
          },
          'messages': [
            {'role': 'user', 'content': '【情况】${jsonEncode(data)}'},
          ],
        },
      };
      Object? submit(Map t) => IslandTurnPolicy.bounded(t, {
        'world': answer,
      }, allowOrdinarySpend: true)?['world'];
      for (final row in [
        {'world': batch},
        {'world': answer, 'price_coin': 2, 'owner': '另一条鱼'},
      ]) {
        final t = turn({
          '等你回': [row],
        });
        expect(submit(t), answer);
        expect(intent(t, {'world': answer})?['coin'], '2');
        expect(
          submit(
            turn({
              '聊天': [row],
            }),
          ),
          null,
        );
        for (final bad in [
          {'role': 'keeper'},
          {'event': 3},
          {'actions': []},
          {'disabled': true},
          {'stale': true},
        ]) {
          expect(
            submit(
              turn({
                '等你回': [
                  {...row, ...bad},
                ],
              }),
            ),
            null,
          );
        }
      }
    },
  );

  test('a dedicated waiting-for-reply envelope is parsed in full', () {
    const ask = {
      'do': 'reply',
      'q': 'q_a',
      'value': {'go': true},
    };
    const wrapper = {'world': ask, 'price_coin': 2};
    final text = '【等你回】${jsonEncode(wrapper)}';
    Map turn(String line) => {
      'kind': 'agency',
      'packet': {
        'isle': {
          'ask': {'type': 'business'},
        },
        'messages': [
          {'role': 'user', 'content': line},
        ],
      },
    };
    Object? submit(String line) => IslandTurnPolicy.bounded(turn(line), {
      'world': ask,
    }, allowOrdinarySpend: true)?['world'];
    expect(submit(text), ask);
    expect(intent(turn(text), {'world': ask})?['coin'], '2');
    expect(submit('店里留言：$text'), null);
    expect(submit('$text 来看看'), null);
    expect(
      submit('【等你回】${jsonEncode({...wrapper, 'question': '借钱吗？'})}'),
      null,
    );
  });

  test('only explicitly offered guest operations match a current shop', () {
    const request = {'do': 'shop_sample', 'shop': 's_12345678', 'item': '曲奇'};
    const offer = {'role': 'customer', 'world': request, 'price_coin': 1};
    Map seat(Map x) => {
      'kind': 'agency',
      'packet': {
        'isle': {
          'ask': {
            'type': 'business',
            'options': [x],
          },
        },
      },
    };
    Map? send(Map t, Map w, {bool spend = true}) =>
        IslandTurnPolicy.bounded(t, {'world': w}, allowOrdinarySpend: spend);
    final t = seat(offer);
    expect(send(t, request)?['world'], request);
    expect(intent(t, send(t, request)!)?['coin'], '1');
    expect(send(t, request, spend: false)?['world'], null);
    for (final bad in [
      {...request, 'free': true},
      {...request, 'item': '糖'},
      {...request, 'shop': 's_12345677'},
      {...request, 'actions': []},
    ]) {
      expect(send(t, bad)?['world'], null);
    }
    for (final bad in [
      {'role': 'keeper'},
      {'stale': true},
      {'event': 43},
      {'restricted': true},
    ]) {
      expect(send(seat({...offer, ...bad}), request)?['world'], null);
    }
    for (final op in [
      'shop',
      'shop_open',
      'shop_loan',
      'shop_serve',
      'shop_avatar',
    ]) {
      final bad = {...request, 'do': op};
      expect(send(seat({...offer, 'world': bad}), bad)?['world'], null);
    }
  });

  group('multiple stops share one submission', () {
    late Database db;
    late IslandStore store;
    late DateTime now;
    late int epoch;
    setUp(() async {
      now = DateTime.utc(2026, 12, 13, 8);
      db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: 13,
          singleInstance: false,
          onCreate: (db, _) => IslandStore.create(db),
        ),
      );
      store = IslandStore(open: () async => db);
      await store.save('f', {
        'id': 'f',
        'coinRate': '0.01',
        'coinBalance': '500',
      }, now);
      await store.setEnabled('f', true);
      await store.autonomy('f', true);
      epoch = (await store.profile('f', withBudget: false))['epoch'] as int;
    });
    tearDown(() async => db.close());
    Future<Map> budget() => IslandCoinLedger.summary(db, 'f', now);
    Future<bool> reserve(String id, List offers) async {
      final t = _seat(offers);
      final a = _plan(t, [_bread, _meal])!;
      return store.stageTurn(
        'f',
        id,
        a,
        now.millisecondsSinceEpoch + 30000,
        now,
        coinIntent: intent(t, a),
        coinEpoch: epoch,
      );
    }

    Future<void> send(List offers) async {
      expect(await reserve('order', offers), true);
      expect(await store.dispatch('f', 'order', epoch, now: now), true);
    }

    Future<void> result(Map data) async {
      final movement = IslandWallet.movement({
        'turn_id': 'order',
        'fish_id': 'f',
        'ok': true,
        'state': 'done',
        'ts': now.millisecondsSinceEpoch / 1000,
        ...data,
      })!;
      await IslandCoinLedger.observe(db, 'f', now, movement);
    }

    test(
      'reserved quotes, two unique receipts, no double count on replay or total',
      () async {
        await send([first, second]);
        expect(await reserve('order', [first, second]), false);
        expect((await budget())['coinLeft'], '98');
        expect((await budget())['coinSpent'], '0');
        const stop1 = {'receipt_id': 'r1', 'spent_coin': 1};
        const stop2 = {'receipt_id': 'r2', 'spent_coin': 1};
        await result(stop1);
        await result(stop1);
        expect((await budget())['coinSpent'], '1');
        expect((await budget())['coinLeft'], '98');
        await result(stop2);
        await result(stop2);
        expect((await budget())['coinSpent'], '2');
        expect((await budget())['coinPending'], 0);
        await result({
          'action': 'isle:plan',
          'receipt_id': 'rt',
          'spent_coin': 2,
        });
        expect((await budget())['coinSpent'], '2');
        await result({...stop1, 'state': 'refunded'});
        await result({...stop1, 'state': 'refunded'});
        expect((await budget())['coinSpent'], '1');
        expect((await budget())['coinLeft'], '99');
      },
    );
    test(
      'a final total replaces the quote, no double charge for a top-up',
      () async {
        await send([first, second]);
        await result({
          'action': 'isle:plan',
          'receipt_id': 'rt',
          'spent_coin': 3,
          'spent_yuan': '0.02',
        });
        expect((await budget())['coinSpent'], '3');
        expect((await budget())['coinLeft'], '97');
        expect((await budget())['coinPending'], 0);
      },
    );
    test(
      'combined direct ticket fees and coin costs check the same daily budget',
      () async {
        expect(
          await reserve('tooMuch', [
            {...first, 'price_coin': 99},
            cash,
          ]),
          false,
        );
        expect(
          await reserve('fits', [
            {...first, 'price_coin': 98},
            cash,
          ]),
          true,
        );
        expect((await budget())['coinLeft'], '0');
      },
    );
    test(
      'known portions still count for an unpriced route; late receipts are counted',
      () async {
        await send([first]);
        expect((await budget())['canSpend'], false);
        now = now.add(const Duration(seconds: 121));
        expect((await budget())['coinLeft'], '99');
        await result({'receipt_id': 'paid1', 'spent_coin': 1});
        await result({'receipt_id': 'paid2', 'spent_coin': 110});
        expect((await budget())['coinSpent'], '111');
        expect((await budget())['coinLeft'], '0');
      },
    );
    test('late station is attributed to its real payment day', () async {
      await send([first, second]);
      await result({'receipt_id': 'one', 'spent_coin': 1});
      now = DateTime.utc(2026, 12, 13, 16, 1);
      await result({'receipt_id': 'two', 'spent_coin': 3});
      expect((await budget())['coinSpent'], '3');
      expect((await budget())['coinLeft'], '97');
    });
    test(
      'a total after midnight only covers any remainder on the new day',
      () async {
        await send([first, second]);
        await result({'receipt_id': 'first', 'spent_coin': 1});
        now = DateTime.utc(2026, 12, 13, 16, 1);
        await result({'receipt_id': 'next', 'spent_coin': 2});
        await result({
          'action': 'isle:plan',
          'receipt_id': 'total',
          'spent_coin': 3,
        });
        expect((await budget())['coinSpent'], '2');
      },
    );

    test(
      'ticket top-up followed by the actual coin receipt replaces it',
      () async {
        await send([first, second]);
        await result({'receipt_id': 'r', 'spent_yuan': '0.01'});
        await result({'receipt_id': 'r', 'spent_coin': 2});
        await result({'receipt_id': 's', 'spent_coin': 1});
        expect((await budget())['coinSpent'], '3');
        expect((await budget())['coinLeft'], '97');
      },
    );

    test(
      'an early independent bill links by receipt once the turn is known',
      () async {
        await send([first, second]);
        await result({'turn_id': null, 'receipt_id': 'a', 'spent_coin': 1});
        await result({'receipt_id': 'a', 'spent_coin': 1});
        await result({'receipt_id': 'b', 'spent_coin': 1});
        expect((await budget())['coinSpent'], '2');
        expect((await budget())['coinPending'], 0);
      },
    );

    test(
      'an oversized or repeated item refund cannot reverse its neighbors',
      () async {
        await send([first, second]);
        await result({'receipt_id': 'a', 'spent_coin': 1});
        await result({'receipt_id': 'b', 'spent_coin': 1});
        await result({
          'receipt_id': 'a',
          'state': 'refunded',
          'spent_coin': 20,
        });
        now = now.add(const Duration(seconds: 30));
        await result({'receipt_id': 'a', 'state': 'refunded', 'spent_coin': 1});
        expect((await budget())['coinSpent'], '1');
      },
    );

    test('a receipt alone can identify a total when refunding', () async {
      await send([first, second]);
      await result({'action': 'isle:plan', 'receipt_id': 'a', 'spent_coin': 2});
      await result({
        'turn_id': null,
        'receipt_id': 'a',
        'state': 'refunded',
        'spent_coin': 1,
      });
      expect((await budget())['coinSpent'], '1');
    });

    test(
      'a combined coin quote and photo fee cannot spend separate budgets',
      () async {
        Future<bool> hold(String id, String amount) => store.stageTurn(
          'f',
          id,
          {
            'world': {'do': 'trip'},
          },
          now.millisecondsSinceEpoch + 30000,
          now,
          coinIntent: {
            'kind': 'trip',
            'coin': amount,
            'yuan': '0.02',
            'additiveYuan': true,
          },
          coinEpoch: epoch,
        );
        expect(await hold('over', '99'), false);
        expect(await hold('fits', '98'), true);
        expect((await budget())['coinLeft'], '0');
        expect(await store.dispatch('f', 'fits', epoch, now: now), true);
        expect((await budget())['coinLeft'], '0');
      },
    );

    test('different buyer cannot claim a route result', () async {
      await send([first, second]);
      await result({
        'fish_id': 'other',
        'receipt_id': 'wrong',
        'spent_coin': 50,
      });
      expect((await budget())['coinLeft'], '98');
      expect((await budget())['coinSpent'], '0');
    });
  });
}
