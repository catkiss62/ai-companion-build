import 'package:ai_companion_localfirst/core/fishbowl/island_coin_ledger.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_wallet.dart';
import 'package:ai_companion_localfirst/core/fishbowl/policy/island_policy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _bread = {'go': '麦香面包房', 'do': 'act', 'what': '买可颂', 'stay': 15};
const _meal = {'go': '港口', 'do': 'act', 'what': '吃鱼面', 'stay': 15};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const first = {..._bread, 'price_coin': 1};
  const second = {..._meal, 'price_coin': 1};
  const cash = {..._meal, 'price_yuan': '0.02'};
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
      final verdict = IslandPolicy.evaluate(
        'turn',
        'agency',
        {
          'plan': {
            'doing': '先去吃点东西',
            'stops': [_bread, _meal],
          },
        },
        context: {
          'packet': {
            'isle': {
              'ask': {'type': 'plan', 'stops': 8, 'offers': offers},
            },
          },
        },
      );
      return db.transaction(
        (txn) => IslandCoinLedger.reserve(
          txn,
          'f',
          id,
          epoch,
          now,
          now.millisecondsSinceEpoch + 30000,
          verdict.charge!,
          dispatch: true,
        ),
      );
    }

    Future<void> send(List offers) async {
      expect(await reserve('order', offers), true);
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
      'combined direct fees and coin costs can exceed the reference',
      () async {
        expect(
          await reserve('tooMuch', [
            {...first, 'price_coin': 99},
            cash,
          ]),
          true,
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
        expect((await budget())['coinReferenceUsed'], '0');
        expect((await budget())['coinLeft'], '99');
        expect((await budget())['coinPending'], 1);
        expect(
          await reserve('excess', [
            {...first, 'price_coin': 99},
            second,
          ]),
          true,
        );
        expect((await budget())['coinReferenceLeft'], '100');
        await db.update('island_coin_orders', {
          'phase': 'cancelled',
        }, where: "turn='excess'");
        now = now.add(const Duration(seconds: 121));
        expect((await budget())['coinLeft'], '99');
        await result({'receipt_id': 'paid1', 'spent_coin': 1});
        await result({'receipt_id': 'paid2', 'spent_coin': 110});
        await result({'receipt_id': 'paid2', 'spent_coin': 110});
        expect((await budget())['coinPending'], 0);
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
      'a combined coin quote and photo fee remains a single charge even over reference',
      () async {
        Future<bool> hold(String id, String amount) => db.transaction(
          (txn) => IslandCoinLedger.reserve(
            txn,
            'f',
            id,
            epoch,
            now,
            now.millisecondsSinceEpoch + 30000,
            {
              'kind': 'known',
              'coin': amount,
              'yuan': '0.02',
              'additiveYuan': true,
            },
            dispatch: true,
          ),
        );
        expect(await hold('over', '99'), true);
        expect(await hold('fits', '98'), true);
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
