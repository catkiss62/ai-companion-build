import 'dart:convert';

import 'package:ai_companion_localfirst/core/agent/fishbowl_tools.dart';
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
  final now = DateTime.utc(2026, 12, 13, 7);
  late Database db;
  late IslandService island;
  late Map<String, Object?> prefs;
  late List<Map<String, String>> friends;
  late List<Map<String, Object?>> album;
  late List<Map> sends;
  late Map<String, Object?> social;
  late Map? ack;
  late bool drop;
  int sequence = 0;
  const picture = 'al_0000000000000001';
  const card = {'to': '阿鲸', 'item': '贺卡'};
  const ask = '鱼缸岛，送阿鲸一张贺卡';
  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 13,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    addTearDown(db.close);
    final store = IslandStore(open: () async => db);
    await store.save('f0', {'id': 'f0', 'name': '本鲸'}, now);
    await store.setEnabled('f0', true);
    await store.autonomy('f0', true);
    await store.configure('f0', 300, islandQuotas);
    await IslandCoinLedger.sync(db, 'f0', now, {
      'coinBalance': '250',
      'coinRate': '0.01',
    });
    prefs = {'paused': false, 'social_day_cents_effective': 50};
    friends = [
      {'fish_id': 'f1', 'name': '阿鲸'},
      {'fish_id': 'f2', 'name': '栗子'},
    ];
    album = [
      {'item_id': picture, 'kind': 'photo', 'state': 'done', 'what': '雨后'},
      {
        'item_id': 'al_0000000000000002',
        'kind': 'photo',
        'state': 'done',
        'what': '早晨',
      },
    ];
    sends = [];
    ack = null;
    drop = false;
    social = {
      '今天还能花': '0.50',
      '普通照': '0.25',
      '礼物': {'贺卡': '0.02', '一束小花': '0.12'},
    };
    island = IslandService(
      store: store,
      clock: () => now,
      readCredential: () async => '{"id":"f0","nonce":"n","token":"offline"}',
      writeCredential: (_) async {},
      eraseCredential: () async {},
      client: IslandClient(
        open: () => MockClient((req) async {
          final path = req.url.pathSegments.last;
          http.Response json(Map data) =>
              http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
          if (req.method == 'POST' && path != 'settings') {
            final payload = jsonDecode(utf8.decode(req.bodyBytes)) as Map;
            sends.add(payload);
            if (drop) throw http.ClientException('lost ack');
            if (ack != null) return json(ack!);
            if (path == 'jingyu') {
              return json({
                'ok': true,
                'receipts': [
                  {'do': payload['jy'][0]['do'], 'ok': true},
                ],
              });
            }
            if (path == 'rate') {
              return json({'ok': true, 'score': payload['score']});
            }
            expect(path, 'social');
            return json({
              'ok': true,
              'state': 'paid',
              'price_yuan': switch (payload['do']) {
                'trip' => payload['photo'] == null ? '0.04' : '0.29',
                'note' => '0.10',
                _ => '0.02',
              },
            });
          }
          return json(switch (path) {
            'status' => {
              'fish_id': 'f0',
              'town_name': '本鲸',
              'outside_state': 'in_town',
              'isle': {'open': true, 'here': true},
              'piggy_yuan': '3.00',
              'today_town_spend_yuan': '0.00',
            },
            'spending' => {
              'fish_id': 'f0',
              'currency': 'CNY',
              'today': '0.00',
              'items': [],
            },
            'settings' => {'settings': prefs},
            'bonds' => {'friends': friends},
            'social' => social,
            'album' => {
              'fish_id': 'f0',
              'items': album,
              'making': [],
              'given_back': [],
            },
            'jingyu' => {
              'ok': true,
              '鲸遇': {
                '招呼': [
                  {'fish_id': 'f3', 'name': '白白'},
                ],
              },
            },
            _ => throw StateError('unexpected request $path'),
          });
        }),
      ),
    );
  });
  Future<String> perform(
    String text,
    String op,
    Map args, {
    String? id,
    List<String> recent = const [],
  }) async {
    return island.directSocial(
      'n',
      op,
      args,
      id ?? 'm${++sequence}',
      userText: text,
      recent: recent,
      cancelled: () async => false,
    );
  }

  test(
    'direct tools remain distinct and do not route a media order through a free action',
    () {
      expect(
        FishbowlTools.valid(FishbowlTools.friends, {'op': 'gift', ...card}),
        isTrue,
      );
      expect(
        FishbowlTools.valid(FishbowlTools.friends, {
          'op': 'party',
          'with': ['阿鲸', '栗子'],
          'photo': 'plain',
        }),
        isTrue,
      );
      expect(
        FishbowlTools.valid(FishbowlTools.friends, {
          'op': 'phone',
          'with': ['阿鲸'],
        }),
        isFalse,
      );
      expect(
        FishbowlTools.valid(FishbowlTools.jingyu, {
          'op': 'post',
          'photo': 'new',
        }),
        isFalse,
      );
      expect(
        FishbowlTools.valid(FishbowlTools.jingyu, {
          'op': 'post',
          'photo': picture,
        }),
        isTrue,
      );
      expect(
        FishbowlTools.valid(FishbowlTools.media, {
          'op': 'song',
          'words': '谢谢',
          'occasion': '谢谢',
        }),
        isTrue,
      );
      expect(
        FishbowlTools.valid(FishbowlTools.media, {
          'op': 'photo',
          'post': '下雪啦',
          'post_to': 'shop',
        }),
        isTrue,
      );
      expect(
        FishbowlTools.valid(FishbowlTools.media, {
          'op': 'art',
          'post_to': 'shop',
        }),
        isFalse,
      );
      expect(
        FishbowlTools.valid(FishbowlTools.media, {
          'op': 'rate_photo',
          'score': 5,
        }),
        isFalse,
      );
      expect(
        FishbowlTools.valid(FishbowlTools.media, {'op': 'rate_photo'}),
        isTrue,
      );
    },
  );
  test(
    'gift, paper, trip and party settle their own CNY payments against the joint daily budget',
    () async {
      final issued = [
        await perform(ask, 'gift', card),
        await perform('在鱼缸岛日报登一句祝福，写“愿你旅途愉快”', 'note', {'text': '愿你旅途愉快'}),
        await perform('请阿鲸去码头看日落', 'trip', {'to': 'f1', 'place': 'pier'}),
        await perform('鱼缸岛，请阿鲸和栗子在海风咖啡馆办个聚会', 'party', {
          'with': ['阿鲸', '栗子'],
          'venue': 'cafe',
        }),
      ];
      expect(sends.map((s) => s['do']), [
        'gift',
        'note',
        'trip',
        'party',
      ], reason: '$issued');
      expect(issued, everyElement(startsWith('岛服确认')));
      expect(sends.first['to'], 'f1');
      expect(sends[1]['size'], '一行');
      expect(sends[2]['with'], 'f1');
      expect(sends[3]['guests'], ['f1', 'f2']);
      expect(
        (await island.store.profile('f0', at: now))['localLeftMicros'],
        2820000,
      );
      expect(
        (await db.query('island_social_sends')).toString(),
        isNot(contains('愿你旅途愉快')),
      );
      expect(
        (await db.query('island_turns')).toString(),
        isNot(contains('愿你旅途愉快')),
      );
    },
  );
  test(
    'actual charge and reference survive duplicate execution and reply loss',
    () async {
      ack = {'ok': true, 'state': 'paid', 'price_yuan': '0.12'};
      final a = await Future.wait([
        for (int i = 0; i < 3; i++) perform(ask, 'gift', card, id: 'same'),
      ]);
      expect(sends, hasLength(1), reason: a.toString());
      expect(
        (await island.store.profile('f0', at: now))['localLeftMicros'],
        2880000,
      );
      drop = true;
      for (int i = 0; i < 2; i++) {
        expect(await perform(ask, 'gift', card, id: 'lost'), startsWith('待核对'));
      }
      expect(sends, hasLength(2));
      expect(
        (await island.store.profile('f0', at: now))['localLeftMicros'],
        2860000,
      );
    },
  );
  test(
    'explicit refusal reclaims reservation but conflicting ack never retries',
    () async {
      ack = {'ok': false, 'why': 'budget', 'reason': '未收款'};
      expect(await perform(ask, 'gift', card), contains('未受理'));
      expect(
        (await island.store.profile('f0', at: now))['localLeftMicros'],
        3000000,
      );
      ack = {'ok': true, 'state': 'paid', 'ref': 'other', 'price_yuan': '0.02'};
      expect(
        await perform(ask, 'gift', card, id: 'conflict'),
        startsWith('待核对'),
      );
      expect(
        await perform(ask, 'gift', card, id: 'conflict'),
        startsWith('待核对'),
      );
      expect(sends, hasLength(2));
    },
  );
  test(
    'live sender and consent are required, duplicate names do not select an arbitrary fish',
    () async {
      for (final u in [
        '鱼缸岛，不要给阿鲸送贺卡',
        '鱼缸岛，能送阿鲸贺卡吗？',
        '鱼缸岛，给阿鲸送贺卡，先让我确认',
        '给栗子送一张贺卡',
        '给阿鲸鱼送一张贺卡',
        '给阿鲸送个小夜灯',
        '给阿鲸送贺卡，最多0.01元',
      ]) {
        await perform(u, 'gift', card);
        expect(sends, isEmpty, reason: u);
      }
      await perform('请阿鲸去海边玩', 'trip', {'place': 'pier', 'to': '阿鲸'});
      await perform(
        ask,
        'gift',
        {...card, 'words': '我在旅行前要请假'},
        recent: ['我在旅行前要请假'],
      );
      await perform('鱼缸岛，请给阿鲸送贺卡，附言“生日快乐”', 'gift', {...card, 'words': '换一段'});
      await perform('鱼缸岛，给阿鲸送贺卡', 'gift', {...card, 'occasion': '约会'});
      await perform('鱼缸岛，登一行日报祝福', 'note', {'kind': '表白', 'text': '你好'});
      friends.add({'fish_id': 'f4', 'name': '阿鲸'});
      await perform(ask, 'gift', card);
      await perform(ask, 'gift', {...card, 'to': 'f1'});
      expect(sends, isEmpty);
    },
  );
  test(
    'unpriced listed gift is settled by receipt unless a personal ceiling was specified',
    () async {
      social['礼物'] = {
        '贺卡': {'enabled': true},
      };
      await perform('给阿鲸送贺卡，最多2鲸币', 'gift', card);
      expect(sends, isEmpty);
      expect(await perform(ask, 'gift', card), startsWith('岛服确认'));
      expect(sends, hasLength(1));
      expect(
        (await island.store.profile('f0', at: now))['localLeftMicros'],
        2980000,
      );
    },
  );
  test(
    'coin-priced gift honors the available amount and its coin receipt',
    () async {
      social['礼物'] = {
        '贺卡': {'price_coin': 3},
      };
      ack = {'ok': true, 'state': 'paid', 'spent_coin': '2.5'};
      await perform('给阿鲸送贺卡，最多2鲸币', 'gift', card);
      expect(sends, isEmpty);
      expect(await perform(ask, 'gift', card), startsWith('岛服确认'));
      expect(sends, hasLength(1));
      expect(
        (await island.store.profile('f0', at: now))['localLeftMicros'],
        2975000,
      );
    },
  );
  test(
    'explicit official and local limits are retained, omitted website cap is allowed',
    () async {
      prefs['day_cap_cents'] = 0;
      await perform(ask, 'gift', card);
      prefs['day_cap_cents'] = 1;
      await perform(ask, 'gift', card);
      prefs.remove('day_cap_cents');
      prefs['social_day_cents_effective'] = 0;
      await perform(ask, 'gift', card);
      prefs['social_day_cents_effective'] = 50;
      await island.store.configure('f0', 1, islandQuotas);
      await perform(ask, 'gift', card);
      expect(sends, isEmpty);
      await island.store.configure('f0', 2, islandQuotas);
      expect(await perform(ask, 'gift', card), startsWith('岛服确认'));
      await perform(ask, 'gift', card);
      expect(sends, hasLength(1));
    },
  );
  test('only the exact incoming greeting can be declined', () async {
    await perform('鱼缸岛，拒绝白白的招呼', 'no', {'to': '阿鲸'});
    expect(sends, isEmpty);
    final result = await perform('鲸遇，婉拒白白的招呼', 'no', {'to': '白白'});
    expect(sends, hasLength(1), reason: result);
    expect(sends.single['jy'], [
      {'do': 'no', 'to': '白白'},
    ]);
    expect(result, startsWith('岛服确认'));
  });
  test(
    'a public caption reuses the original, without spending or accepting private images',
    () async {
      const post = {'photo': 'latest', 'text': '雨后天晴啦'};
      const u = '用最新一张照片发鲸遇动态，配文“雨后天晴啦”';
      await perform('把岛上的照片发给我看看', 'post', post);
      await perform(u, 'post', {...post, 'photo': 'al_0000000000000002'});
      await perform(u, 'post', {...post, 'photo': 'new'});
      await perform(u, 'post', {...post, 'text': '别的内容'});
      expect(sends, isEmpty);
      final reply = await perform(u, 'post', post);
      expect(sends, hasLength(1), reason: reply);
      expect(sends.single['jy'], [
        {'do': 'post', 'photo': picture, 'text': '雨后天晴啦'},
      ]);
      expect(reply, startsWith('岛服确认'));
      album.first['private'] = true;
      await perform('用岛上照片$picture发鲸遇动态', 'post', {...post, 'photo': picture});
      expect(sends, hasLength(1));
      expect(await db.query('island_coin_orders'), isEmpty);
    },
  );
  test(
    'attached trip photo consumes one slot, zero quota never turns it into an order without a photo',
    () async {
      const user = '鱼缸岛，请阿鲸去码头看日落并拍张合照';
      const trip = {'place': 'pier', 'to': '阿鲸', 'photo': 'plain'};
      await island.store.configure('f0', 300, {...islandQuotas, 'photo': 0});
      await perform(user, 'trip', trip);
      expect(sends, isEmpty);
      await island.store.configure('f0', 300, islandQuotas);
      final paid = await perform('$user，最多0.29元', 'trip', trip);
      expect(sends, hasLength(1), reason: paid);
      expect(sends.single['photo'], 'plain');
      expect(
        (await island.store.profile('f0', at: now))['localLeftMicros'],
        2710000,
      );
      expect(await db.query('island_media_requests'), hasLength(1));
    },
  );
  test(
    'public words need explicit scope and pricing respects combined fees',
    () async {
      await perform('阿鲸在海边。给栗子送一张贺卡', 'gift', card);
      await perform('我心里想“有些事情不想说给别人”。给阿鲸送贺卡', 'gift', {
        ...card,
        'words': '有些事情不想说给别人',
      });
      await perform('给阿鲸登日报祝福', 'note', {'text': '在海边玩得开心'});
      await perform('给阿鲸送贺卡，最多1鲸币', 'gift', card);
      await perform('给阿鲸送贺卡，0.01元以内', 'gift', card);
      await perform('鱼缸岛，请阿鲸去码头看日落并拍张合照，最多0.28元', 'trip', {
        'place': 'pier',
        'to': '阿鲸',
        'photo': 'plain',
      });
      expect(sends, isEmpty);
      final result = await perform('请给阿鲸送张贺卡，最多2鲸币，写上“生日快乐”', 'gift', card);
      expect(sends, hasLength(1), reason: result);
      expect(sends.single['words'], '生日快乐');
      expect(
        (await island.store.profile('f0', at: now))['localLeftMicros'],
        2980000,
      );
    },
  );
  test(
    'photo post stays public-only and preserves actual album filters',
    () async {
      const post = {'photo': 'latest', 'text': '晒晒今天的照片'};
      await perform('鲸遇，给阿鲸发最新一张照片', 'post', post);
      await perform('鲸遇发我和阿鲸的合照', 'post', post);
      await perform('鲸遇，发下雪的照片', 'post', post);
      expect(sends, isEmpty);
      final result = await perform('用早晨那张照片发鲸遇动态', 'post', post);
      expect(sends, hasLength(1), reason: result);
      expect(sends.single['jy'].single['photo'], 'al_0000000000000002');
    },
  );
  test('rating passes the verified order and score only', () async {
    await island.client.ratePhoto('test', 'sm_1', 4);
    expect(sends.single, {'order_id': 'sm_1', 'score': 4});
    expect(
      () => island.client.ratePhoto('test', 'sm_1', 7),
      throwsA(isA<IslandError>()),
    );
  });
}
