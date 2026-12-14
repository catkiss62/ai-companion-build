import 'package:ai_companion_localfirst/core/fishbowl/island_coin_ledger.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_wallet.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Database db;
  late DateTime now;
  setUp(() async {
    now = DateTime.utc(2026, 12, 14, 15, 58);
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 13,
        singleInstance: false,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    final store = IslandStore(open: () async => db);
    await store.save('f', {'id': 'f'}, now);
    await store.setEnabled('f', true);
    await store.autonomy('f', true);
  });
  tearDown(() => db.close());

  Future<void> register(String request, {String asset = 'car'}) =>
      db.transaction((txn) async {
        await txn.insert('island_dsh_ids', {
          'fish': 'f',
          'scope': 'wire',
          'value': 'ref_$request',
          'request': request,
        });
        await IslandCoinLedger.registerAsset(txn, 'f', request, asset, now);
      });

  Future<void> link(String request, String scope, String value) =>
      db.transaction((txn) async {
        await txn.insert('island_dsh_ids', {
          'fish': 'f',
          'scope': scope,
          'value': value,
          'request': request,
        });
        await IslandCoinLedger.linkAsset(txn, 'f', request, now);
      });

  Map<String, dynamic> line(int n, [Map<String, dynamic> more = const {}]) => {
    'kind': 'isle_coin',
    'coin': n,
    'ts': now.millisecondsSinceEpoch,
    ...more,
  };
  Future<void> sync(List<Map> items, {int balance = 4000}) async {
    final wallet = IslandWallet.snapshot(
      {
        'ok': true,
        'fish_id': 'f',
        'topic': '我的',
        'balance_coin': balance,
        'yuan_per_coin': 0.004,
        'text': 'A-0007 主人替你出的，最多出 800 鲸币，现价 780 鲸币，你领先',
      },
      {'fish_id': 'f', 'currency': 'CNY', 'items': items},
    );
    expect(wallet['coinBalance'], '$balance');
    await IslandCoinLedger.sync(db, 'f', now, wallet);
  }

  Future<void> check(
    int spent, {
    int asset = 0,
    int refund = 0,
    int frozen = 0,
  }) async {
    final p = await IslandCoinLedger.summary(db, 'f', now);
    expect(p['coinSpent'], '$spent');
    expect(p['coinLeft'], '${(250 - spent).clamp(0, 250)}');
    expect(p['assetSpent'], '$asset');
    expect(p['assetRefunded'], '$refund');
    expect(p['assetFrozen'], '$frozen');
  }

  test(
    'owner property settlement never consumes daily allowance across rolling formats',
    () async {
      final soup = line(10, {'receipt_id': 'meal1', 'action': 'isle:act'});
      final house = line(800, {
        'action': 'isle:bid',
        'by_owner': true,
        'label': '主人代拍房产成交',
        'receipt_id': 'auction1',
      });
      await sync([soup]);
      await sync([soup], balance: 3200);
      await check(10);
      await sync([
        soup,
        {...house, 'kind': 'auction'},
      ], balance: 3200);
      await check(10, asset: 800);
      await sync([soup, house], balance: 3200);
      await sync([soup, house], balance: 3200);
      await check(10, asset: 800);
      expect((await IslandCoinLedger.assetHistory(db, 'f', now)).single, {
        'asset': 'auction',
        'phase': 'paid',
        'at': now.millisecondsSinceEpoch,
        'coins': '800',
      });
    },
  );

  test(
    'frozen property bids survive midnight; withdrawal and settlement are distinct',
    () async {
      Map<String, dynamic> bid(
        String id,
        String state,
        int n, {
        bool owner = false,
      }) => line(n, {
        'action': 'isle:bid',
        'auction': id,
        'state': state,
        if (owner) 'by_owner': true,
        'receipt_id': '$id-$state',
      });
      final a = bid('A-0001', 'frozen', 900, owner: true);
      final b = bid('A-0002', 'frozen', 600, owner: true);
      await sync([a, b]);
      await check(0, frozen: 1500);
      now = now.add(const Duration(minutes: 5));
      final rent = line(5, {
        'action': 'isle:rent',
        'auction': 'A-0001',
        'by_owner': true,
      });
      await sync([rent]);
      await check(5, frozen: 1500);
      final settle = bid('A-0001', 'settled', 800);
      final release = bid('A-0002', 'released', -600);
      await sync([settle, release, b, a, rent]);
      await check(5, asset: 800);
      await sync([a, b, release, settle]);
      await check(5, asset: 800);
      now = now.add(const Duration(days: 1));
      final refund = bid('A-0001', 'refunded', 800);
      await sync([
        refund,
        line(10, {'receipt_id': 'dinner'}),
      ]);
      await check(10, refund: 800);
      await sync([a, refund]);
      await check(10, refund: 800);
    },
  );

  test(
    'car and first plate settle once by authorized request even after daily limit',
    () async {
      await sync([
        line(250, {'receipt_id': 'used'}),
      ]);
      await register('car1');
      await register('plate1', asset: 'plate');
      await check(250);
      for (final (request, n) in [('car1', 600), ('plate1', 10)]) {
        final receipt = {
          'ok': true,
          'code': 'done',
          'state': 'done',
          'spent_coin': n,
          'action': request == 'car1' ? 'isle:buy' : 'isle:build',
          'ref': 'ref_$request',
          'receipt_id': 'r_$request',
          'order_id': 'o_$request',
        };
        await link(request, 'receipt', 'r_$request');
        await IslandCoinLedger.observe(
          db,
          'f',
          now,
          IslandWallet.movement(receipt)!,
        );
        await IslandCoinLedger.observe(
          db,
          'f',
          now,
          IslandWallet.movement(receipt)!,
        );
        await sync([
          line(n, {'order_id': 'o_$request'}),
        ]);
        await sync([
          line(n, {'receipt_id': 'r_$request', 'entry_id': 'e_$request'}),
        ]);
      }
      await check(250, asset: 610);
      final records = await IslandCoinLedger.assetHistory(db, 'f', now);
      expect(records.map((r) => r['asset']), unorderedEquals(['car', 'plate']));
      expect('$records', isNot(contains('car1')));
      await IslandCoinLedger.createEffects(db);
      now = now.add(const Duration(minutes: 5));
      await sync([
        line(5, {'action': 'isle:walk', 'how': '开车'}),
        line(-600, {'original_order_id': 'o_car1', 'receipt_id': 'credit1'}),
      ]);
      await check(5, refund: 600);
    },
  );

  test(
    'a statement before its ACK is reassigned only on an exact typed link',
    () async {
      await register('q');
      final early = line(700, {'order_id': 'late', 'entry_id': 'bill1'});
      final meal = line(700, {'receipt_id': 'late', 'entry_id': 'bill2'});
      await sync([early, meal]);
      await check(1400);
      await link('q', 'order', 'late');
      await check(700, asset: 700);
      await sync([early, meal]);
      await check(700, asset: 700);
      await IslandCoinLedger.linkAsset(db, 'f', 'q', now);
      await check(700, asset: 700);
      await register('second');
      final next = line(900, {'receipt_id': 'r2', 'order_id': 'o2'});
      await sync([next]);
      await check(1600, asset: 700);
      await link('second', 'receipt', 'r2');
      await sync([
        line(900, {'order_id': 'o2'}),
      ]);
      await check(700, asset: 1600);
    },
  );

  test(
    'official mine bid binds only the auction number, even after a hold',
    () async {
      final hold = line(500, {
        'action': 'isle:bid',
        'auction_id': 'A-0007',
        'state': 'frozen',
      });
      final mine = {
        'ok': true,
        'fish_id': 'f',
        'topic': '我的',
        'text':
            '鲸币 120.5（一个主人的鱼共用）\n饭票 ¥3.200；兑换所现在买一枚鲸币 ¥0.004\n'
            '我的：\nA-0007 海边 144 平方米：主人替你出的，最多出 500 鲸币，现价 300 鲸币，你领先',
      };
      await sync([hold]);
      await IslandCoinLedger.sync(
        db,
        'f',
        now,
        IslandWallet.snapshot({...mine, 'fish_id': 'other'}, null),
      );
      await check(500);
      final wallet = IslandWallet.snapshot(mine, null);
      expect('$wallet', isNot(contains('海边')));
      await IslandCoinLedger.sync(db, 'f', now, wallet);
      await check(0, frozen: 500);
      now = now.add(const Duration(seconds: 4));
      await sync([
        line(310, {
          'action': 'isle:bid',
          'auction_id': 'A-0007',
          'state': 'settled',
        }),
        line(310, {
          'action': 'isle:bid',
          'auction_id': 'A-0008',
          'state': 'settled',
        }),
      ]);
      await check(310, asset: 310);
    },
  );

  test(
    'split refunds remain on asset account across overlapping statement pages',
    () async {
      await register('q');
      await link('q', 'order', 'o');
      await sync([
        line(400, {'order_id': 'o'}),
      ]);
      now = now.add(const Duration(days: 1));
      final aggregate = line(-400, {'order_id': 'o'});
      final p1 = line(-200, {'original_order_id': 'o', 'refund_id': 'r1'});
      final p2 = line(-200, {'original_order_id': 'o', 'refund_id': 'r2'});
      await sync([
        aggregate,
        line(30, {'receipt_id': 'ordinary'}),
      ]);
      await check(30, refund: 400);
      await sync([p1, p2, aggregate]);
      await sync([aggregate, p2, p1]);
      await check(30, refund: 400);
    },
  );

  test(
    'late link covers all overlapping aliases without another sync',
    () async {
      await register('q');
      await sync([
        line(600, {'receipt_id': 'r', 'entry_id': 'one'}),
        line(600, {'receipt_id': 'r', 'order_id': 'o', 'entry_id': 'two'}),
        line(600, {'order_id': 'o', 'entry_id': 'three'}),
        line(5, {'receipt_id': 'meal'}),
      ]);
      await link('q', 'order', 'o');
      await check(5, asset: 600);
      expect((await db.query('island_coin_entries')).single['receipt'], 'meal');
    },
  );

  test(
    'withdrawal without a new debit clears only its own explicit hold',
    () async {
      await sync([
        line(600, {
          'action': 'isle:bid',
          'auction': 'A-0030',
          'by_owner': true,
          'state': 'frozen',
        }),
      ]);
      await check(0, frozen: 600);
      now = now.add(const Duration(minutes: 1));
      await sync([
        line(0, {
          'action': 'isle:withdraw',
          'auction': 'A-0030',
          'state': 'done',
        }),
      ]);
      await check(0);
    },
  );

  test(
    'no exemption from labels, prices, generic builds, owner flags or balance changes',
    () async {
      await register('q');
      await link('q', 'order', 'o');
      await sync([
        line(10, {'action': 'isle:build', 'what': 'car', 'by_owner': true}),
        line(10, {'action': 'isle:bid', 'label': '主人代拍房产成交'}),
        line(10, {'action': 'isle:buy_car', 'by_owner': true}),
        line(10, {'action': 'isle:parking', 'order_id': 'o'}),
        line(10, {'action': 'isle:repair', 'order_id': 'o'}),
        line(10, {'action': 'isle:rent', 'order_id': 'o', 'by_owner': true}),
        line(10, {'action': 'isle:bid', 'by_owner': true, 'state': 'waiting'}),
        line(10, {'action': 'isle:bid', 'by_owner': true, 'fish_id': 'other'}),
        line(10, {'action': 'isle:bid', 'by_owner': true, 'stale': true}),
      ], balance: 1000);
      await check(60);
      await sync([], balance: 200);
      await check(60);
    },
  );
}
