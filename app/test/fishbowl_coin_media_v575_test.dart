import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_coin_ledger.dart';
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
  late IslandService service;
  late IslandStore store;
  late DateTime now;
  late String statusSpend, bill, balance;
  late Map<String, dynamic> social;
  late int? serverCents;
  late bool loseSpriteReceipt;
  final sent = <String>[];
  var serial = 0;
  Future<bool> live() async => false;

  setUp(() async {
    sent.clear();
    now = DateTime.utc(2026, 12, 13, 6);
    statusSpend = '1.75';
    bill = '1.75';
    serverCents = 200;
    balance = '4.00';
    social = {'今天还能花': '2.00', '普通照': '0.25', '点歌': '0.30'};
    loseSpriteReceipt = false;
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 12,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    addTearDown(db.close);
    store = IslandStore(open: () async => db);
    await store.save('me', {'id': 'me'}, now);
    await store.setEnabled('me', true);
    await store.autonomy('me', true);
    await store.configure('me', 25, islandQuotas);
    service = IslandService(
      store: store,
      clock: () => now,
      readCredential: () async => '{"id":"me","nonce":"n","token":"offline"}',
      writeCredential: (_) async {},
      eraseCredential: () async {},
      client: IslandClient(
        open: () => MockClient((request) async {
          final path = request.url.pathSegments.last;
          final body = switch (path) {
            'status' => {
              'fish_id': 'me',
              'outside_state': 'ready',
              'piggy_yuan': balance,
              'today_town_spend_yuan': statusSpend,
            },
            'settings' => {
              'settings': {'paused': false, 'day_cap_cents': serverCents},
            },
            'spending' => {'today': bill, 'currency': 'CNY', 'fish_id': 'me'},
            'social' => social,
            'bonds' => {
              'friends': [
                {'name': '蓝蓝', 'fish_id': 'f1'},
              ],
            },
            'album' => {
              'items': [],
              'making': [],
              'given_back': [],
              'fish_id': 'me',
            },
            'receipts' => {'receipts': [], 'fish_id': 'me'},
            'look' when request.method == 'GET' => {
              'id': 'me',
              'kind': 'fish',
              'tall': 1.58,
            },
            'look' => {'ok': true, 'text': '整套地图立绘：固定总价 0.78 元'},
            'photo' || 'song' => {
              'order_id': 'photo1',
              'state': 'making',
              'price_yuan': '0.25',
            },
            'act' => {
              'ok': true,
              'ref': jsonDecode(request.body)['ref'],
              'do': 'sprite_set',
              'receipt': {
                'fish_id': 'me',
                'receipt_id': 'r1',
                'action': 'isle:sprite_set',
                'state': 'done',
                'spent_yuan': '0.63',
              },
            },
            _ => throw StateError('unexpected island path $path'),
          };
          if (const {'photo', 'song', 'act'}.contains(path)) {
            sent.add(
              jsonDecode(utf8.decode(request.bodyBytes))['ref'] as String,
            );
            if (path == 'act' && loseSpriteReceipt) {
              throw http.ClientException('offline');
            }
          }
          return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
        }),
      ),
    );
  });

  Future<void> wallet() => IslandCoinLedger.sync(db, 'me', now, {
    'coinBalance': '123.5',
    'coinRate': '0.0040',
  });
  Future<int> left() async =>
      (await IslandCoinLedger.summary(db, 'me', now))['localLeftMicros'] as int;
  Future<void> coinPurchase({bool pending = false}) async {
    final epoch = (await store.profile('me', at: now))['epoch'] as int;
    expect(
      await store.stageTurn(
        'me',
        'paid10',
        {'action': 'none'},
        now.millisecondsSinceEpoch + 60000,
        now,
        coinIntent: {'kind': 'act', 'coin': '10'},
        coinEpoch: epoch,
      ),
      isTrue,
    );
    if (pending) return;
    expect(await store.dispatch('me', 'paid10', epoch, now: now), isTrue);
    await IslandCoinLedger.observe(db, 'me', now, {
      'at': now.millisecondsSinceEpoch,
      'kind': 'purchase',
      'turn': 'paid10',
      'finalState': 'done',
      'coins': '10',
    });
  }

  Future<String> photo({bool autonomous = false}) => service.requestIslandMedia(
    'n',
    'photo',
    autonomous ? 'turn:p${++serial}' : 'p${++serial}',
    {'kind': 'photo'},
    ownerRequest: '现在在鱼缸岛拍张普通照',
    packet: autonomous ? {} : null,
    cancelled: live,
  );
  Future<String> sprite([String? offer]) => service.spriteChat(
    'n',
    offer == null ? IslandSpriteIntent.offer : IslandSpriteIntent.confirm,
    messageId: 's${++serial}',
    messageAt: now,
    previousAssistant: offer ?? '',
    restoreEpoch: 'e',
    cancelled: live,
  );

  for (final automatic in [false, true]) {
    test(
      'exchange leaves local photo funds intact, automatic=$automatic',
      () async {
        await wallet();
        expect(await left(), 250000);
        expect(await photo(autonomous: automatic), contains('已接收'));
        expect(sent, hasLength(1));
        expect(await left(), 0);
        expect(await store.heldMicros('me'), 250000);
        expect((await db.query('island_spend_holds')).single['base'], 1750000);
        await recordIslandMediaEvent(db, 'me', {
          'what': 'photo_done',
          'order_id': 'photo1',
          'order': {'price_yuan': '0.25'},
        });
        expect(await store.heldMicros('me'), 0);
        expect(await left(), 0);
        serverCents = null;
        await photo();
        expect(sent, hasLength(1));
      },
    );
  }
  test(
    'an exchange receipt alone switches the day, no wallet guessing',
    () async {
      await photo();
      expect(sent, isEmpty);
      await IslandCoinLedger.observe(db, 'me', now, {
        'kind': 'exchange',
        'finalState': 'done',
        'at': now.millisecondsSinceEpoch,
      });
      await photo();
      expect(sent, hasLength(1));
    },
  );
  for (final pending in [false, true]) {
    test(
      'real coin cost or hold shares photo headroom, pending=$pending',
      () async {
        await store.configure('me', 28, islandQuotas);
        await wallet();
        await coinPurchase(pending: pending);
        expect(await left(), 240000);
        serverCents = null;
        await photo();
        expect(sent, isEmpty);
      },
    );
  }
  test(
    'avoid double counting reservations at the exact combined limit',
    () async {
      await store.configure('me', 29, islandQuotas);
      await wallet();
      await coinPurchase();
      expect(await left(), 250000);
      await photo();
      expect(sent, hasLength(1));
      expect(await left(), 0);
      final refund = {'what': 'photo_refunded', 'order_id': 'photo1'};
      await recordIslandMediaEvent(db, 'me', refund);
      await recordIslandMediaEvent(db, 'me', refund);
      // A media refund releases only this order, not the paid coins.
      expect(await left(), 250000);
      expect(await store.heldMicros('me'), 0);
    },
  );
  test(
    'a photo hold fits beside one sprite without being counted twice',
    () async {
      await store.configure('me', 103, islandQuotas);
      await wallet();
      await photo();
      expect(await left(), 780000);
      serverCents = 277;
      expect(await sprite(), contains('超过'));
      serverCents = 278;
      balance = '1.02';
      expect(await sprite(), contains('超过'));
      balance = '1.03';
      final offer = await sprite();
      expect(offer, contains('最高 0.78'));
      expect(await sprite(offer), contains('已受理'));
      expect(sent, hasLength(2));
      expect(await left(), 150000);
    },
  );
  test(
    'photo still requires independent social, server and cash headroom',
    () async {
      await wallet();
      bill = '1.76';
      await photo();
      bill = '1.74';
      statusSpend = '1.76';
      await photo();
      statusSpend = '1.75';
      balance = '0.24';
      await photo();
      balance = '0.25';
      social['今天还能花'] = '0.24';
      await photo();
      expect(sent, isEmpty);
      social['今天还能花'] = '0.25';
      await photo();
      expect(sent, hasLength(1));
    },
  );
  test(
    'an exchange grants no permission to skip quote or weekly limits',
    () async {
      await wallet();
      social.remove('普通照');
      await photo();
      await photo(autonomous: true);
      social['普通照'] = '0.25';
      await store.configure('me', 25, {...islandQuotas, 'photo': 0});
      await photo();
      expect(sent, isEmpty);
    },
  );
  test('the full song deposit still needs local and host approval', () async {
    await wallet();
    Future<String> song() => service.requestIslandMedia(
      'n',
      'song',
      'song${++serial}',
      {'kind': 'song', 'title': '一首歌', 'to': 'f1'},
      ownerRequest: '去岛里点歌',
      cancelled: live,
    );
    serverCents = null;
    await store.configure('me', 99, islandQuotas);
    await song();
    await store.configure('me', 100, islandQuotas);
    serverCents = 274;
    await song();
    expect(sent, isEmpty);
    serverCents = 275;
    await song();
    expect(sent, hasLength(1));
    expect(await store.heldMicros('me'), 1000000);
  });
  test(
    'sprite separates the host cap and local funds on offer and approval',
    () async {
      await store.configure('me', 78, islandQuotas);
      serverCents = 253;
      expect(await sprite(), contains('超过'));
      await wallet();
      final offer = await sprite();
      expect(offer, contains('最高 0.78'));
      serverCents = 252;
      expect(await sprite(offer), contains('超过'));
      serverCents = 253;
      balance = '0.77';
      expect(await sprite(offer), contains('超过'));
      balance = '0.78';
      expect(sent, isEmpty);
      expect(await sprite(offer), contains('已受理'));
      expect(sent, hasLength(1));
      expect(await left(), 150000);
    },
  );
  test(
    'coin activity between offer and confirmation cuts available funds',
    () async {
      await store.configure('me', 80, islandQuotas);
      serverCents = null;
      await wallet();
      final offer = await sprite();
      expect(offer, contains('最高 0.78'));
      await coinPurchase();
      expect(await left(), 760000);
      expect(await sprite(offer), contains('超过'));
      expect(sent, isEmpty);
    },
  );
  test('uncertain sprite reuses its own reservation only', () async {
    await store.configure('me', 78, islandQuotas);
    serverCents = null;
    await wallet();
    final offer = await sprite();
    loseSpriteReceipt = true;
    expect(await sprite(offer), contains('确定回执'));
    expect(await left(), 0);
    await photo();
    expect(sent, hasLength(1));
    now = now.add(const Duration(minutes: 11));
    final retry = await sprite();
    expect(IslandSprites.shownRef(retry), IslandSprites.shownRef(offer));
    loseSpriteReceipt = false;
    expect(await sprite(retry), contains('已受理'));
    expect(sent, hasLength(2));
    expect(sent.toSet(), hasLength(1));
    expect(await left(), 150000);
  });
}
