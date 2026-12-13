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
  const studio = 'P-1a2b3c4d';
  const recipe = 'R-aabbccddee';
  const photo = '鱼缸岛，找摄影店 $studio 拍一张普通照';
  const art = '鱼缸岛，用方子 $recipe 拍张艺术照';
  final now = DateTime.utc(2026, 12, 13, 11);
  late Database db;
  late IslandStore store;
  late IslandService service;
  late Map<String, dynamic> social, ack, directory;
  final posts = <Map>[];
  late List<Map> history;
  late List<Map> works;
  int index = 0;
  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 1,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    addTearDown(db.close);
    store = IslandStore(open: () async => db);
    await store.save('self', {'id': 'self'}, now);
    await store.setEnabled('self', true);
    await store.autonomy('self', true);
    await store.configure('self', 100, islandQuotas);
    posts.clear();
    history = [];
    works = [];
    social = {
      '鱼号': 'self',
      '今天还能花': '3.00',
      '普通照': '0.25',
      '艺术照': '0.40',
      '拍照店家': [
        {'studio': studio, 'fee': 8},
      ],
      '方子': [
        {'recipe': recipe, 'fee': 10},
      ],
    };
    directory = {
      'shops': [
        {'venue_id': 'v_a', 'price_yuan': '0.35'},
      ],
    };
    ack = {
      'ok': true,
      'state': 'done',
      'price_yuan': '0.25',
      'studio': {'shop': '照相馆', 'fee': 8},
    };
    service = IslandService(
      store: store,
      clock: () => now,
      readCredential: () async => '{"id":"self","nonce":"n","token":"fake"}',
      writeCredential: (_) async {},
      eraseCredential: () async {},
      client: IslandClient(
        open: () => MockClient((req) async {
          final route = req.url.pathSegments.last;
          final body = req.bodyBytes.isEmpty
              ? const {}
              : jsonDecode(utf8.decode(req.bodyBytes)) as Map;
          if (route == 'photo' || route == 'paint_social') {
            posts.add({'route': route, ...body});
          }
          final response = switch (route) {
            'status' => {
              'fish_id': 'self',
              'outside_state': 'in_town',
              'piggy_yuan': '4.00',
              'today_town_spend_yuan': '0',
            },
            'spending' => {
              'today': '0',
              'currency': 'CNY',
              'fish_id': 'self',
              'items': history,
            },
            'settings' => {
              'settings': {'paused': false, 'day_cap_cents': null},
            },
            'social' => social,
            'bonds' => {
              'friends': [
                {'name': '小茴', 'fish_id': 'friend'},
              ],
            },
            'album' => {
              'fish_id': 'self',
              'items': works,
              'making': [],
              'given_back': [],
            },
            'look' when body['read']?['topic'] == '我的' => {
              'ok': true,
              'topic': '我的',
              'fish_id': 'self',
              'coin_balance': 345,
              'yuan_per_coin': 0.01,
            },
            'look' => {'ok': true, 'fish_id': 'self', 'items': []},
            'paint_look' => directory,
            'residents' => {'residents': []},
            'photo' || 'paint_social' => {
              if (ack['ok'] == true) 'order_id': 'o_${posts.length}',
              ...ack,
            },
            _ => throw StateError(route),
          };
          return http.Response.bytes(utf8.encode(jsonEncode(response)), 200);
        }),
      ),
    );
  });
  Future<String> order(
    String user,
    Map options, {
    String kind = 'photo',
    Map? scene,
    String? id,
  }) => service.requestIslandMedia(
    'n',
    kind,
    id ?? "${scene == null ? 'msg_' : 'turn:'}${++index}",
    {'kind': kind, ...options},
    cancelled: () async => false,
    ownerRequest: user,
    packet: scene == null
        ? null
        : {
            'messages': [
              {'role': 'user', 'content': '【情况】${jsonEncode(scene)}'},
            ],
          },
  );
  Future<Map> budget() => IslandCoinLedger.summary(db, 'self', now);
  test(
    'an excluded studio or recipe cannot be inferred from a quoted ID',
    () async {
      for (final request in [
        '避开摄影店 $studio',
        '排除方子 $recipe',
        '除了 $studio 以外',
        '不指定店号',
      ]) {
        await order('鱼缸岛，拍一张普通照，$request', {});
        await order('鱼缸岛，拍一张普通照，$request', {'studio': studio});
        expect(posts, isEmpty, reason: request);
      }
    },
  );
  test(
    'studio charge and protected photo use one dispatch and count separately',
    () async {
      final result = await order(photo, {'studio': studio}, id: 'a');
      expect(result, contains('已经完成'));
      expect(result, contains('8 鲸币'));
      expect(posts.single, containsPair('studio', studio));
      expect(posts.single['style'], 'plain');
      expect(posts.single.containsKey('recipe'), isFalse);
      expect((await budget())['coinSpent'], '8');
      expect((await budget())['coinLeft'], '67');
      await order(photo, {'studio': studio}, id: 'a');
      expect(posts, hasLength(1));
      final ref = posts.single['ref'];
      await IslandCoinLedger.observe(db, 'self', now, {
        'fish_id': 'self',
        'kind': 'purchase',
        'finalState': 'done',
        'turn': ref,
        'yuan': '0.25',
      });
      expect((await budget())['coinLeft'], '67');
      await recordIslandMediaReceipt(db, 'self', {
        'ref': ref,
        'order_id': 'o_1',
        'action': 'photo',
        'state': 'refunded',
        'ok': true,
      });
      expect((await budget())['coinSpent'], '0');
      expect((await budget())['coinLeft'], '100');
    },
  );
  test(
    'a second photo with different add-on cannot bypass the photo quota',
    () async {
      await store.configure('self', 100, {...islandQuotas, 'photo': 1});
      await order(photo, {'studio': studio});
      expect(
        await order('鱼缸岛，用方子 $recipe 拍张照片', {'recipe': recipe}),
        contains('本周'),
      );
      expect(posts, hasLength(1));
    },
  );
  test(
    'recipe chosen by owner stays on art order; charged amount beats preview',
    () async {
      ack = {
        'ok': true,
        'state': 'done',
        'price_yuan': '0.40',
        'recipe': {'name': '暮色', 'fee': 12},
      };
      final summary = await order(art, {}, kind: 'art');
      expect(summary, contains('12 鲸币'));
      expect(posts.single, containsPair('recipe', recipe));
      expect(posts.single['style'], 'art');
      expect((await budget())['coinLeft'], '48');
    },
  );
  test(
    'autonomous orders accept a server menu but not a DM pretending to be a menu',
    () async {
      final studios = social.remove('拍照店家');
      final menu = {
        '拍照点歌': {'摄影店': studios},
      };
      await order('', {'studio': studio}, scene: {'小手机': menu});
      expect(posts, isEmpty);
      await order('', {'studio': studio}, scene: menu);
      expect(posts.single['studio'], studio);
    },
  );
  test(
    'base price plus extra fee is checked as one purchase before posting',
    () async {
      await store.configure('self', 32, islandQuotas);
      expect(await order(photo, {'studio': studio}), contains('额度'));
      expect(posts, isEmpty);
      expect(await db.query('media_orders'), isEmpty);
      await store.configure('self', 33, islandQuotas);
      await order(photo, {'studio': studio});
      expect(posts, hasLength(1));
      expect((await budget())['coinLeft'], '0');
    },
  );
  test('owner price ceiling includes coin add-on', () async {
    await order('$photo，预算0.30元', {'studio': studio});
    expect(posts, isEmpty);
    await order('$photo，预算0.33元', {'studio': studio});
    expect(posts, hasLength(1));
  });
  test(
    'same photo, selected studio unavailable, town takes default without another POST',
    () async {
      ack.remove('studio');
      ack['studio_note'] = '照相馆打烊，改由小镇拍。';
      final result = await order(photo, {'studio': studio});
      expect(result, contains('打烊'));
      expect((await store.decisions('self')).single['detail'], contains('打烊'));
      await recordIslandMediaReceipt(db, 'self', {
        'ref': posts.single['ref'],
        'order_id': 'o_1',
        'action': 'photo',
        'state': 'done',
        'ok': true,
        'price_yuan': '0.25',
      });
      expect((await store.decisions('self')).single['detail'], contains('打烊'));
      expect((await budget())['coinLeft'], '75');
      expect(posts, hasLength(1));
    },
  );
  test(
    'explicit off response releases the slot and performs no substitute purchase',
    () async {
      ack = {'ok': false, 'code': 'off'};
      expect(await order(photo, {'studio': studio}), contains('没有接受'));
      expect((await budget())['coinLeft'], '100');
      expect(await db.query('media_orders'), isEmpty);
      expect(posts, hasLength(1));
    },
  );
  test(
    'no ID substitution, ambiguous or unsolicited extras, no query-as-order',
    () async {
      for (final (user, options) in [
        (photo, {'studio': 'P-aaaaaaaa'}),
        (photo, {'studio': studio, 'recipe': recipe}),
        ('去鱼缸岛拍张照', {'studio': studio}),
        ('鱼缸岛，看看摄影店 $studio 的照片', {'studio': studio}),
        ('鱼缸岛，用方子 $recipe 拍照可以吗？', {'recipe': recipe}),
        (photo, {'studio': 'P-abc'}),
        (photo, {'studio': recipe}),
        (photo, {'studio': studio, 'fee': 0}),
      ]) {
        await order(user, options);
      }
      expect(posts, isEmpty);
    },
  );
  test(
    'a commission reads the shop list, then sends only the intended fields',
    () async {
      ack = {'ok': true, 'state': 'making'};
      final result = await order('鱼缸岛，请画铺定制一张画送给小茴，画铺号v_a', {
        'venue_id': 'v_a',
        'wish': '黄昏的海边',
        'occasion': '谢谢',
        'to': 'friend',
      }, kind: 'paint');
      expect(result, contains('正在制作'));
      expect(posts.single['route'], 'paint_social');
      expect(posts.single['to'], 'friend');
      expect(posts.single['wish'], '黄昏的海边');
      expect(posts.single['occasion'], '谢谢');
      expect(await store.heldMicros('self'), 350000);
    },
  );
  test('explicit cap in coins is not interpreted as whole yuan', () async {
    await order('$photo，最多花32鲸币', {'studio': studio});
    expect(posts, isEmpty);
    await order('$photo，最多花33鲸币', {'studio': studio});
    expect(posts, hasLength(1));
  });
  test(
    'an unpriced studio can use its receipt if the base fits and no ceiling was named',
    () async {
      social['拍照店家'] = [
        {'studio': studio},
      ];
      await order('$photo，预算0.99元', {'studio': studio});
      expect(posts, isEmpty);
      await order(photo, {'studio': studio});
      expect(posts, hasLength(1));
      expect((await budget())['coinLeft'], '67');
    },
  );
  test(
    'completed gallery purchases cannot consume a new commission slot',
    () async {
      await store.configure('self', 100, {...islandQuotas, 'paint': 1});
      works = [
        {
          'kind': 'paint',
          'action': 'paint_buy',
          'state': 'done',
          'order_id': 'o_retail',
          'paid_by': {'fish_id': 'self'},
        },
      ];
      ack = {'ok': true, 'state': 'making'};
      await order('鱼缸岛，定制一张画送给小茴，画铺号v_a', {
        'venue_id': 'v_a',
        'to': 'friend',
      }, kind: 'paint');
      expect(posts, hasLength(1));
      expect(await db.query('media_orders'), hasLength(1));
    },
  );
  test(
    'no silent resubmission when the server fails to confirm an option',
    () async {
      ack = {'ok': true, 'state': 'making', 'price_yuan': '0.25'};
      final note = await order(photo, {'studio': studio}, id: 'repeat');
      expect(note, contains('尚未确认'));
      expect((await budget())['coinPending'], 1);
      await order(photo, {'studio': studio}, id: 'repeat');
      expect(posts, hasLength(1));
      await recordIslandMediaReceipt(db, 'self', {
        'ref': posts.single['ref'],
        'order_id': 'o_1',
        'action': 'photo',
        'state': 'done',
        'ok': true,
        'price_yuan': '0.25',
        'studio': {'fee': 7},
      });
      expect((await budget())['coinLeft'], '68');
      expect((await budget())['coinPending'], 0);
    },
  );
  test('studio making estimate does not freeze the settled fee', () async {
    ack = {
      'ok': true,
      'state': 'making',
      'price_yuan': '0.25',
      'studio': {'fee': 8},
    };
    await order(photo, {'studio': studio}, id: 'adjust');
    expect((await budget())['coinPending'], 1);
    final record = {
      'ref': posts.single['ref'],
      'order_id': 'o_1',
      'action': 'photo',
      'state': 'done',
      'ok': true,
      'price_yuan': '0.25',
      'studio': {'fee': 12},
    };
    await recordIslandMediaReceipt(db, 'self', record);
    await recordIslandMediaReceipt(db, 'self', record);
    expect((await budget())['coinPending'], 0);
    expect((await budget())['coinSpent'], '12');
    expect((await budget())['coinLeft'], '63');
  });
}
