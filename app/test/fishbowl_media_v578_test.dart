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
  final now = DateTime.utc(2026, 12, 13, 8);
  late Database db;
  late IslandService service;
  late IslandStore store;
  late Map<String, dynamic> prefs;
  late String currency;
  final sent = <Map>[];
  late bool skipped;
  late Map<String, dynamic> ratingAck;
  final events = <Map<String, Object>>[];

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
    sent.clear();
    events.clear();
    prefs = {
      'paused': false,
      'social_day_cents': null,
      'social_day_cents_effective': 300,
    };
    currency = 'coin';
    skipped = false;
    ratingAck = {'ok': true};
    store = IslandStore(open: () async => db);
    await store.save('self', {'id': 'self'}, now);
    await store.setEnabled('self', true);
    await store.autonomy('self', true);
    await store.configure('self', 300, islandQuotas);
    await IslandCoinLedger.sync(db, 'self', now, {
      'coinBalance': '300',
      'coinRate': '0.01',
    });
    service = IslandService(
      store: store,
      clock: () => now,
      readCredential: () async => '{"id":"self","token":"offline","nonce":"n"}',
      writeCredential: (_) async {},
      eraseCredential: () async {},
      client: IslandClient(
        clock: () => now,
        open: () => MockClient((r) async {
          final op = r.url.pathSegments.last;
          final body = r.bodyBytes.isEmpty
              ? const {}
              : jsonDecode(utf8.decode(r.bodyBytes)) as Map;
          if (const {'photo', 'song', 'paint_buy', 'rate'}.contains(op)) {
            expect(r.method, 'POST');
            sent.add({'op': op, ...body});
          }
          final data = switch (op) {
            'status' => {
              'fish_id': 'self',
              'town_name': '小蓝',
              'outside_state': 'in_town',
              'piggy_yuan': '4.00',
              'today_town_spend_yuan': '0.00',
            },
            'settings' => {'settings': prefs},
            'spending' => {
              'fish_id': 'self',
              'currency': 'CNY',
              'today': '0.00',
              'items': [],
            },
            'album' => {'fish_id': 'self', 'items': [], 'making': []},
            'social' => {
              '今天还能花': '3.00',
              '普通照': '0.20',
              '艺术照': '0.30',
              '点歌': '0.50',
            },
            'bonds' => {
              'friends': [
                {'fish_id': 'f_a', 'name': '蓝蓝'},
              ],
            },
            'photo' || 'song' => {
              'order_id': 'sm_demo',
              'state': 'making',
              'price_yuan': '0.20',
              if (skipped) 'post_skipped': 'off',
            },
            'paint_look' => {
              'fish_id': 'self',
              'works': [
                {
                  'work_id': 'w_1',
                  'title': '晴空',
                  'venue_id': 'v_1',
                  if (currency == 'coin')
                    'price_coin': '12'
                  else
                    'price_yuan': '0.12',
                  'buy': {'work_id': 'w_1'},
                },
              ],
            },
            'paint_buy' => {
              'ok': true,
              'state': 'done',
              'work_id': 'w_1',
              'order_id': 'po_1',
              if (currency == 'coin')
                'spent_coin': '12'
              else
                'spent_yuan': '0.12',
            },
            'rate' => ratingAck,
            'events' => {'items': events, 'next': 'p1'},
            _ => throw StateError('Unexpected mock route $op'),
          };
          return http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
        }),
      ),
    );
  });

  Future<String> order(
    String kind,
    Map fields, {
    String user = '',
    String id = 'x',
  }) => service.requestIslandMedia(
    'n',
    kind,
    user.isEmpty ? 'turn:$id' : id,
    {'kind': kind, ...fields},
    ownerRequest: user,
    packet: user.isEmpty ? {} : null,
    cancelled: () async => false,
  );

  test('the official settings subset still allows a quoted photo', () async {
    final result = await order('photo', {'occasion': '春游'});
    expect(sent.single['occasion'], '春游', reason: result);
  });

  for (final cap in [
    'day_cap_cents',
    'social_day_cents',
    'social_day_cents_effective',
  ]) {
    test('$cap = 0 still closes a media order', () async {
      prefs[cap] = 0;
      await order('photo', {});
      expect(sent, isEmpty);
    });
  }

  test('weekly count still wins over a valid invitation', () async {
    await store.configure('self', 300, {...islandQuotas, 'photo': 0});
    await order('photo', {'post': '雨晴了'});
    expect(sent, isEmpty);
  });

  for (final title in ['不能说的秘密', '告白气球', '恋爱循环']) {
    test('a title is not a confession: $title', () async {
      final request = '鱼缸岛，给蓝蓝点歌《$title》，附言“祝你生日快乐呀”。';
      expect(
        islandMediaCaptionAuthorized(request, 'song', 'title', title),
        isTrue,
      );
      expect(
        islandMediaCaptionAuthorized(request, 'song', 'words', '祝你生日快乐呀'),
        isTrue,
      );
      expect(
        islandMediaCaptionAuthorized(request, 'song', 'words', '其他文字'),
        isFalse,
      );
      final result = await order('song', {
        'title': title,
        'to': '蓝蓝',
        'words': '替换文字',
        'occasion': '生日',
      }, user: request);
      expect(sent, hasLength(1), reason: result);
      expect(sent.single['title'], title);
      expect(sent.single['to'], 'f_a');
      expect(sent.single['words'], '祝你生日快乐呀');
      expect(sent.single['occasion'], 'birthday');
    });
  }

  test(
    'no hidden contact details or romantic orders in optional fields',
    () async {
      for (final bad in [
        {'occasion': 'confess'},
        {'words': '我爱你'},
        {'words': '我的接入码是别的东西'},
        {'title': 'http://invalid.test'},
        {'title': 'fbo_not_public'},
      ]) {
        await order('song', {'to': 'f_a', 'title': '晴天', ...bad});
      }
      await order('photo', {'post': '我的手机号是12345678900'});
      await order('photo', {'post_to': 'shop'});
      await order('photo', {'post': '一起玩', 'post_to': 'someone'});
      expect(sent, isEmpty);
    },
  );

  test('a private photo stays private even if planner added a post', () async {
    final result = await order('photo', {
      'post': '擅自配文',
      'post_to': 'shop',
    }, user: '鱼缸岛，拍一张普通照片。');
    expect(sent.single.containsKey('post'), isFalse, reason: result);
    expect(sent.single.containsKey('to'), isFalse);
    expect(result, contains('没有公开发布'));
  });
  test(
    'a requested post is sent with the order, no additional photo if skipped',
    () async {
      skipped = true;
      const request = '鱼缸岛，拍一张普通照片，配文“今天晴空万里”，发到鲸遇。';
      final result = await order('photo', {'post': '另一段文字'}, user: request);
      expect(sent, hasLength(1), reason: result);
      expect(sent.single['post'], '今天晴空万里');
      expect(result, contains('未接受随照片'));
      await order('photo', {'post': '重交'}, user: request);
      expect(sent, hasLength(1));
      expect(await db.query('media_orders'), hasLength(1));
    },
  );
  test('the shop audience uses the official to field', () async {
    await order('art', {'post': '夕阳正好', 'post_to': 'shop', 'occasion': '旅行'});
    expect(sent.single['post'], '夕阳正好');
    expect(sent.single['to'], 'shop');
    expect(sent.single['style'], 'art');
    expect(sent.single['occasion'], '旅行');
    expect(sent.single.containsKey('post_to'), isFalse);
  });
  test('a caption mentioning regulars does not enlarge the audience', () async {
    const args = {'post': '让熟客也能看', 'post_to': 'shop'};
    await order('photo', args, user: '鱼缸岛，拍张照片，配文“让熟客也能看”，发到鲸遇。');
    expect(sent, isEmpty);
    final result = await order(
      'photo',
      args,
      id: 'y',
      user: '鱼缸岛，拍张照片，配文“春游照”，发到鲸遇，熟客也能看。',
    );
    expect(sent.single['to'], 'shop', reason: result);
    expect(sent.single['post'], '春游照');
  });

  Future<String> buy(String line) =>
      service.buyGallery('n', 'm1', line, '晴空', () async => false);
  test('gallery context, normal prefixes and optional limit', () {
    for (final s in [
      '帮我在鱼缸岛买下成品画《晴空》',
      '这幅不错。鱼缸岛，买下成品画《晴空》',
      '鱼缸岛，买下成品画《晴空》，最多20鲸币',
    ]) {
      expect(IslandGallery.purchaseTarget(s), '晴空', reason: s);
    }
    for (final s in [
      '假设我说，鱼缸岛，买下成品画《晴空》',
      '这幅不错，但还是别买。鱼缸岛，买下成品画《晴空》',
      '你觉得在鱼缸岛买下成品画《晴空》可以吗？',
      '鱼缸岛，买下成品画《晴空》，最多20鲸币，先别买',
    ]) {
      expect(IslandGallery.purchaseTarget(s), isNull, reason: s);
    }
  });
  for (final coins in [true, false]) {
    test('price limit across currencies, listed as coins: $coins', () async {
      currency = coins ? 'coin' : 'yuan';
      for (final limit in ['11鲸币', '0.11元', '0鲸币', '0元']) {
        expect(await buy('帮我在鱼缸岛买下成品画《晴空》，最多$limit'), contains('限额'));
      }
      expect(sent, isEmpty);
      final result = await buy('这幅不错。鱼缸岛，买下成品画《晴空》，最多12鲸币。');
      expect(sent, hasLength(1), reason: result);
      expect(sent.single['work_id'], 'w_1');
      expect(await db.query('media_orders'), isEmpty);
    });
  }
  Future<void> completed(String oid, int minutes) async {
    final at = now.subtract(Duration(minutes: minutes)).millisecondsSinceEpoch;
    final rid = 'event:media:$oid';
    await db.insert('media_orders', {
      'fish': 'self',
      'oid': oid,
      'state': 'done',
      'category': 'photo',
    });
    await db.insert('receipts', {
      'fish': 'self',
      'rid': rid,
      'at': at,
      'label': '已完成',
      'action': 'media',
      'detail': '',
      'spent': '',
    });
    await db.insert('island_album_inbox', {
      'fish': 'self',
      'rid': rid,
      'at': at,
      'oid': oid,
      'identity_hash': '',
    });
  }

  Future<String> rate(String text) =>
      service.rateIslandPhoto('n', text, now, () async => false);
  for (final kind in ['photo_done', 'photo_for_you', 'paint_done', 'other']) {
    test('only a personal photo_done event can stand alone: $kind', () async {
      events.add({
        'id': 1,
        'kind': 'media',
        'ts': now.millisecondsSinceEpoch ~/ 1000 - 15,
        'data': {
          'what': kind == 'other' ? 'photo_done' : kind,
          'order_id': 'sm_cross',
          if (kind == 'other') 'paid_by': {'fish_id': 'f_not_me'},
        },
      });
      await service.syncEventsOnce(alsoReceipts: false);
      expect(await db.query('island_album_inbox'), hasLength(1));
      expect(await db.query('media_orders'), isEmpty);
      final ack = await rate('给鱼缸岛的照片打五星');
      if (kind == 'photo_done') {
        expect(sent.single, {'op': 'rate', 'order_id': 'sm_cross', 'score': 5});
        expect(ack, startsWith('岛服确认'));
      } else {
        expect(sent, isEmpty, reason: ack);
      }
    });
  }
  test('a conflicting score is not a confirmed rating', () async {
    await completed('sm_new', 2);
    ratingAck = {'ok': true, 'score': 3};
    expect(await rate('给照片打四星'), startsWith('待核对'));
    expect(sent, hasLength(1));
  });
  test('rating window is bounded by now and the original message', () async {
    final asked = now.subtract(const Duration(minutes: 20));
    Future<String> requested() =>
        service.rateIslandPhoto('n', '给照片打四星', asked, () async => false);
    await completed('sm_late', 1);
    await completed('sm_expired', 30);
    await requested();
    expect(sent, isEmpty);
    await completed('sm_visible', 23);
    expect(await requested(), startsWith('岛服确认'));
    expect(sent.single['order_id'], 'sm_visible');
  });
  test(
    'owner rating uses a recent completed photo and exact score only',
    () async {
      await completed('sm_old', 31);
      await rate('鱼缸岛，给这张照片打四星');
      expect(sent, isEmpty);
      await completed('sm_new', 8);
      for (final text in [
        '给你五分钟',
        '这张照片5星吗？',
        '鱼缸岛，1到5星',
        '假如我给五星',
        '对方说“给照片打五星”',
        '4.5星',
        '6星',
      ]) {
        await rate(text);
      }
      expect(sent, isEmpty);
      expect(islandPhotoScore('⭐⭐⭐⭐'), 4);
      expect(await rate('鱼缸岛，给这张照片打四星'), contains('岛服确认'));
      expect(sent.single, {'op': 'rate', 'score': 4, 'order_id': 'sm_new'});
      await completed('sm_other', 8);
      await rate('5星');
      expect(sent, hasLength(1));
    },
  );
}
