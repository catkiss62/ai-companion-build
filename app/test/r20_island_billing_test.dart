import 'package:ai_companion_localfirst/core/fishbowl/island_coin_ledger.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_wallet.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Database db;
  late int epoch;
  const fish = 'f_test';
  final now = DateTime.utc(2026, 12, 13, 8);
  final seconds = now.millisecondsSinceEpoch ~/ 1000;

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
        options: OpenDatabaseOptions(version: 13, singleInstance: false,
            onCreate: (db, _) => IslandStore.create(db)));
    final store = IslandStore(open: () async => db);
    await store.save(fish, {'id': fish}, now);
    await store.setEnabled(fish, true);
    await store.autonomy(fish, true);
    epoch = (await store.profile(fish, withBudget: false))['epoch'] as int;
    await IslandCoinLedger.sync(db, fish, now, {'coinRate': '0.01'});
  });
  tearDown(() => db.close());

  Future<void> receipt(Map row) async {
    final movement = IslandWallet.movement({
      'fish_id': fish, 'action': 'isle:act', 'ok': true, 'ts': seconds,
      'state': 'refunded', ...row,
    });
    await IslandCoinLedger.observe(db, fish, now, movement!);
  }

  Future<void> pay(String id, {bool tickets = false, bool route = false}) async {
    expect(await IslandCoinLedger.reserve(db, fish, id, epoch, now,
        now.millisecondsSinceEpoch + 120000, {
          if (tickets) 'yuan': '0.40' else 'coin': '40',
          if (route) 'parts': [{'coin':'20'}, {'coin':'20'}],
        }, dispatch: true), isTrue);
    await receipt({'turn_id': id, 'receipt_id': 'r$id', 'state': 'done',
      if (tickets) 'spent_yuan': '0.40' else 'spent_coin': 40});
  }

  Future<void> statement(Map row) async {
    final wallet = IslandWallet.snapshot(null, {
      'fish_id': fish, 'currency': 'CNY',
      'items': [{'kind': 'isle_coin', 'coin': -5, 'ts': seconds,
        'receipt_id': 'rA', 'id': 'line1', ...row}],
    });
    expect(wallet['coinHistory'], hasLength(1));
    await IslandCoinLedger.sync(db, fish, now, {...wallet, 'coinStatementFish': fish});
  }

  Future<Object?> used() async =>
      (await IslandCoinLedger.summary(db, fish, now))['coinReferenceUsed'];

  for (final first in [true, false]) {
    for (final route in [false, true]) {
      test('one partial refund across receipt and bill (bill first $first, route $route)', () async {
        await pay('A', route: route);
        if (first) await statement({});
        await receipt({'turn_id': 'A', 'receipt_id': 'rA', 'spent_coin': 5});
        await statement({});
        await receipt({'turn_id': 'A', 'receipt_id': 'rA', 'spent_coin': 5});
        expect(await used(), '35');
        await statement({'id': 'line2'});
        expect(await used(), '30'); // Different stable bill, same amount and time.
        await receipt({'turn_id': 'A', 'receipt_id': 'rA', 'spent_coin': 5, 'ts': seconds - 1});
        expect(await used(), '25');
      });
    }
  }

  for (final route in [true, false]) {
    test('refund ID survives a later posting time, scoped per order (route $route)', () async {
      await pay('A', route: route);
      await receipt({'receipt_id': 'rA', 'refund_id': 'refund1', 'turn_id':'A', 'spent_coin': 5});
      await statement({'refund_id': 'refund1', 'ts': seconds + 1});
      expect(await used(), '35');
      await statement({'id': 'line2', 'refund_id': 'refund2', 'ts': seconds + 1});
      expect(await used(), '30');
      await pay('B');
      await receipt({'turn_id': 'B', 'refund_id': 'refund1', 'spent_coin': 5});
      expect(await used(), '65');
    });
  }

  test('ticket refunds use their own currency and stay on the original paid day', () async {
    await pay('A', tickets: true);
    await receipt({'turn_id': 'A', 'spent_yuan': '0.05'});
    await statement({'kind': 'isle', 'coin': 0, 'amount_yuan': '-0.05'});
    expect(await used(), '35');
    expect((await IslandCoinLedger.summary(db, fish, now.add(const Duration(days: 1))))
        ['coinReferenceUsed'], '0');
  });
}
