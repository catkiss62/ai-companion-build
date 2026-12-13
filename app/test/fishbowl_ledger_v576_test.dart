import 'package:ai_companion_localfirst/core/fishbowl/island_coin_ledger.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_wallet.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Database db;
  late IslandStore store;
  late DateTime now;
  const fish = 'f_test';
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
    await store.save(fish, {'id': fish}, now);
    await store.setEnabled(fish, true);
    await store.autonomy(fish, true);
  });
  tearDown(() => db.close());

  Future<Map<String, dynamic>> budget() =>
      IslandCoinLedger.summary(db, fish, now);
  Future<void> sync(Map wallet) => IslandCoinLedger.sync(db, fish, now, wallet);
  Future<void> price() => sync({'coinRate': '0.01'});
  Future<bool> stage(String id, {String kind = 'act', String? coins}) async =>
      store.stageTurn(
        fish,
        id,
        {'action': 'none'},
        now.millisecondsSinceEpoch + 30000,
        now,
        coinIntent: {'kind': kind, 'coin': ?coins},
        coinEpoch: (await store.profile(fish, withBudget: false))['epoch'],
      );
  Future<void> send(String id, {String kind = 'act'}) async {
    expect(await stage(id, kind: kind), isTrue);
    expect(
      await store.dispatch(
        fish,
        id,
        (await store.profile(fish, withBudget: false))['epoch'],
        now: now,
      ),
      isTrue,
    );
  }

  Map<String, dynamic> row(int offset, int n, {String label = '「茶铺」 · 绿茶'}) => {
    'kind': 'isle_coin',
    'amount_yuan': '0',
    'coin': n,
    'ts': now.millisecondsSinceEpoch ~/ 1000 - offset,
    'label': label,
  };
  Future<void> statement(List<Map> rows, {String? owner = fish}) async {
    final wallet = IslandWallet.snapshot(null, {
      'fish_id': ?owner,
      'currency': 'CNY',
      'items': rows,
    });
    if (owner != null) wallet['coinStatementFish'] = owner;
    await sync(wallet);
  }

  Future<void> observe(Map raw) async {
    final item = IslandWallet.movement(raw);
    if (item != null) await IslandCoinLedger.observe(db, fish, now, item);
  }

  Map paid(String id, int n) => {
    'ok': true,
    'state': 'done',
    'action': 'isle:act',
    'turn_id': id,
    'spent_coin': n,
    'spent_yuan': '0',
    'ts': now.millisecondsSinceEpoch ~/ 1000,
  };

  test(
    'v13 addition is repeatable and retains old statement and order',
    () async {
      await price();
      await send('held');
      await db.rawUpdate(
        'UPDATE island_coin_days SET statement=7000000 WHERE fish=?',
        [fish],
      );
      await db.execute('DROP TABLE island_coin_entries');
      await IslandStore.upgrade(db, 12, 13);
      await IslandStore.upgrade(db, 12, 13);
      expect((await budget())['coinSpent'], '7');
      expect((await budget())['coinPending'], 1);
      await observe(paid('held', 10));
      expect((await budget())['coinSpent'], '10');
    },
  );

  test(
    'rolling pages, repeated and out-of-order pages never restore an exhausted limit',
    () async {
      await price();
      final first = [for (var i = 1; i < 20; i++) row(i, 1), row(20, 81)];
      await statement(first);
      expect((await budget())['coinSpent'], '100');
      final second = [row(0, 1), ...first.take(19)];
      await statement(second);
      await statement(second);
      await statement(first.reversed.toList());
      expect((await budget())['coinSpent'], '101');
      expect((await budget())['coinLeft'], '0');
      expect(await stage('again', coins: '1'), isFalse);
      now = now.add(const Duration(days: 1));
      await statement(second);
      expect((await budget())['coinSpent'], '0');
    },
  );

  test(
    'equal time and price retain distinct labels, multiplicity and stable line IDs',
    () async {
      final one = row(0, 6), two = row(0, 6, label: '「茶铺」 · 红茶');
      await statement([one]);
      await statement([two]);
      await statement([one, two, one]);
      await statement([two, one, one]);
      expect((await budget())['coinSpent'], '18');
      await statement([
        {...row(1, 4), 'id': 'line1'},
        {...row(1, 4), 'id': 'line1'},
      ]);
      expect((await budget())['coinSpent'], '22');
      expect(
        (await db.query('island_coin_entries')).toString(),
        isNot(contains('茶铺')),
      );
    },
  );

  test(
    'only an attributed charge counts, including an older device’s named purchase',
    () async {
      final charge = {...row(0, 6), 'receipt_id': 41};
      await statement([charge], owner: null);
      await statement([charge], owner: 'other');
      await statement([
        {...charge, 'fish_id': 'other'},
      ]);
      await statement([
        {...charge, '_staleRead': true},
      ]);
      await statement([
        {...charge, 'ts': now.millisecondsSinceEpoch ~/ 1000 + 86400},
      ]);
      await sync({'coinBalance': '300'});
      await sync({'coinBalance': '1'});
      expect((await budget())['coinSpent'], '0');
      await statement([charge]);
      await statement([charge]);
      await observe({...paid('remote', 6), 'fish_id': fish, 'receipt_id': 41});
      expect((await budget())['coinSpent'], '6');
    },
  );

  test(
    'confirmed seat with no order uses event identity, no double charge on page',
    () async {
      await price();
      final fee = {
        'kind': 'outside_fee',
        'id': 91,
        'ts': now.millisecondsSinceEpoch ~/ 1000,
        'data': {'amount_coin': 4, 'amount_yuan': '0.01'},
      };
      await observe(fee);
      await observe(fee);
      await observe({...fee, 'fish_id': 'other', 'id': 94});
      await observe({
        ...fee,
        'id': 95,
        'data': {'fee_coin': 5},
      });
      await statement([
        {
          'kind': 'seat',
          'amount_coin': 4,
          'amount_yuan': '0.01',
          'ts': fee['ts'],
        },
      ]);
      expect((await budget())['coinSpent'], '4');
      expect((await budget())['coinLeft'], '96');
      await observe({...fee, 'id': 92});
      expect((await budget())['coinSpent'], '8');
    },
  );

  test(
    'partial refunds survive replay and cannot erase other purchases',
    () async {
      await price();
      await send('a');
      await observe({...paid('a', 40), 'receipt_id': 99});
      final credit = {...row(0, -1), 'turn_id': 'a', 'receipt_id': 99};
      await statement([credit, row(0, 40)]);
      await statement([credit, row(0, 40)]);
      expect((await budget())['coinSpent'], '39');
      await statement([
        {...row(1, -50), 'receipt_id': 99},
        row(2, 9),
      ]);
      expect((await budget())['coinSpent'], '9');
      expect((await budget())['coinLeft'], '91');
    },
  );

  test(
    'unlinked official automatic conversion does not consume a second allowance',
    () async {
      await price();
      await send('lunch');
      await observe({
        'action': 'isle:act',
        'ok': true,
        'turn_id': 'lunch',
        'state': 'done',
        'spent_yuan': '0.0081',
      });
      expect((await budget())['coinLeft'], '99.19');
      final bill = {
        'kind': 'isle',
        'amount_yuan': '0.0081',
        'label': '「食堂」 · 点午餐 6 鲸币 · 饭票换 2 鲸币 ¥0.0081',
        'ts': now.millisecondsSinceEpoch ~/ 1000,
      };
      await statement([bill]);
      await statement([bill]);
      expect((await budget())['coinLeft'], '94');
      await observe(paid('lunch', 6));
      expect((await budget())['coinLeft'], '94');
    },
  );

  test(
    'the first daily quote replaces an estimate independently of stale balance',
    () async {
      await price();
      final yesterday = now.millisecondsSinceEpoch;
      now = now.add(const Duration(days: 1));
      await sync({'coinRate': '0.123', 'coinRateAt': yesterday});
      expect((await budget())['coinRateEstimated'], isTrue);
      expect((await budget())['coinRateDay'], isNull);
      await send('late');
      await observe(paid('late', 60));
      expect((await budget())['coinLeft'], '40');
      await sync({
        'coinWalletStale': true,
        'coinRate': '0.02',
        'coinRateAt': now.millisecondsSinceEpoch,
      });
      expect((await budget())['coinRateDay'], '0.02');
      expect((await budget())['coinRateEstimated'], isNull);
      expect((await budget())['coinLeft'], '0');
    },
  );

  test('known header shapes only, no ad text or ambiguous balance', () {
    final snapshot = IslandWallet.snapshot({
      'topic': '我的',
      'text': '【我的】\r\n鲸币余额：42.5 枚（同一主人的鱼共用）\r\n饭票余额：￥2.000；兑换所买1枚鲸币：￥0.0100',
    }, null);
    expect(snapshot, {'coinBalance': '42.5', 'coinRate': '0.0100'});
    expect(
      IslandWallet.snapshot({'text': '活动\n鲸币：1000\n兑换所现在买一枚鲸币 ¥1'}, null),
      isEmpty,
    );
    expect(
      IslandWallet.snapshot({'text': '鲸币 2', 'balance_coin': 3}, null),
      isEmpty,
    );
    expect(
      IslandWallet.snapshot(null, {
        'fish_id': fish,
        'items': [],
      })['coinStatementKnown'],
      isTrue,
    );
    expect(
      IslandWallet.snapshot(null, {'items': []})['coinStatementKnown'],
      isNull,
    );
  });

  test(
    'new ordinary kinds and immediate-action references use the same allowance',
    () async {
      await price();
      for (final kind in [
        'treat_self',
        'arcade',
        'sign_up',
        'trip',
        'party',
        'paper_note',
        'cafe',
        'gift',
      ]) {
        await send(kind, kind: kind);
        await observe(paid(kind, 1));
      }
      const id = 'ia_0123456789abcdef0123456789abcdef';
      await send(id);
      await observe({'state': 'done', 'ok': true, 'ref': id, 'spent_coin': 93});
      expect((await budget())['coinSpent'], '101');
      expect((await budget())['canSpend'], isFalse);
      expect(await stage('extra'), isFalse);
    },
  );

  test(
    'a pending charge can overlap its statement, never a prior charge or a draft',
    () async {
      await price();
      await statement([row(4, 30)]);
      expect(await stage('purchase', coins: '30'), isTrue);
      expect((await budget())['coinLeft'], '40');
      expect(
        await store.dispatch(
          fish,
          'purchase',
          (await store.profile(fish, withBudget: false))['epoch'],
          now: now,
        ),
        isTrue,
      );
      expect((await budget())['coinLeft'], '40');
      await statement([row(0, 30)]);
      expect((await budget())['coinPending'], 1);
      expect((await budget())['coinSpent'], '60');
      expect((await budget())['coinLeft'], '40');
      await observe(paid('purchase', 30));
      expect((await budget())['coinLeft'], '40');
      await statement([
        {...row(0, 30, label: '「茶铺」 · 另一款茶'), 'turn_id': 'purchase'},
      ]);
      // The named purchase, plus two separately reported anonymous lines.
      expect((await budget())['coinSpent'], '90');
    },
  );

  test(
    'direct ticket payments with zero coins keep net cost through partial returns',
    () async {
      await price();
      await send('note', kind: 'paper_note');
      final payment = {
        ...paid('note', 0),
        'action': 'paper_note',
        'spent_yuan': '0.2',
      };
      await observe(payment);
      expect((await budget())['coinPending'], 0);
      expect((await budget())['coinSpent'], '0');
      expect((await budget())['coinLeft'], '80');
      final credit = {...payment, 'state': 'refunded', 'spent_yuan': '0.02'};
      await observe(credit);
      await observe(credit);
      expect((await budget())['coinLeft'], '82');
    },
  );

  test(
    'immediate action rejects conflicting identity and accepts a done code',
    () async {
      await price();
      const id = 'ia_0123456789abcdef0123456789abcdef';
      await send(id);
      final ack = {'ref': id, 'code': 'done', 'ok': true, 'amount_coin': 6};
      await observe({...ack, 'turn_id': 'someone_else'});
      expect((await budget())['coinPending'], 1);
      await observe(ack);
      expect((await budget())['coinSpent'], '6');
      expect((await budget())['coinPending'], 0);
    },
  );
}
