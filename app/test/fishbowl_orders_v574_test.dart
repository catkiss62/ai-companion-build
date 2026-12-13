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
  late IslandStore store;
  late IslandService service;
  final now = DateTime.utc(2026, 12, 13, 6);
  late Map ack;
  late int posts, status;
  late String ref;
  late bool stale;
  Future<void> Function()? inFlight;

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 11,
        singleInstance: false,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    store = IslandStore(open: () async => db);
    await store.save('me', {'id': 'me'}, now);
    await store.setEnabled('me', true);
    await store.autonomy('me', true);
    posts = 0;
    ack = {'order_id': 'sm_1', 'state': 'making'};
    status = 200;
    stale = false;
    inFlight = null;
    service = IslandService(
      store: store,
      clock: () => now,
      readCredential: () async =>
          jsonEncode({'id': 'me', 'nonce': 'n', 'token': 'fixture'}),
      writeCredential: (_) async {},
      eraseCredential: () async {},
      client: IslandClient(
        open: () => MockClient((r) async {
          final path = r.url.pathSegments.last;
          if (path == 'photo') {
            posts++;
            ref = jsonDecode(utf8.decode(r.bodyBytes))['ref'] as String;
            await inFlight?.call();
            return http.Response.bytes(
              utf8.encode(jsonEncode(ack)),
              status,
              headers: {if (stale) 'x-town-stale': '1'},
            );
          }
          final page = switch (path) {
            'status' => {
              'fish_id': 'me',
              'outside_state': 'ready',
              'piggy_yuan': '3.00',
              'today_town_spend_yuan': '0.00',
            },
            'settings' => {
              'settings': {'paused': false, 'day_cap_cents': null},
            },
            'spending' => {'today': '0.00', 'currency': 'CNY'},
            'social' => {'今天还能花': '1.00', '普通照': '0.25'},
            'album' => {'items': [], 'making': [], 'given_back': []},
            _ => throw StateError(path),
          };
          return http.Response.bytes(utf8.encode(jsonEncode(page)), 200);
        }),
      ),
    );
  });
  tearDown(() async => db.close());

  Future<String> photo([String id = 'request']) => service.requestIslandMedia(
    'n',
    'photo',
    id,
    {'kind': 'photo'},
    ownerRequest: '现在在岛上拍张普通照',
    cancelled: () async => false,
  );

  Future<void> receipt(String state) => recordIslandMediaReceipt(db, 'me', {
    'ref': ref,
    'fish_id': 'me',
    'action': 'photo',
    'order_id': 'sm_1',
    'ok': true,
    'state': state,
    'spent_yuan': '0.25',
  });

  Future<int> epoch() async => (await store.profile('me'))['epoch'] as int;
  Future<int> reportEpoch() async =>
      (await db.query('island_media_reports')).single['epoch'] as int;

  for (final (code, body, cached) in <(int, Map, bool)>[
    (200, {'ok': false, 'why': 'timeout'}, false),
    (200, {'ok': false, 'why': 'duplicate', 'spent_yuan': '0'}, false),
    (200, {'ok': false, 'code': 'no_funds', 'why': 'timeout'}, false),
    (200, {'ok': false, 'why': 'budget', 'receipt': {}}, false),
    (200, {'ok': false, 'why': 'budget', 'fish_id': 'other'}, false),
    (400, {'error': 'unavailable'}, false),
    (422, {'ok': false, 'code': 'no_funds', 'ref': 'other'}, false),
    (429, {'error': 'TOWN_RATE_LIMITED', 'spent_yuan': '0.25'}, false),
    (429, {'error': 'TOWN_RATE_LIMITED', 'order_id': 'sm_other'}, false),
    (429, {'error': 'TOWN_RATE_LIMITED', 'ok': true}, false),
    (429, {'error': 'TOWN_RATE_LIMITED'}, true),
    (429, {}, false),
  ]) {
    test(
      'uncertain media $code $body stale=$cached stays recoverable',
      () async {
        status = code;
        ack = body;
        stale = cached;
        expect(await photo(), contains('还没核实'));
        await photo();
        await photo('other request');
        expect(posts, 1);
        expect(await store.heldMicros('me'), 250000);
        expect((await store.orderCounts('me', now)).single['n'], 1);
        await receipt('done');
        expect(await store.heldMicros('me'), 0);
        expect(
          (await IslandStore.spendLedger(db, 'me', '2026-12-13', 0)).floor,
          250000,
        );
        expect(await photo(), contains('已经完成'));
        expect(posts, 1);
      },
    );
  }

  for (final (code, body) in <(int, Map)>[
    (200, {'ok': false, 'why': 'budget'}),
    (422, {'ok': false, 'code': 'no_funds'}),
    (429, {'error': 'TOWN_RATE_LIMITED'}),
  ]) {
    test('definite denial $code releases one hold without replay', () async {
      status = code;
      ack = body;
      expect(await photo(), contains('没有接受'));
      await photo();
      expect(posts, 1);
      expect(await store.heldMicros('me'), 0);
      expect(await store.orderCounts('me', now), isEmpty);
    });
  }

  test('a late unnumbered refusal cannot erase an accepted order', () async {
    inFlight = () => receipt('making');
    status = 429;
    ack = {'error': 'TOWN_RATE_LIMITED'};
    expect(await photo(), contains('已接收'));
    expect(await store.heldMicros('me'), 250000);
    await receipt('done');
    expect(await photo(), contains('已经完成'));
    expect(posts, 1);
  });

  test(
    'report follows a submitted order across budget and quota edits',
    () async {
      inFlight = () => service.configure('n', 75, islandQuotas);
      await photo();
      expect(await reportEpoch(), await epoch());
      await service.configure('n', 75, {...islandQuotas, 'photo': 0});
      expect(await reportEpoch(), await epoch());
      await receipt('done');
      await service.configure('n', 80, islandQuotas);
      expect(await reportEpoch(), await epoch());
      expect(
        (await db.query('island_media_reports')).single['report'],
        'pending',
      );
      await photo();
      expect(posts, 1);
    },
  );

  for (final stop in [
    'restore',
    'disable',
    'binding',
    'delivered',
    'cancelled',
  ]) {
    test('budget change never revives a $stop report', () async {
      await photo();
      final original = await reportEpoch();
      if (stop == 'restore') {
        await store.observeLineage('me', 'old');
        await store.observeLineage('me', 'new');
      } else if (stop == 'disable') {
        await store.setEnabled('me', false);
        await store.setEnabled('me', true);
      } else if (stop == 'binding') {
        await db.update('island_media_reports', {'binding': 'old'});
      } else if (stop == 'delivered') {
        await db.update('island_media_reports', {'report': 'sent'});
      } else {
        await db.update('island_media_requests', {'phase': 'cancelled'});
      }
      await service.configure('n', 50, islandQuotas);
      expect(await reportEpoch(), original);
      expect(await epoch(), greaterThan(original));
    });
  }

  test(
    'pending gifts remain separate from media and require a matching payment',
    () async {
      await photo();
      expect(
        await store.stageTurn(
          'me',
          't1',
          {
            'gift': {'item': '小蛋糕', 'to': 'f2'},
          },
          now.millisecondsSinceEpoch + 60000,
          now,
          reserveCents: 12,
          spentMicros: 0,
        ),
        isTrue,
      );
      expect(await store.dispatch('me', 't1', await epoch()), isTrue);
      await store.markAnswered('me', 't1', '送朋友小礼物', now);
      final pending = await service.current();
      expect(pending!['heldMicros'], 370000);
      expect(pending['heldBySource'], {'media': 250000, 'gift': 120000});
      const paid = {
        'action': 'gift',
        'state': 'paid',
        'ok': true,
        'price_yuan': '0.12',
        'turn_id': 't1',
        'fish_id': 'me',
      };
      for (final patch in [
        {'turn_id': 'unrelated'},
        {
          'paid_by': {'fish_id': 'other'},
        },
        {'spent_yuan': '0.00'},
        {'_staleRead': true},
        {'state': 'pending'},
      ]) {
        await store.settleHold('me', 't1', {...paid, ...patch});
      }
      await store.settleHold('me', ref, {...paid, 'turn_id': ref});
      expect(await store.heldMicros('me'), 370000);
      await store.settleHold('me', 't1', paid);
      expect(await store.heldMicros('me'), 250000);
      expect(
        (await IslandStore.spendLedger(db, 'me', '2026-12-13', 0)).floor,
        120000,
      );
    },
  );
}
