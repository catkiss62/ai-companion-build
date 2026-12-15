import 'dart:convert';
import 'package:ai_companion_localfirst/core/agent/dsh_app_tools.dart';
import 'package:ai_companion_localfirst/core/agent/dsh_owner.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_coin_ledger.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'support/dsh_events.dart';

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
      dshTransport: DshTestTransport(),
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
  const photoThread = ['用户：鱼缸岛那张照片呢？', '小鲸鱼：岛上的照片洗好啦。'];
  const tool = 'app_island_rate_photo';
  DshAppTools tools(DshOwner owner, List<String> recent) => DshAppTools(
    service: service,
    owner: owner,
    nonce: 'n',
    messageId: 'rating',
    at: now,
    stopped: () async => false,
    attach: null,
    recent: recent,
  );

  for (final (words, stars) in [
    ('4 星', 4),
    ('四颗星', 4),
    ('这张照片我给五星', 5),
    ('给这张合影打四星', 4),
    ('⭐⭐⭐', 3),
  ]) {
    test(
      'a local photo follow-up exposes the exact score for $words',
      () async {
        final owner = DshOwner.parse(words);
        expect(owner.direct(photoThread, false), true);
        expect(owner.direct(photoThread, false, anotherDomain: true), false);
        final local = tools(owner, photoThread);
        expect(local.contains(tool), true);
        await completed('sm_current', 3);
        await local.run(tool, const {}, true);
        expect(sent.single, {
          'op': 'rate',
          'score': stars,
          'order_id': 'sm_current',
        });
      },
    );
  }
  test('a score needs both a complete utterance and island photo context', () {
    for (final thread in <List<String>>[
      [],
      ['小鲸鱼：给你看看手机里的照片。'],
      ['小鲸鱼：我在鱼缸岛看了一部电影。'],
      [...photoThread, '用户：换个话题，评价这部电影吧。'],
      [...photoThread, '小鲸鱼：刚才的电影打几分呀？'],
    ]) {
      final owner = DshOwner.parse('4 星');
      expect(owner.direct(thread, false), false, reason: '$thread');
      expect(tools(owner, thread).contains(tool), false, reason: '$thread');
    }
    for (final words in ['4 星吗？', '“4 星”', '要等4分钟', '电影我给五星', '五颗星的酒店']) {
      final owner = DshOwner.parse(words);
      expect(owner.direct(photoThread, false), false, reason: words);
      expect(tools(owner, photoThread).contains(tool), false, reason: words);
    }
  });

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
