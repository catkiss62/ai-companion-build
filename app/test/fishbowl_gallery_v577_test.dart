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
  late Map<String, dynamic> listing, reply;
  const example = {
    'work_id': 'w_1',
    'venue_id': 'v_1',
    'title': '码头日落',
    'price_coin': 12,
    'buy': {'work_id': 'w_1'},
  };
  const raw = [137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0];
  late _Pictures photos;
  var legacyOff = false, wrongPart = false, lost = false;
  setUp(() async {
    now = DateTime.utc(2026, 12, 13, 5);
    posts.clear();
    payloads.clear();
    photos = _Pictures();
    legacyOff = false;
    wrongPart = false;
    lost = false;
    listing = {
      'works': [example],
      'fish_id': 'self',
    };
    reply = {
      'ok': true,
      'state': 'done',
      'work_id': 'w_1',
      'order_id': 'po_1',
      'spent_coin': '12',
    };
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
          if (legacyOff && path.startsWith('paint_') && path != 'paint_buy') {
            return http.Response('{}', 404);
          }
          if (lost && path == 'paint_buy') {
            throw http.ClientException('offline');
          }
          final result = switch (path) {
            'paint_look' || 'paint_gallery' => listing,
            'look' =>
              body['read']['topic'] == '怎么做'
                  ? {'ok': true, 'text': '画廊说明示例'}
                  : listing,
            'paint_buy' || 'act' => reply,
            'paint_file' => {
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
  Future<String> buy({
    String msg = 'one',
    String name = 'w_1',
    String? text,
    String venue = '',
    bool autonomous = false,
  }) => service.buyGallery(
    'n',
    msg,
    text ?? '鱼缸岛，买下成品画 $name',
    name,
    () async => false,
    venue: venue,
    autonomous: autonomous,
    library: photos,
  );

  test('browse only shows advertised data and no order', () async {
    listing['token'] = 'private-token';
    final lines = await service.galleryBrowse('n', venue: 'v_1');
    expect(lines, contains('码头日落'));
    expect(lines, contains('w_1'));
    expect(lines, contains('12鲸币'));
    expect(lines, isNot(contains('private-token')));
    expect(posts, ['paint_gallery']);
    expect(payloads.single, {'venue_id': 'v_1'});
  });
  test(
    'exact request sends only the offered command and no media quota',
    () async {
      final result = await buy(name: '码头日落', text: '鱼缸岛，买下成品画《码头日落》');
      expect(result, contains('受理'));
      expect(posts, ['paint_look', 'paint_buy']);
      expect(payloads.last, {'work_id': 'w_1'});
      expect((await service.current())!['coinLeft'], '13');
      expect(await db.query('media_orders'), isEmpty);
      await buy(name: '码头日落', text: '鱼缸岛，买下成品画《码头日落》');
      expect(posts, ['paint_look', 'paint_buy']);
    },
  );
  test(
    'no title guessing, no mixed commands or unsupported templates',
    () async {
      for (final row in [
        {...example, 'buy': null},
        {
          ...example,
          'buy': {'work_id': 'w_else'},
        },
        {...example, 'available': false},
        {...example, 'owned': true},
        {...example, 'price_coin': null},
        {...example, 'price_yuan': 1},
        {...example, 'price_coin': 26},
        {
          ...example,
          'buy': {'work_id': 'w_1', 'loan': 1},
        },
        {
          ...example,
          'world': {'do': 'gallery', 'buy': 'w_1', 'try': 1},
        },
        {...example, 'kind': 'recipe'},
      ]) {
        listing['works'] = [row];
        await buy();
      }
      listing['works'] = [
        example,
        {...example, 'work_id': 'w_2'},
      ];
      await buy(name: '码头日落', text: '鱼缸岛买下画作《码头日落》');
      expect(posts.every((p) => p == 'paint_look'), true);
      expect(await db.query('island_coin_orders'), isEmpty);
    },
  );
  test('no unauthorized purchase based on inferred target or read', () async {
    for (final text in [
      '鱼缸岛，成品画 w_1 多少钱？',
      '鱼缸岛，不要买成品画 w_1',
      '鱼缸岛，买下画作 w_2',
      '鱼缸岛买下成品画 w_1 吗？',
      '鱼缸岛，先别买下画作 w_1',
      '鱼缸岛，买下画作 w_1 再买一幅',
      '鱼缸岛，买下画作 w_1，算了',
    ]) {
      await buy(text: text);
    }
    await buy(autonomous: true, text: '', msg: 'private:1');
    await buy(autonomous: true, text: '鱼缸岛买画', msg: 'turn:1');
    expect(posts, isEmpty);
  });
  test(
    'autonomous work uses a verified live island offer, never gallery management',
    () async {
      legacyOff = true;
      listing['items'] = [
        {
          ...example,
          'world': {'do': 'gallery', 'buy': 'w_1'},
        },
      ];
      listing.remove('works');
      await buy(msg: 'turn:t42', text: '', autonomous: true);
      expect(posts, ['paint_look', 'look', 'act']);
      expect(payloads.last['world'], {'do': 'gallery', 'buy': 'w_1'});
      expect(payloads.last['ref'], startsWith('ia_'));
    },
  );
  test('shop guide fallback only provides information', () async {
    legacyOff = true;
    listing = {};
    expect(await service.galleryBrowse('n'), contains('画廊说明示例'));
    expect(posts, ['paint_look', 'look', 'look']);
    expect(payloads.last['read'], {'topic': '怎么做', 'verb': '画廊'});
  });
  test(
    'foreign accounts, stale rows and paused agency cannot issue orders',
    () async {
      listing['fish_id'] = 'other';
      await expectLater(buy(), throwsA(isA<IslandError>()));
      listing = {
        'fish_id': 'self',
        'stale': true,
        'works': [example],
      };
      await expectLater(buy(), throwsA(isA<IslandError>()));
      await store.autonomy('self', false);
      await buy();
      expect(posts, ['paint_look', 'paint_look']);
    },
  );
  test('ambiguous network response is never retried after dispatch', () async {
    lost = true;
    expect(await buy(), contains('待核对'));
    lost = false;
    await buy();
    expect(posts, ['paint_look', 'paint_buy']);
    expect((await db.query('island_coin_orders')).single['phase'], 'sent');
  });
  test(
    'file receipt uses official paint_file chunks; no ack before durable import',
    () async {
      reply['pictures'] = [
        {'n': 0, 'work_id': 'w_1', 'parts': 2, 'bytes': raw.length},
      ];
      reply['done'] = 'POST paint_done {order_id, n}';
      wrongPart = true;
      expect(await buy(), contains('未收齐'));
      expect(photos.saved, isEmpty);
      expect(posts, ['paint_look', 'paint_buy', 'paint_file']);
      wrongPart = false;
      expect(await buy(), contains('已保存'));
      expect(photos.saved.single, raw);
      expect(posts, [
        'paint_look',
        'paint_buy',
        'paint_file',
        'paint_file',
        'paint_file',
        'paint_done',
      ]);
      expect(payloads.last, {'order_id': 'po_1', 'n': 0});
      await buy();
      expect(posts.where((p) => p == 'paint_buy'), hasLength(1));
    },
  );

  test(
    'a different turn or message cannot pay twice for an owned work',
    () async {
      await buy();
      await buy(msg: 'turn:two', autonomous: true, text: '');
      expect(posts.where((p) => p == 'paint_buy'), hasLength(1));
      expect((await service.current())!['coinLeft'], '13');
    },
  );
  test(
    'a dropped file is recovered by album sync with no second order',
    () async {
      reply['pictures'] = [
        {'n': 0, 'work_id': 'w_1', 'parts': 2, 'bytes': raw.length},
      ];
      reply['done'] = 'POST paint_done {order_id}';
      wrongPart = true;
      expect(await buy(), contains('未收齐'));
      wrongPart = false;
      await service.recoverGallery(library: photos);
      expect(photos.saved, isEmpty);
      now = now.add(const Duration(minutes: 3));
      await service.syncIslandPhotos(library: photos);
      expect(photos.saved.single, raw);
      expect(posts, [
        'paint_look',
        'paint_buy',
        'paint_file',
        'paint_file',
        'paint_file',
        'paint_done',
      ]);
      now = now.add(const Duration(minutes: 5));
      await service.recoverGallery(library: photos);
      expect(photos.saved, hasLength(1));
    },
  );
  test(
    'a complete owner title must still match the purchase argument',
    () async {
      const request = '鱼缸岛，买下成品画《码头日落》';
      await buy(name: 'w_else', text: request);
      expect(posts.where((p) => p == 'paint_buy'), isEmpty);
      await buy(text: request);
      expect(posts.where((p) => p == 'paint_buy'), hasLength(1));
    },
  );
  test('unrelated offer terms are never sent to the island', () async {
    listing['works'] = [
      {
        ...example,
        'buy': {'do': 'paint_buy', 'work_id': 'w_1', 'url': 'invalid'},
      },
    ];
    await buy();
    expect(posts, ['paint_look']);
    expect(await db.query('island_coin_orders'), isEmpty);
  });

  Future<void> stageAfter(int days) async {
    now = now.add(Duration(days: days));
    await IslandCoinLedger.sync(db, 'self', now, {
      'coinBalance': '123.5',
      'coinRate': '0.01',
    });
    expect(
      await store.stageTurn(
        'self',
        'unrelated_$days',
        {'action': 'none'},
        now.millisecondsSinceEpoch + 10000,
        now,
      ),
      isTrue,
    );
  }

  test(
    'three days of other turns preserve both file recovery and work dedup',
    () async {
      reply['pictures'] = [
        {'n': 0, 'work_id': 'w_1', 'parts': 2, 'bytes': raw.length},
      ];
      wrongPart = true;
      await buy();
      wrongPart = false;
      await stageAfter(3);
      await service.recoverGallery(library: photos);
      expect(photos.saved.single, raw);
      await stageAfter(4);
      await buy(msg: 'later');
      expect(posts.where((p) => p == 'paint_buy'), hasLength(1));
      expect(await store.savedTurn('self', 'unrelated_3'), isNull);
    },
  );

  test('expired metadata is retired without forgetting ownership', () async {
    reply['pictures'] = [
      {'n': 0, 'work_id': 'w_1', 'parts': 2, 'bytes': raw.length},
    ];
    wrongPart = true;
    await buy();
    wrongPart = false;
    await stageAfter(8);
    final row = (await db.query('island_turns', where: 'sent=1')).single;
    expect(jsonDecode(row['answer'] as String), {'paint_buy': 'w_1'});
    await service.recoverGallery(library: photos);
    expect(photos.saved, isEmpty);
    await buy(msg: 'another');
    expect(posts.where((p) => p == 'paint_buy'), hasLength(1));
  });

  test(
    'HTTP 200 island refusal releases a retail hold only for the right order',
    () async {
      legacyOff = true;
      listing['works'] = [
        {
          ...example,
          'world': {'do': 'gallery', 'buy': 'w_1'},
        },
      ];
      reply = {'ok': false, 'code': 'PLACE_SHORT', 'fish_id': 'self'};
      expect(await buy(), contains('没有受理'));
      expect((await service.current())!['coinLeft'], '25');
      expect(
        (await db.query('island_coin_orders')).single['phase'],
        'cancelled',
      );
      await stageAfter(3);
      expect(await db.query('island_turns', where: 'sent=1'), isEmpty);
      reply['ref'] = 'different';
      expect(await buy(msg: 'different request'), contains('待核对'));
      expect((await service.current())!['coinLeft'], '13');
    },
  );

  test(
    'a model-selected shop cannot resolve a duplicate or paged title',
    () async {
      const request = '鱼缸岛，买下成品画《码头日落》';
      listing['works'] = [
        example,
        {...example, 'work_id': 'w_2', 'venue_id': 'v_2'},
      ];
      await buy(text: request, venue: 'v_1');
      listing['works'] = [example];
      listing['more'] = true;
      await buy(text: request, venue: 'v_1');
      listing.remove('more');
      listing['shops'] = [
        {'venue_id': 'v_2', 'name': '第二家画铺'},
      ];
      await buy(text: request, venue: 'v_1');
      expect(posts, ['paint_look', 'paint_look', 'paint_look']);
      expect(await db.query('island_coin_orders'), isEmpty);
    },
  );
}
