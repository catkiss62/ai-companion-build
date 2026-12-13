import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_coin_ledger.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final now = DateTime.utc(2026, 12, 13, 11);
  late Database db;
  late IslandStore store;
  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 13,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    store = IslandStore(open: () async => db);
    await store.save('self', {'id': 'self', 'coinRate': '0.01'}, now);
    await store.setEnabled('self', true);
  });
  tearDown(() async => db.close());
  test('retail art from a gallery cannot consume a commission slot', () async {
    await store.save(
      'self',
      {'id': 'self'},
      now,
      album: {
        'items': [
          {
            'kind': 'paint',
            'action': 'paint_buy',
            'state': 'done',
            'order_id': 'retail',
            'paid_by': {'fish_id': 'self'},
          },
        ],
      },
    );
    expect(await db.query('media_orders'), isEmpty);
    expect((await store.profile('self', at: now))['mediaLeft']['paint'], 2);
  });
  for (final option in ['studio', 'recipe']) {
    test(
      'v13 $option estimate updates once an order settles, refund remains terminal',
      () async {
        const ref = 'med_v13';
        final stamp = now.millisecondsSinceEpoch;
        await db.insert('island_media_requests', {
          'fish': 'self',
          'ref': ref,
          'category': 'photo',
          'week': islandWeek(now),
          'phase': 'sending',
        });
        await db.insert('island_spend_holds', {
          'fish': 'self',
          'turn': ref,
          'day': '2026-12-13',
          'micros': 250000,
        });
        await db.insert('island_coin_orders', {
          'fish': 'self',
          'turn': ref,
          'epoch': 1,
          'day': '2026-12-13',
          'kind': 'media_$option',
          'phase': 'sent',
          'sent_at': stamp,
          'checked': stamp,
          'expires': stamp + 30000,
          'coins': 8000000,
        });
        Future<Map> budget() => IslandCoinLedger.summary(db, 'self', now);
        Future<void> receipt(String state, int fee) =>
            recordIslandMediaReceipt(db, 'self', {
              'ref': ref,
              'order_id': 'o_1',
              'action': 'photo',
              'state': state,
              'ok': true,
              'price_yuan': '0.25',
              option: {'fee': fee},
            });
        await receipt('making', 8);
        expect((await budget())['coinPending'], 1);
        await receipt('done', 12);
        await receipt('done', 12);
        expect((await budget())['coinPending'], 0);
        expect((await budget())['coinSpent'], '12');
        expect((await budget())['coinLeft'], '63');
        await receipt('refunded', 12);
        await receipt('done', 12);
        expect((await budget())['coinLeft'], '100');
        expect(await store.orderCounts('self', now), isEmpty);
      },
    );
  }
}
