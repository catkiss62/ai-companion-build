import 'package:ai_companion_localfirst/core/fishbowl/island_coin_ledger.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Database db;
  late IslandStore store;
  late DateTime now;

  setUp(() async {
    now = DateTime.utc(2026, 12, 13, 8);
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 12,
        singleInstance: false,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    store = IslandStore(open: () async => db);
    await store.save('f', {'id': 'f'}, now);
    await store.setEnabled('f', true);
    await store.autonomy('f', true);
  });
  tearDown(() async => db.close());

  Future<int> epoch() async =>
      (await store.profile('f', withBudget: false))['epoch'] as int;
  Future<Map<String, dynamic>> budget() =>
      IslandCoinLedger.summary(db, 'f', now);
  Future<void> price([String rate = '0.004']) => IslandCoinLedger.sync(
    db,
    'f',
    now,
    {'coinRate': rate, 'coinBalance': '123.5'},
  );
  Future<bool> stage(
    String id, {
    String? coins,
    String? yuan,
    String kind = 'act',
  }) async {
    final guard = await epoch();
    return db.transaction(
      (txn) => IslandCoinLedger.reserve(
        txn,
        'f',
        id,
        guard,
        now,
        now.millisecondsSinceEpoch + 180000,
        {'kind': kind, 'coin': ?coins, 'yuan': ?yuan},
      ),
    );
  }

  // Seed the sent phase from v13. New dispatch, duplicate prevention and
  // generation checks run through the production bridge in ledger_a_test.
  Future<bool> send(String id) async =>
      (await db.rawUpdate(
        "UPDATE island_coin_orders SET phase='sent',sent_at=? WHERE fish=? AND turn=? AND phase='reserved'",
        [now.millisecondsSinceEpoch, 'f', id],
      )) ==
      1;
  Future<void> settle(
    String id, {
    String? coins,
    String? yuan,
    String kind = 'purchase',
    String state = 'done',
    String? receipt,
    DateTime? at,
  }) => IslandCoinLedger.observe(db, 'f', now, {
    'turn': id,
    'kind': kind,
    'finalState': state,
    'coins': ?coins,
    'yuan': ?yuan,
    'receipt': ?receipt,
    'at': (at ?? now).millisecondsSinceEpoch,
  });
  Future<void> oldHold(String id, int cents) => db.insert(
    'island_spend_holds',
    {'fish': 'f', 'turn': id, 'day': '2026-12-13', 'micros': cents * 10000},
  );

  test(
    'v11 upgrade is repeatable and preserves direct reservations and preferences',
    () async {
      await store.configure('f', 90, islandQuotas);
      await oldHold('gift', 10);
      await db.execute('DROP TABLE island_coin_orders');
      await db.execute('DROP TABLE island_coin_days');
      await IslandStore.upgrade(db, 11, 12);
      await IslandStore.upgrade(db, 11, 12);
      await price();
      expect((await budget())['coinLimit'], '225');
      expect((await budget())['coinLeft'], '200');
      expect(await store.heldMicros('f'), 100000);
    },
  );

  test(
    'first reliable daily quote is fixed, prices reset at Beijing midnight',
    () async {
      await store.save('f', {
        'id': 'f',
        'coinRate': '0.01',
        'coinBalance': '120',
        'coinWalletStale': true,
      }, now);
      expect(await IslandCoinLedger.active(db, 'f', now), isFalse);
      final provisional = await budget();
      expect(provisional['coinRateDay'], isNull);
      expect(provisional['coinRateMissing'], true);
      expect(provisional['coinRateEstimate'], '0.004');
      expect(provisional['coinLimit'], '250');
      await store.save('f', {
        'id': 'f',
        'coinRate': '0.0040',
        'coinBalance': '130',
      }, now);
      await price('0.005');
      final f = await store.profile('f', at: now);
      expect(f['coinRateDay'], '0.004');
      expect(f['coinLimit'], '250');
      expect(
        (await store.profile('f', withBudget: false)).containsKey('coinLeft'),
        isFalse,
      );
      now = DateTime.utc(2026, 12, 13, 16);
      expect(await IslandCoinLedger.active(db, 'f', now), isFalse);
      await price('0.005');
      expect((await budget())['coinLimit'], '200');
    },
  );

  test(
    'fractional coins are aggregated without per-purchase rounding',
    () async {
      await price('0.00405');
      expect((await budget())['coinLimit'], '246.91358');
      for (final id in ['a', 'b']) {
        expect(await stage(id, coins: '0.000001'), isTrue);
        expect(await send(id), isTrue);
        await settle(id, coins: '0.000001');
      }
      final result = await budget();
      expect(result['coinSpent'], '0.000002');
      expect(result['coinLeft'], '246.913578');
      expect(result['localLeftMicros'], 999999);
      expect(await stage('overflow', coins: '246.913579'), isTrue);
      expect(await stage('exact', coins: '246.913578'), isTrue);
    },
  );

  test(
    'wallet conversions and other fish spending are not purchases here',
    () async {
      await price();
      await settle('x', kind: 'exchange', coins: '50', yuan: '0.2');
      await settle('other', coins: '120');
      await IslandCoinLedger.sync(db, 'f', now, {'coinBalance': '1.2'});
      expect((await budget())['coinLeft'], '250');
      await oldHold('one', 100);
      expect(await stage('two', coins: '1'), isTrue);
    },
  );

  test(
    'direct debit and pending gift count once, host total remains independent',
    () async {
      await price();
      await oldHold('a', 20);
      expect((await budget())['coinLeft'], '200');
      // A v12 direct gift needs the matching historical turn to settle.
      await db.insert('island_turns', {
        'fish': 'f',
        'turn': 'a',
        'answer': '{}',
        'expires': now.millisecondsSinceEpoch,
        'sent': 1,
      });
      await store.settleHold('f', 'a', {
        'action': 'gift',
        'state': 'done',
        'ok': true,
        'spent_yuan': '0.20',
      });
      expect((await budget())['coinLeft'], '200');
      expect(await stage('b', coins: '100'), isTrue);
      expect((await budget())['coinLeft'], '100');
      expect(await send('b'), isTrue);
      await settle('b', coins: '100', yuan: '0.40');
      expect((await budget())['coinLeft'], '100');
      expect(await stage('too_much', yuan: '0.41'), isTrue);
      expect(await stage('ok', yuan: '0.40'), isTrue);
      expect((await budget())['coinLeft'], '0');
      expect((await budget())['coinDirectEquivalent'], '50');
      expect((await budget())['coinReferenceUsed'], '150');
      expect((await budget())['coinReferenceLeft'], '100');
    },
  );

  test(
    'an exchange cannot satisfy an order; full cost replaces an earlier top-up',
    () async {
      await price();
      expect(await stage('t', kind: 'door_join'), isTrue);
      expect(await send('t'), isTrue);
      await settle('t', kind: 'exchange', coins: '2', yuan: '0.008');
      expect((await budget())['coinPending'], 1);
      await settle('t', kind: 'other', yuan: '0.008', receipt: 'rid');
      expect((await budget())['coinLeft'], '248');
      final charge = {
        'kind': 'purchase',
        'receipt': 'rid',
        'finalState': 'done',
        'coins': '6',
        'yuan': '0.008',
        'at': now.millisecondsSinceEpoch,
      };
      await IslandCoinLedger.observe(db, 'f', now, charge);
      await IslandCoinLedger.observe(db, 'f', now, charge);
      await settle('t', coins: '80', receipt: 'rid');
      await IslandCoinLedger.cancelReserved(db, 'f', turn: 't');
      expect((await budget())['coinLeft'], '244');
      expect((await budget())['coinSpent'], '6');
      await settle('t', kind: 'refund', state: 'refund', receipt: 'rid');
      await IslandCoinLedger.observe(db, 'f', now, charge);
      expect((await budget())['coinLeft'], '250');
    },
  );

  test(
    'stale bills and contradictory IDs cannot settle a pending order',
    () async {
      await price();
      expect(await stage('a', coins: '30'), isTrue);
      expect(await send('a'), isTrue);
      expect(await stage('b', coins: '40'), isTrue);
      expect(await send('b'), isTrue);
      await settle('a', state: 'pending', receipt: 'receipt-a');
      await settle('b', state: 'pending', receipt: 'receipt-b');
      await settle('a', receipt: 'receipt-b', coins: '12');
      final row = {
        'finalState': 'done',
        'turn': 'a',
        'kind': 'purchase',
        'coins': '18',
      };
      await IslandCoinLedger.observe(db, 'f', now, {
        ...row,
        'fish_id': 'someone',
      });
      await IslandCoinLedger.sync(db, 'f', now, {
        'coinHistoryStale': true,
        'coinHistory': [row],
      });
      expect((await budget())['coinSpent'], '0');
      expect((await budget())['coinPending'], 2);
      await IslandCoinLedger.sync(db, 'f', now, {
        'coinWalletStale': true,
        'coinHistory': [row],
      });
      await settle('b', state: 'refused');
      expect((await budget())['coinSpent'], '18');
      expect((await budget())['coinPending'], 0);
    },
  );

  test(
    'concurrent unpriced orders never freeze another purchase; only exact repeats fail',
    () async {
      await price();
      final wins = await Future.wait([stage('a'), stage('b')]);
      expect(wins, [true, true]);
      const id = 'a';
      await IslandCoinLedger.cancelReserved(db, 'f', turn: 'b');
      expect(await send(id), isTrue);
      await IslandCoinLedger.cancelReserved(db, 'f', turn: id);
      expect((await budget())['coinPending'], 1);
      expect(await send(id), isFalse);
      now = now.add(const Duration(seconds: 119));
      expect((await budget())['coinLeft'], '250');
      expect(await stage('next'), isTrue);
      now = now.add(const Duration(seconds: 1));
      expect(await stage('next'), isFalse);
      expect(await send(id), isFalse);
      await IslandCoinLedger.cancelReserved(db, 'f', turn: 'next');
      await settle(id, coins: '25');
      expect((await budget())['coinLeft'], '225');
    },
  );

  test(
    'priced sent actions reserve until midnight; late receipts use payment day',
    () async {
      await price();
      final old = now;
      expect(await stage('a', coins: '200'), isTrue);
      expect(await send('a'), isTrue);
      now = now.add(const Duration(hours: 2));
      expect(await stage('b', coins: '51'), isTrue);
      now = DateTime.utc(2026, 12, 13, 16, 1);
      await price();
      expect((await budget())['coinLeft'], '250');
      await settle('a', coins: '205', at: old);
      expect((await budget())['coinLeft'], '250');
      final past = await IslandCoinLedger.summary(db, 'f', old);
      expect(past['coinLeft'], '0'); // the pending 51 is only projected
      expect(past['coinReferenceLeft'], '45');
      expect(past['coinReferenceUsed'], '205');
      expect(await stage('a'), isFalse);
    },
  );

  test(
    'a missing first exchange rate displays a provisional reference, never a veto',
    () async {
      await store.configure('f', 150, islandQuotas);
      final provisional = await budget();
      expect(provisional['coinRateDay'], isNull);
      expect(provisional['coinRateMissing'], true);
      expect(provisional['coinLimit'], '375');
      expect(await stage('large', coins: '376'), isTrue);
      expect((await budget())['coinReferenceLeft'], '375');
      await IslandCoinLedger.cancelReserved(db, 'f', turn: 'large');
      expect(await stage('small', coins: '7'), isTrue);
      expect((await budget())['coinLeft'], '368');
      await price('0.005');
      expect((await budget())['coinLeft'], '293');
      expect((await budget())['coinRateEstimated'], isNull);
    },
  );

  test(
    'known coin amount never costs zero when an exchange quote is missing',
    () async {
      expect((await budget())['coinRateMissing'], true);
      expect(await stage('known', coins: '50000'), isTrue);
      expect(await stage('yuan', yuan: '0.01'), isTrue);
      expect(await stage('unknown', kind: 'open'), isTrue);
      expect(
        (await db.query(
          'island_coin_orders',
          where: "turn='known'",
        )).single['coins'],
        50000 * 1000000,
      );
    },
  );

  test(
    'price unavailable permits a turn, late quote accounts for actual coins',
    () async {
      expect(await stage('t', kind: 'treat'), isTrue);
      expect(await send('t'), isTrue);
      await settle('t', coins: '251');
      expect((await budget())['coinSpent'], '251');
      final provisional = await budget();
      expect(provisional['coinRateMissing'], true);
      expect(provisional['coinRateEstimated'], true);
      expect(provisional['coinLeft'], '0');
      await price();
      expect((await budget())['coinLeft'], '0');
      expect(await stage('b'), isTrue);
      expect(await stage('gift', yuan: '0.01'), isTrue);
    },
  );

  test('zero tickets do not imply zero coins', () async {
    await price();
    expect(await stage('t', coins: '6'), isTrue);
    expect(await send('t'), isTrue);
    await settle('t', kind: 'other', yuan: '0');
    expect((await budget())['coinPending'], 1);
    expect((await budget())['coinLeft'], '244');
    await settle('t', coins: '0', yuan: '0');
    expect((await budget())['coinPending'], 0);
    expect((await budget())['coinLeft'], '250');
  });

  test(
    'changing budget preserves a sent charge even when the new cap is lower',
    () async {
      await price();
      expect(await stage('t', coins: '75'), isTrue);
      expect(await send('t'), isTrue);
      await store.configure('f', 20, islandQuotas);
      expect(await send('t'), isFalse);
      expect(await stage('a', coins: '2'), isTrue);
      await IslandCoinLedger.cancelReserved(db, 'f', turn: 'a');
      await settle('t', coins: '60');
      expect((await budget())['coinSpent'], '60');
      expect((await budget())['coinLeft'], '0');
      await store.configure('f', 100, islandQuotas);
      expect((await budget())['coinLeft'], '190');
    },
  );
}
