import 'dart:convert';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Database db;
  late IslandService island;
  late IslandStore store;
  late Map<String, dynamic> album, receipts;
  late DateTime now;
  late String nonce;
  late String outcome;
  final reads = <String>[];
  final submitted = <String>[];
  Future<void> Function()? whenReading;
  setUp(() async {
    now = DateTime.utc(2026, 12, 12, 10);
    nonce = 'n';
    reads.clear();
    submitted.clear();
    outcome = 'making';
    whenReading = null;
    album = {'items': [], 'making': [], 'given_back': [], 'fish_id': 'me'};
    receipts = {'receipts': [], 'fish_id': 'me'};
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 13,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    store = IslandStore(open: () async => db);
    await store.save('me', {'id': 'me'}, now);
    await store.setEnabled('me', true);
    island = IslandService(
      store: store,
      clock: () => now,
      readCredential: () async =>
          jsonEncode({'id': 'me', 'nonce': nonce, 'token': 'test'}),
      writeCredential: (_) async {},
      eraseCredential: () async {},
      client: IslandClient(
        open: () => MockClient((request) async {
          final path = request.url.pathSegments.last;
          expect(request.method, 'GET');
          reads.add(path);
          if (path == 'album') await whenReading?.call();
          final page = switch (path) {
            'album' => album,
            'receipts' => receipts,
            _ => throw StateError(path),
          };
          return http.Response.bytes(utf8.encode(jsonEncode(page)), 200);
        }),
      ),
    );
  });
  tearDown(() async => db.close());
  Future<void> merge(Map snapshot) => db.transaction(
    (txn) => IslandStore.mergeMediaOrders(txn, 'me', snapshot),
  );

  test('v9 migration retains old charges and old sending orders', () async {
    await db.execute(
      'ALTER TABLE island_media_requests DROP COLUMN reserved_until',
    );
    await db.execute('ALTER TABLE island_spend_holds DROP COLUMN excess');
    await db.insert('island_media_requests', {
      'fish': 'me',
      'ref': 'legacy',
      'phase': 'sending',
      'category': 'photo',
      'week': islandWeek(now),
    });
    await db.insert('island_spend_holds', {
      'fish': 'me',
      'turn': 'legacy',
      'day': '2026-12-12',
      'micros': 250000,
    });
    await db.insert('island_spend_holds', {
      'fish': 'me',
      'turn': 'alreadyPaid',
      'day': '2026-12-12',
      'micros': 100000,
      'base': 300000,
      'confirmed': 1,
    });
    await IslandStore.upgrade(db, 8, 9);
    await IslandStore.initSpendV9(db);
    expect(await store.heldMicros('me'), 250000);
    expect(
      (await db.query('island_media_requests')).single['phase'],
      'sending',
    );
    expect((await store.profile('me', at: now))['localLeftMicros'], 650000);
    now = now.add(const Duration(days: 1));
    expect((await store.profile('me', at: now))['localLeftMicros'], 750000);
  });
  Future<void> pending(String id, String phase) async {
    await db.insert('island_media_requests', {
      'fish': 'me',
      'ref': id,
      'category': 'photo',
      'phase': phase,
      'week': islandWeek(now),
      'reserved_until': now
          .add(const Duration(minutes: 1))
          .millisecondsSinceEpoch,
    });
    await db.insert('media_orders', {
      'fish': 'me',
      'oid': id,
      'category': 'photo',
      'state': 'making',
      'week': islandWeek(now),
    });
    await db.insert('island_spend_holds', {
      'fish': 'me',
      'turn': id,
      'micros': 250000,
      'day': '2026-12-12',
    });
  }

  test('only an unsubmitted media lease expires after a crash', () async {
    await pending('crashed', 'reserved');
    await pending('maybeSent', 'sending');
    await db.transaction(
      (txn) => IslandStore.expireMediaReservations(txn, 'me', now),
    );
    expect(await store.heldMicros('me'), 500000);
    now = now.add(const Duration(days: 8));
    await db.transaction(
      (txn) => IslandStore.expireMediaReservations(txn, 'me', now),
    );
    expect(await store.heldMicros('me'), 250000);
    expect((await db.query('media_orders')).single['oid'], 'maybeSent');
  });
  test(
    'changing a reference cannot cancel media or invalidate the binding',
    () async {
      await pending('notSent', 'reserved');
      await pending('maybeSent', 'unknown');
      final epoch = (await store.profile('me'))['epoch'];
      await store.configure('me', 45, islandQuotas);
      expect((await store.profile('me'))['epoch'], epoch);
      expect(await store.heldMicros('me'), 500000);
      expect(
        (await db.query('media_orders')).map((item) => item['oid']),
        unorderedEquals(['notSent', 'maybeSent']),
      );
      await store.setEnabled('me', false);
      expect(await store.heldMicros('me'), 250000);
    },
  );
  test(
    'album duplicate photos and incoming gifts do not multiply the payer’s weekly count',
    () async {
      final item = {
        'order_id': 'sm_0',
        'kind': 'photo',
        'what': '普通照（合影）',
        'created': now.millisecondsSinceEpoch / 1000,
        'state': 'done',
        'paid_by': {'fish_id': 'me'},
      };
      album['items'] = [
        item,
        item,
        {
          ...item,
          'order_id': 'sm_x',
          'paid_by': {'fish_id': 'f_x'},
        },
      ];

      await merge(album);
      expect((await store.orderCounts('me', now)).single['n'], 1);
      expect((await store.profile('me', at: now))['mediaLeft'], islandQuotas);
    },
  );
  test(
    'only an initiated request of a known category counts in its own week',
    () async {
      for (final kind in ['unknown', 'photo_unspecified', 'photo']) {
        await db.insert('island_media_requests', {
          'fish': 'me',
          'ref': 'request_$kind',
          'category': kind,
          'phase': 'making',
          'week': islandWeek(now),
        });
        await db.insert('media_orders', {
          'fish': 'me',
          'oid': 'request_$kind',
          'category': kind,
          'state': 'making',
          'week': islandWeek(now),
        });
      }
      expect((await store.profile('me', at: now))['mediaLeft'], {
        ...islandQuotas,
        'photo': 4,
      });
      expect(
        (await store.profile(
          'me',
          at: now.add(const Duration(days: 8)),
        ))['mediaLeft'],
        islandQuotas,
      );
    },
  );
  test(
    'external settlements also resist stale receipts and album pages',
    () async {
      final receipt = {
        'action': 'photo',
        'order_id': 'external',
        'state': 'making',
        'style': 'plain',
        'ok': true,
        'spent_yuan': '0.25',
      };
      await recordIslandMediaReceipt(db, 'me', receipt);
      expect((await store.orderCounts('me', now)).single['state'], 'making');
      await recordIslandMediaReceipt(db, 'me', {
        ...receipt,
        'state': 'refused',
        'ok': false,
        'spent_yuan': '0.00',
      });
      await recordIslandMediaReceipt(db, 'me', receipt);
      await merge({
        'items': [
          {
            ...receipt,
            'state': 'done',
            'paid_by': {'fish_id': 'me'},
          },
        ],
      });
      expect(await store.orderCounts('me', now), isEmpty);
    },
  );
  // A +578 submission awaiting reconciliation. The only network calls
  // allowed in these tests are GETs for receipts and album snapshots.
  Future<void> order(String id) async {
    submitted.add(id);
    final ref = 'med_$id';
    await pending(ref, outcome == 'lost' ? 'unknown' : 'sending');
    if (outcome != 'lost') {
      await recordIslandMediaReceipt(db, 'me', {
        'ref': ref,
        'state': 'making',
        'ok': true,
        'action': 'photo',
        'order_id': 'sm_${submitted.length}',
      });
    }
  }

  test(
    'single-order audit only reads its own confirmed identity and never posts again',
    () async {
      await order('a');
      await order('b');
      final pending = await island.pendingMediaOrders(nonce);
      expect(pending, hasLength(2));
      expect(pending.first.label, islandQuotaLabels['photo']);
      expect(pending.first.day, '2026-12-12');
      expect(pending.first.heldMicros, 250000);
      expect(pending.first.hasOrderId, isTrue);
      final id = pending.first.ref;
      Map record(String oid) => {
        'order_id': oid,
        'action': 'photo',
        'state': 'done',
        'ok': true,
        'spent_yuan': '0.19',
      };
      reads.clear();
      receipts['receipts'] = [
        record('sm_1'),
        {...record('sm_2'), 'ref': 'med_other'},
      ];
      expect(await island.recheckMediaOrder(nonce, id), contains('保留'));
      expect(reads, ['receipts', 'album']);
      expect(await store.heldMicros('me'), 500000);
      receipts['receipts'] = [record('sm_1'), record('sm_2')];
      receipts['_staleRead'] = true;
      receipts['fish_id'] = 'wrong';
      await island.recheckMediaOrder(nonce, id);
      expect(await store.heldMicros('me'), 500000);
      receipts['fish_id'] = 'me';
      receipts.remove('_staleRead');
      expect(await island.recheckMediaOrder(nonce, id), contains('已核实'));
      expect((await island.pendingMediaOrders(nonce)).single.orderId, 'sm_1');
      expect(await store.heldMicros('me'), 250000);
      album['given_back'] = [
        {'order_id': 'sm_1', 'state': 'refunded', 'kind': 'photo'},
      ];
      receipts['receipts'] = [];
      expect(
        await island.recheckMediaOrder(nonce, pending.last.ref),
        contains('已释放'),
      );
      expect(await island.pendingMediaOrders(nonce), isEmpty);
      expect(submitted, hasLength(2));
    },
  );
  test(
    'read-only audit can recover a lost acknowledgment only via its actual reference',
    () async {
      outcome = 'lost';
      await order('a');
      final item = (await island.pendingMediaOrders(nonce)).single;
      expect(item.hasOrderId, isFalse);
      final result = {
        'order_id': 'sm_1',
        'kind': 'photo',
        'state': 'done',
        'paid_by': {'fish_id': 'me'},
        'price_yuan': '0.25',
      };
      album['items'] = [result];
      await island.recheckMediaOrder(nonce, item.ref);
      expect(await store.heldMicros('me'), 250000);
      album['items'] = [
        {...result, 'ref': item.ref},
      ];
      await island.recheckMediaOrder(nonce, item.ref);
      expect(await store.heldMicros('me'), 0);
      expect(submitted, hasLength(1));
    },
  );
  test('review stops if device binding changes during reads', () async {
    await order('a');
    final item = (await island.pendingMediaOrders(nonce)).single;
    whenReading = () async {
      nonce = 'changed';
    };
    album['given_back'] = [
      {'order_id': 'sm_1', 'state': 'refunded', 'kind': 'photo'},
    ];
    await island.recheckMediaOrder(nonce, item.ref);
    expect(await store.heldMicros('me'), 250000);
    expect(submitted, hasLength(1));
  });
}
