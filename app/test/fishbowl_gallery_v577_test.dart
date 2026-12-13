import 'dart:convert';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_coin_ledger.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_photo_library.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/dsh_events.dart';

class _Pictures implements IslandPhotoLibrary {
  final saved = <List<int>>[];
  @override
  Future<String> importPhoto({
    required String fish,
    required Map item,
    required Future<List<int>> Function(String id) download,
    required Future<bool> Function() current,
  }) async {
    expect(fish, 'self');
    expect(item['kind'], 'paint');
    saved.add(await download(item['item_id']));
    return 'local';
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Database db;
  late IslandStore store;
  late IslandService service;
  late DateTime now;
  final posts = <String>[];
  final payloads = <Map>[];
  const raw = [137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0];
  late _Pictures photos;
  var wrongPart = false;
  String? wrongOrder;
  String? wrongFish;
  var importedBeforeAck = false;
  setUp(() async {
    now = DateTime.utc(2026, 12, 13, 5);
    posts.clear();
    payloads.clear();
    photos = _Pictures();
    wrongOrder = null;
    wrongFish = null;
    wrongPart = false;
    importedBeforeAck = false;
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 13,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    addTearDown(db.close);
    store = IslandStore(open: () async => db);
    await store.save('self', {'id': 'self'}, now);
    await store.setEnabled('self', true);
    await store.autonomy('self', true);
    await store.configure('self', 25, {...islandQuotas, 'paint': 0});
    await IslandCoinLedger.sync(db, 'self', now, {
      'coinBalance': '123.5',
      'coinRate': '0.01',
    });
    service = IslandService(
      dshTransport: DshTestTransport(),
      store: store,
      clock: () => now,
      readCredential: () async => '{"id":"self","nonce":"n","token":"offline"}',
      writeCredential: (_) async {},
      eraseCredential: () async {},
      client: IslandClient(
        clock: () => now,
        open: () => MockClient((r) async {
          final path = r.url.pathSegments.last;
          final body = jsonDecode(utf8.decode(r.bodyBytes)) as Map;
          posts.add(path);
          payloads.add(body);
          expect(r.method, 'POST');
          if (path == 'paint_done') importedBeforeAck = photos.saved.isNotEmpty;
          final result = switch (path) {
            'paint_file' => {
              'fish_id': wrongFish ?? 'self',
              'order_id': wrongOrder ?? body['order_id'],
              'n': body['n'],
              'part': wrongPart ? 9 : body['part'],
              'bytes': raw.length,
              'total': 2,
              'data': base64Encode(
                body['part'] == 0 ? raw.take(6).toList() : raw.skip(6).toList(),
              ),
            },
            'paint_done' => {'ok': true},
            _ => throw StateError(path),
          };
          return http.Response.bytes(utf8.encode(jsonEncode(result)), 200);
        }),
      ),
    );
  });

  // Exact v13 shape written after payment and before the final chunk was
  // durable on the device. Only delivery/acknowledgement remains permitted.
  Future<void> outstanding({
    String? done,
    int attempts = 0,
    String nonce = 'n',
    int minutes = 0,
  }) async {
    const ref = 'ia_0123456789abcdef0123456789abcdef';
    final at = now.millisecondsSinceEpoch;
    final epoch = (await store.profile('self', withBudget: false))['epoch'];
    await db.insert('island_coin_orders', {
      'fish': 'self',
      'turn': ref,
      'epoch': epoch,
      'day': '2026-12-13',
      'checked': at,
      'expires': at + 120000,
      'sent_at': at,
      'kind': 'act',
      'coins': 12000000,
      'paid_coins': 12000000,
      'phase': 'done',
      'paid_day': '2026-12-13',
    });
    await db.insert('island_turns', {
      'fish': 'self',
      'turn': ref,
      'sent': 1,
      'done': 1,
      'expires': at + minutes * 60000,
      'answer': jsonEncode({
        'paint_buy': 'w_1',
        'paint_delivery': {
          'order': 'po_1',
          'work': 'w_1',
          'title': '码头日落',
          'n': 0,
          'parts': 2,
          'bytes': raw.length,
          'at': at,
          'binding': IslandPhotoLibrary.key('self', nonce),
          'done': ?done,
          if (attempts > 0) 'attempts': attempts,
        },
      }),
    });
    await IslandStore.prepareDsh(db);
  }

  Future<void> recover() => service.recoverGallery(library: photos);
  Future<Map> answer() async =>
      jsonDecode((await db.query('island_turns')).single['answer'] as String)
          as Map;

  for (final n in [true, false]) {
    test(
      'legacy purchase uses DSH paintFile then confirms only durable import, n=$n',
      () async {
        await outstanding(
          done: n
              ? 'POST paint_done {order_id, n}'
              : 'POST paint_done {order_id}',
        );
        await Future.wait([recover(), recover()]);
        expect(posts, ['paint_file', 'paint_file', 'paint_done']);
        expect(payloads, [
          for (final part in [0, 1]) {'order_id': 'po_1', 'n': 0, 'part': part},
          {'order_id': 'po_1', if (n) 'n': 0},
        ]);
        expect(importedBeforeAck, isTrue);
        expect(photos.saved.single, raw);
        expect(await answer(), {'paint_buy': 'w_1'});
        now = now.add(const Duration(minutes: 10));
        await recover();
        expect(photos.saved, hasLength(1));
        expect((await service.current())!['coinLeft'], '13');
        expect(await db.query('media_orders'), isEmpty);
        expect(await db.query('island_coin_orders'), hasLength(1));
      },
    );
  }
  test(
    'two-minute delivery lease, chunk rejection and recovery by album sync',
    () async {
      await outstanding(done: 'POST paint_done {order_id}', minutes: 2);
      await recover();
      expect(posts, isEmpty);
      now = now.add(const Duration(minutes: 3));
      wrongPart = true;
      await recover();
      expect(photos.saved, isEmpty);
      expect(posts, ['paint_file']);
      expect((await answer())['paint_delivery']['attempts'], 1);
      wrongPart = false;
      await recover();
      expect(posts, ['paint_file']);
      now = now.add(const Duration(days: 3));
      await service.syncIslandPhotos(library: photos);
      expect(photos.saved.single, raw);
      expect(posts, ['paint_file', 'paint_file', 'paint_file', 'paint_done']);
      expect(await answer(), {'paint_buy': 'w_1'});
    },
  );
  for (final cause in ['order', 'fish']) {
    test('no acknowledgement for a mismatched $cause', () async {
      await outstanding(done: 'POST paint_done {order_id}');
      if (cause == 'fish') {
        wrongFish = 'other';
      } else {
        wrongOrder = 'another';
      }
      await recover();
      expect(posts, ['paint_file']);
      expect(photos.saved, isEmpty);
      expect((await answer())['paint_delivery']['attempts'], 1);
    });
  }
  for (final cause in ['expired', 'new binding', 'attempt limit']) {
    test('retire metadata without losing ownership after $cause', () async {
      await outstanding(
        nonce: cause == 'new binding' ? 'old' : 'n',
        attempts: cause == 'attempt limit' ? 6 : 0,
      );
      if (cause == 'expired') now = now.add(const Duration(days: 8));
      await recover();
      expect(posts, isEmpty);
      expect(photos.saved, isEmpty);
      expect(await answer(), {'paint_buy': 'w_1'});
      expect((await db.query('island_coin_orders')).single['phase'], 'done');
    });
  }
  test('restore cannot revive the obsolete delivery', () async {
    await outstanding();
    await store.observeLineage('self', 'old');
    await store.observeLineage('self', 'restored');
    await recover();
    expect(posts, isEmpty);
    expect((await db.query('island_coin_orders')).single['phase'], 'done');
  });
}
