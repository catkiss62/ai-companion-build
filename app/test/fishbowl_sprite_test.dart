import 'dart:convert';
import 'package:ai_companion_localfirst/core/fishbowl/island_chat.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  late Database db;
  late IslandService service;
  late DateTime now;
  late String guide, ack, nonce;
  bool paused = false, stale = false;
  String? secret;
  String billed = '0.02';
  bool rollDay = false;
  final receipts = <Map>[];
  final directFields = <String, dynamic>{};
  final writes = <String>[];
  late IslandStore store;
  Future<http.Response> respond(http.Request r) async {
    final path = r.url.pathSegments.last;
    Object data;
    switch (path) {
      case 'look':
        if (r.method == 'GET') {
          data = {'id': 'f1', 'kind': 'fish', 'tall': 1.58};
          break;
        }
        final topic = jsonDecode(r.body)['read']['topic'];
        data = {'ok': true, 'text': topic == '我的' ? '地租 0 元\n整套立绘：制作中' : guide};
        break;
      case 'status':
        data = {
          'fish_id': 'f1',
          'outside_state': 'ready',
          'piggy_yuan': '8.20',
          'today_town_spend_yuan': '0.02',
        };
        break;
      case 'spending':
        if (rollDay) now = now.add(const Duration(minutes: 1));
        data = {'fish_id': 'f1', 'today': billed, 'currency': 'CNY'};
        break;
      case 'settings':
        data = {
          'settings': {'paused': paused, 'day_cap_cents': 150},
        };
        break;
      case 'receipts':
        expect(r.method, 'GET');
        data = {'fish_id': 'f1', 'receipts': receipts};
        break;
      case 'act':
        final body = jsonDecode(r.body);
        expect(body['world'], {'do': 'sprite_set', 'tall': 1.58});
        expect(body.keys, unorderedEquals(['ref', 'world']));
        writes.add(body['ref']);
        if (ack == 'timeout') throw http.ClientException('offline');
        data = {
          'ok': ack == 'ok',
          'code': ack,
          'ref': body['ref'],
          'do': 'sprite_set',
          'text': '来自岛服的回执',
          ...directFields,
          'receipt': {
            'fish_id': 'f1',
            'receipt_id': 'a1',
            'state': ack == 'ok' ? 'done' : 'refused',
            'action': 'isle:sprite_set',
            'spent_yuan': ack == 'ok' ? '0.63' : '0',
          },
        };
        break;
      default:
        throw StateError(path);
    }
    return http.Response.bytes(
      utf8.encode(jsonEncode(data)),
      200,
      headers: stale && path == 'status' ? {'x-town-stale': '1'} : {},
    );
  }

  IslandService makeService() => IslandService(
    client: IslandClient(open: () => MockClient(respond)),
    store: store,
    clock: () => now,
    readCredential: () async => secret,
    writeCredential: (s) async {
      secret = s;
    },
    eraseCredential: () async {
      secret = null;
    },
  );
  Future<String> chat(
    String user, {
    String id = 'user1',
    String before = '',
    String epoch = 'before-restore',
  }) async => (await IslandChat.answer(
    user,
    [],
    routed: false,
    cancelled: () async => false,
    service: service,
    userMessageId: id,
    userAt: now,
    previousAssistant: before,
    restoreEpoch: epoch,
  ))!;
  const ask = '帮我做一套鱼缸岛走路立绘';
  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await IslandStore.create(db);
    store = IslandStore(open: () async => db);
    guide = '整套地图立绘：固定总价 0.78 元';
    ack = 'ok';
    billed = '0.02';
    rollDay = false;
    paused = false;
    stale = false;
    secret = null;
    writes.clear();
    directFields.clear();
    receipts.clear();
    now = DateTime.utc(2026, 12, 12, 3);
    service = makeService();
    await service.bind('fbo_test');
    nonce = (await service.current())!['binding'] as String;
    await service.enable(nonce, true);
  });
  tearDown(() => db.close());
  test('sprite checks individual bill again on confirmation', () async {
    final offer = await chat(ask);
    billed = '0.30';
    await chat(IslandSprites.confirmWords, before: offer);
    expect(writes, isEmpty);
    expect(await store.heldMicros('f1'), 0);
  });
  test(
    'sprite cannot use a pre-midnight quote during a Beijing day change',
    () async {
      now = DateTime.utc(2026, 12, 31, 15, 59, 30);
      final offer = await chat(ask);
      rollDay = true;
      await chat(IslandSprites.confirmWords, before: offer);
      expect(writes, isEmpty);
      expect(await store.heldMicros('f1'), 0);
    },
  );
  test(
    'restored chats cannot approve a pre-restore quote; local drawing stays independent',
    () async {
      expect(IslandSprites.intent('用生图画张鱼缸岛立绘发给我'), isNull);
      final old = await chat(ask);
      expect(
        await chat(IslandSprites.confirmWords, before: old, epoch: 'restored'),
        contains('重新询价'),
      );
      expect(writes, isEmpty);
      final fresh = await chat(ask, epoch: 'restored');
      expect(fresh, isNot(old));
      expect(
        await chat(
          IslandSprites.confirmWords,
          before: fresh,
          epoch: 'restored',
        ),
        contains('已受理'),
      );
    },
  );
  test(
    'interrupted unconfirmed receipt can recover after the first quote expired',
    () async {
      final offer = await chat(ask);
      ack = 'timeout';
      await chat(IslandSprites.confirmWords, before: offer);
      now = now.add(const Duration(minutes: 15));
      ack = 'ok';
      final recovered = await chat(ask, id: 'fresh-owner-request');
      expect(IslandSprites.shownRef(recovered), IslandSprites.shownRef(offer));
      expect(
        await chat(IslandSprites.confirmWords, before: recovered),
        contains('已受理'),
      );
      expect(writes.toSet(), hasLength(1));
    },
  );
  test(
    'read-only inquiry, third-party suggestions and progress never order',
    () async {
      for (final s in ['不要制作鱼缸岛立绘', '鱼缸岛立绘怎么做？', '他说“帮我做鱼缸岛立绘”']) {
        expect(await chat(s), contains('岛服负责'));
      }
      expect(await chat('鱼缸岛立绘做到哪一步了'), contains('制作中'));
      expect(await chat(IslandSprites.confirmWords), contains('先对我说'));
      expect(writes, isEmpty);
    },
  );
  test(
    'asks and confirms in private chat, independent of autonomy, then replays without another charge',
    () async {
      final offer = await chat(ask);
      expect(offer, contains('最高 0.78'));
      expect(writes, isEmpty);
      final repeat = await chat(ask, id: 'second');
      expect(repeat, offer);
      expect(
        await chat(IslandSprites.confirmWords, id: 'owner2', before: offer),
        contains('已受理'),
      );
      expect(await store.heldMicros('f1'), 0);
      expect((await db.query('island_spend_holds')).single['micros'], 630000);
      service = makeService();
      expect(
        await chat(IslandSprites.confirmWords, id: 'owner2', before: offer),
        contains('已经受理'),
      );
      expect(writes, hasLength(1));
    },
  );
  test(
    'starting price, unrelated prices, fractional quotes and changed total',
    () async {
      expect(IslandSprites.quotedCents({'text': '整套立绘：最多 0.78001 元'}), 79);
      for (final s in [
        '整套立绘：0.78元起，按实扣费',
        '整套立绘：固定总价 0.78 元起',
        '单张照片固定总价 0.20 元',
        '整套立绘：最多 0.50 元\n整套立绘：最多 1.50 元',
      ]) {
        expect(IslandSprites.quotedCents({'text': s}), isNull);
      }
      final offer = await chat(ask);
      guide = '整套立绘：最多 0.88 元';
      expect(
        await chat(IslandSprites.confirmWords, id: 'two', before: offer),
        contains('报价变了'),
      );
      expect(writes, isEmpty);
    },
  );
  test(
    'stale balance, disabled sync, server pause, exhausted daily amount, expired quote all stop payment',
    () async {
      final offer = await chat(ask);
      stale = true;
      expect(
        await chat(IslandSprites.confirmWords, before: offer),
        contains('核实'),
      );
      stale = false;
      paused = true;
      expect(
        await chat(IslandSprites.confirmWords, before: offer),
        contains('暂停'),
      );
      paused = false;
      await service.configure(nonce, 50, islandQuotas);
      expect(
        await chat(IslandSprites.confirmWords, before: offer),
        contains('超过'),
      );
      now = now.add(const Duration(minutes: 11));
      expect(
        await chat(IslandSprites.confirmWords, before: offer),
        contains('过期'),
      );
      await service.enable(nonce, false);
      expect(await chat(ask), contains('还没开启'));
      expect(writes, isEmpty);
    },
  );
  test(
    'timeout reserves funds; concurrent and restarted retries use one island reference',
    () async {
      final offer = await chat(ask);
      ack = 'timeout';
      final pair = await Future.wait([
        chat(IslandSprites.confirmWords, before: offer),
        chat(IslandSprites.confirmWords, before: offer),
      ]);
      expect(writes, hasLength(1));
      expect(await store.heldMicros('f1'), 780000);
      expect(pair.join(), contains('回执'));
      service = makeService();
      now = now.add(const Duration(seconds: 31));
      ack = 'ok';
      expect(
        await chat(IslandSprites.confirmWords, id: 'retry', before: offer),
        contains('已受理'),
      );
      expect(writes, hasLength(2));
      expect(writes.toSet(), hasLength(1));
      expect(await store.heldMicros('f1'), 0);
    },
  );
  test(
    'paused island declines and releases, uncertain server result keeps the hold',
    () async {
      final offer = await chat(ask);
      ack = 'not_connected';
      expect(
        await chat(IslandSprites.confirmWords, before: offer),
        contains('没有受理'),
      );
      expect(await store.heldMicros('f1'), 0);
      final next = await chat(ask, id: 'new');
      ack = 'unavailable';
      expect(
        await chat(IslandSprites.confirmWords, before: next),
        contains('确定回执'),
      );
      expect(await store.heldMicros('f1'), 780000);
      final ref = writes.last;
      final receipt = {
        'action': 'isle:sprite_set',
        'ref': ref,
        'fish_id': 'other',
        'ok': true,
        'state': 'done',
        'spent_yuan': '0.68',
      };
      await IslandStore.spriteReceipt(db, 'f1', receipt);
      expect(await store.heldMicros('f1'), 780000);
      await IslandStore.spriteReceipt(db, 'f1', {...receipt, 'fish_id': 'f1'});
      expect(await store.heldMicros('f1'), 0);
    },
  );
  test(
    'upgrade from 4 preserves fish and budget and adds private isolated orders',
    () async {
      await db.execute('DROP TABLE island_sprite_orders');
      await IslandStore.upgrade(db, 4, 5);
      expect((await service.current())!['cents'], 100);
      expect(await db.query('island_sprite_orders'), isEmpty);
    },
  );

  test(
    'both provided sprite identities must agree before settlement',
    () async {
      final offer = await chat(ask);
      final ref = IslandSprites.shownRef(offer)!;
      await db.update(
        'island_sprite_orders',
        {'phase': 'accepted', 'receipt': '41'},
        where: 'ref=?',
        whereArgs: [ref],
      );
      await db.insert('island_spend_holds', {
        'fish': 'f1',
        'turn': ref,
        'micros': 780000,
        'day': '2026-12-12',
      });
      Future<void> verify(String id, int receipt) =>
          IslandStore.spriteReceipt(db, 'f1', {
            'ref': id,
            'receipt_id': receipt,
            'action': 'isle:sprite_set',
            'spent_yuan': '0.63',
            'state': 'done',
            'ok': true,
          });
      await verify('spr_other', 41);
      await verify(ref, 42);
      expect(await store.heldMicros('f1'), 780000);
      await verify(ref, 41);
      expect(await store.heldMicros('f1'), 0);
    },
  );
  for (final bad in [
    {'currency': 'USD'},
    {'receipt_id': 'other'},
  ]) {
    test(
      'conflicting sprite acknowledgement keeps the hold until a single GET can settle it ($bad)',
      () async {
        final offer = await chat(ask);
        directFields.addAll(bad);
        await chat(IslandSprites.confirmWords, before: offer);
        final item = (await service.pendingMediaOrders(nonce)).single;
        expect(item.isSprite, isTrue);
        expect(item.heldMicros, 780000);
        expect(item.ref, writes.single);
        receipts.add({
          'action': 'isle:sprite_set',
          'receipt_id': 'a1',
          'ref': 'spr_other',
          'state': 'done',
          'spent_yuan': '0.63',
          'ok': true,
        });
        expect(
          await service.recheckMediaOrder(nonce, item.ref),
          contains('保留'),
        );
        receipts.single['ref'] = item.ref;
        expect(
          await service.recheckMediaOrder(nonce, item.ref),
          contains('已核实'),
        );
        expect(await service.pendingMediaOrders(nonce), isEmpty);
        expect(writes, hasLength(1));
        expect(await store.heldMicros('f1'), 0);
      },
    );
  }
}
