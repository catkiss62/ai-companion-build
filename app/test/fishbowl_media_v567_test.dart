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
  late List<Map> posts;
  late Map<String, dynamic> social, prefs, album;
  late DateTime now;
  late String outcome;
  late int cents, billed;
  late String nonce;
  late String balance;
  Future<void> Function()? whenReading, beforeAck;
  setUp(() async {
    now = DateTime.utc(2026, 12, 12, 10);
    posts = [];
    cents = 0;
    billed = 0;
    nonce = 'n';
    balance = '3.15';
    whenReading = null;
    beforeAck = null;
    prefs = {'paused': false, 'day_cap_cents': null};
    album = {'items': [], 'making': [], 'given_back': [], 'fish_id': 'me'};
    social = {
      '今天还能花': '2.45',
      '普通照': '0.25',
      '艺术照': '0.45',
      '点歌': '0.3',
      '画铺': [
        {'venue_id': 'v_x', 'fixed_total_yuan': '0.35'},
      ],
    };
    outcome = 'making';
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 6,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    store = IslandStore(open: () async => db);
    await store.save('me', {'id': 'me'}, now);
    await store.setEnabled('me', true);
    await store.autonomy('me', true);
    island = IslandService(
      client: IslandClient(
        open: () => MockClient((request) async {
          final path = request.url.pathSegments.last;
          Object body;
          if ({'photo', 'song', 'paint_social'}.contains(path)) {
            posts.add({
              'path': path,
              ...jsonDecode(utf8.decode(request.bodyBytes)) as Map,
            });
            if (beforeAck != null) await beforeAck!();
            if (outcome == 'lost') throw http.ClientException('offline');
            if (outcome == 'rate') {
              return http.Response('{"error":"TOWN_RATE_LIMITED"}', 429);
            }
            body = outcome == 'refused'
                ? {'ok': false, 'reason': '预算不足'}
                : {
                    'order_id': 'sm_${posts.length}',
                    'state': outcome,
                    'price_yuan': '0.25',
                  };
          } else {
            if (path == 'album' && whenReading != null) await whenReading!();
            body = switch (path) {
              'spending' => {
                'today': (billed / 100).toStringAsFixed(2),
                'currency': 'CNY',
              },
              'status' => {
                'fish_id': 'me',
                'outside_state': 'ready',
                'piggy_yuan': balance,
                'today_town_spend_yuan': (cents / 100).toStringAsFixed(2),
              },
              'settings' => {'settings': prefs},
              'album' => album,
              'social' => social,
              'bonds' => {
                'friends': [
                  {'fish_id': 'f_x', 'name': '蓝蓝'},
                ],
              },
              'look' => {'text': '普通照 ¥0.01 起'},
              _ => throw StateError(path),
            };
          }
          return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
        }),
      ),
      store: store,
      clock: () => now,
      readCredential: () async =>
          jsonEncode({'id': 'me', 'token': 'local', 'nonce': nonce}),
      writeCredential: (_) async {},
      eraseCredential: () async {},
    );
  });
  tearDown(() async => db.close());

  Future<String> order(
    String id, {
    String kind = 'photo',
    Map args = const {},
    String user = '现在在岛上拍张普通照',
    Map? packet,
  }) => island.requestIslandMedia(
    'n',
    kind,
    id,
    {'kind': kind, ...args},
    ownerRequest: user,
    packet: packet,
    cancelled: () async => false,
  );

  Future<String> song(String id, {Map? packet}) => order(
    id,
    kind: 'song',
    user: '去岛里点歌',
    args: {'title': '一首歌', 'to': 'f_x'},
    packet: packet,
  );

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
    final today = await IslandStore.spendLedger(db, 'me', '2026-12-12', 0);
    expect(today.base, 650000);
    now = now.add(const Duration(days: 1));
    await order('new');
    expect(posts, isEmpty);
    final tomorrow = await IslandStore.spendLedger(db, 'me', '2026-12-13', 0);
    expect(tomorrow.base, 250000);
  });
  test(
    'higher outside charges remain accounted for while an older order refunds',
    () async {
      billed = 20;
      await order('a');
      outcome = 'done';
      await order('b');
      billed = 0;
      album['given_back'] = [
        {'order_id': 'sm_1', 'kind': 'photo', 'state': 'refunded'},
      ];
      await order('c');
      await order('d');
      await order('e');
      expect(posts, hasLength(4));
      final ledger = await IslandStore.spendLedger(db, 'me', '2026-12-12', 0);
      expect(ledger.floor, 950000);
      expect(ledger.held, 0);
    },
  );
  test(
    'confirming B before A does not double-count A or keep it after refund',
    () async {
      await store.configure('me', 75, islandQuotas);
      await order('m1');
      outcome = 'done';
      await order('m2');
      billed = 25;
      cents = 25;
      await order('m3');
      expect(posts, hasLength(3));
      await order('blocked');
      expect(posts, hasLength(3));
      album['given_back'] = [
        {'order_id': 'sm_1', 'kind': 'photo', 'state': 'refunded'},
      ];
      billed = 50;
      cents = 50;
      await order('m4');
      expect(posts, hasLength(4));
      await order('blockedAgain');
      expect(posts, hasLength(4));
      expect(await store.heldMicros('me'), 0);
    },
  );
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

  test('only a pre-dispatch media lease can expire after a crash', () async {
    await pending('crashed', 'reserved');
    await order('m1');
    expect(posts, isEmpty);
    now = now.add(const Duration(minutes: 2));
    await order('m2');
    expect(posts, hasLength(1));
    expect(await store.heldMicros('me'), 250000);
    expect(await db.query('media_orders'), hasLength(1));
    await pending('maybeSent', 'sending');
    now = now.add(const Duration(days: 8));
    await order('m3', kind: 'art', user: '拍艺术照');
    expect(posts, hasLength(1));
    expect(await store.heldMicros('me'), 500000);
  });
  test(
    'budget changes release reserved media only, never uncertain charges',
    () async {
      await pending('notSent', 'reserved');
      await pending('maybeSent', 'unknown');
      await store.configure('me', 45, islandQuotas);
      expect(await store.heldMicros('me'), 250000);
      expect((await db.query('media_orders')).single['oid'], 'maybeSent');
      await store.setEnabled('me', false);
      expect(await store.heldMicros('me'), 250000);
    },
  );
  test(
    'media quote collected across Beijing midnight cannot dispatch',
    () async {
      now = DateTime.utc(2026, 12, 31, 15, 59, 59);
      whenReading = () async {
        now = now.add(const Duration(seconds: 2));
      };
      await order('midnight');
      expect(posts, isEmpty);
      expect(await store.heldMicros('me'), 0);
    },
  );
  test(
    'same command never sends twice, weekly slots count outstanding orders, refund releases both holds',
    () async {
      await store.configure('me', 100, {...islandQuotas, 'photo': 1});
      final result = await Future.wait([order('m1'), order('m1')]);
      expect(result.join(), contains('已接收'));
      expect(posts, hasLength(1));
      expect(posts.single['style'], 'plain');
      expect(posts.single['ref'], startsWith('med_'));
      expect(await store.heldMicros('me'), 250000);
      expect(await order('m2'), contains('没有剩余次数'));
      album['given_back'] = [
        {'order_id': 'sm_1', 'kind': 'photo', 'state': 'refunded'},
      ];
      expect(await order('m3'), contains('已接收'));
      expect(posts, hasLength(2));
      expect(await store.heldMicros('me'), 250000);
      expect(await order('m1'), contains('退款'));
      expect((await store.orderCounts('me', now)).single['n'], 1);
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
      await store.configure('me', 100, {...islandQuotas, 'photo': 2});
      expect(await order('m1'), contains('已接收'));
      expect(await order('m2'), contains('没有剩余次数'));
      expect(posts, hasLength(1));
    },
  );

  test(
    'manual and autonomous spend share the same atomic day allowance and server limits',
    () async {
      await store.configure('me', 40, islandQuotas);
      await Future.wait([order('m1'), order('turn:ot2', packet: {})]);
      expect(posts, hasLength(1));
      expect(await store.heldMicros('me'), 250000);
      expect(
        await store.stageTurn(
          'me',
          'gift',
          {},
          now.millisecondsSinceEpoch + 10000,
          now,
          reserveCents: 20,
          spentMicros: 0,
        ),
        isFalse,
      );
      await recordIslandMediaEvent(db, 'me', {
        'what': 'photo_done',
        'order_id': 'sm_1',
        'order': {'price_yuan': '0.25'},
      });
      expect(await store.heldMicros('me'), 0);
      expect(await order('m3'), contains('预算不足'));
      expect(posts, hasLength(1));
    },
  );

  test(
    'checking funds, social quota, pause and changed identity fail before side effects',
    () async {
      prefs['paused'] = true;
      await order('m1');
      prefs['paused'] = false;
      prefs['day_cap_cents'] = 50;
      cents = 30;
      await order('m2');
      cents = 0;
      social['今天还能花'] = '0.20';
      await order('m3');
      social['今天还能花'] = '1.00';
      album['fish_id'] = 'another_fish';
      await order('m4');
      expect(posts, isEmpty);
      expect(await store.heldMicros('me'), 0);
    },
  );

  test(
    'art, song and commissioned painting have separate caps, verified IDs and fields',
    () async {
      await store.configure('me', 200, {...islandQuotas, 'photo': 0});
      expect(await order('m0'), contains('已关闭'));
      expect(
        await order(
          'm1',
          kind: 'art',
          user: '拍艺术照',
          args: {
            'with': ['蓝蓝'],
            'scene': '湖边',
          },
        ),
        contains('已接收'),
      );
      expect(posts.single['with'], ['f_x']);
      expect(posts.single['style'], 'art');
      expect(posts.single['scene'], '湖边');
      await order(
        'm2',
        kind: 'song',
        user: '去岛里点歌',
        args: {'title': '一首歌', 'to': 'f_wrong'},
      );
      await order(
        'm3',
        kind: 'song',
        user: '去岛里点歌',
        args: {'title': '一首歌', 'to': 'f_x'},
      );
      expect(posts.last['path'], 'song');
      expect(posts.last['to'], 'f_x');
      await order(
        'm4',
        kind: 'paint',
        user: '去画铺请她画一张画',
        args: {'venue_id': 'v_wrong'},
      );
      await order(
        'm5',
        kind: 'paint',
        user: '去画铺请她画一张画',
        args: {'venue_id': 'v_x'},
      );
      expect(posts, hasLength(3));
      expect(posts.last['path'], 'paint_social');
      expect(posts.last['to'], 'owner');
      expect(await store.heldMicros('me'), 1800000);
    },
  );

  test(
    'no inferred, floor, fictional, hidden or unbounded price can spend autonomously',
    () async {
      social.remove('普通照');
      await order('m0', user: '普通照多少钱？');
      await order('m1', args: {'price_yuan': 0.02});
      await order('m2');
      prefs['day_cap_cents'] = 101;
      await order('m3');
      prefs['day_cap_cents'] = 50;
      await order('turn:ot1', packet: {});
      expect(posts, isEmpty);
      expect(await order('m4'), contains('已接收'));
      expect(await store.heldMicros('me'), 500000);
    },
  );

  test(
    'a real server social quote enables an autonomous photo when day_cap is unlimited',
    () async {
      social.remove('普通照');
      final packet = {
        'messages': [
          {
            'role': 'user',
            'content': jsonEncode({
              '社交': {
                '媒体': {},
                '拍照': {'普通照': '0.22'},
              },
            }),
          },
        ],
      };
      expect(await order('turn:ot3', packet: packet), contains('已接收'));
      expect(
        await store.heldMicros('me'),
        250000,
      ); // Higher actual charge wins.
    },
  );

  test(
    'order submitted before disconnect stays reserved until receipt, no duplicate on retry',
    () async {
      outcome = 'lost';
      expect(await order('m1'), contains('还没核实'));
      await order('m1');
      await order('m2');
      expect(posts, hasLength(1));
      expect(await store.heldMicros('me'), 250000);
      final event = {
        'ref': posts.single['ref'],
        'order_id': 'sm_1',
        'what': 'photo_done',
        'price_yuan': '0.25',
      };
      await recordIslandMediaEvent(db, 'me', {...event, 'fish_id': 'not_me'});
      expect(await store.heldMicros('me'), 250000);
      await recordIslandMediaEvent(db, 'me', event);
      expect(await store.heldMicros('me'), 0);
      expect(await order('m1'), contains('已经完成'));
      expect(posts, hasLength(1));
    },
  );

  test(
    'rejected order releases reservations without changing the original command',
    () async {
      outcome = 'refused';
      await order('m1');
      expect(await store.heldMicros('me'), 0);
      expect(await store.orderCounts('me', now), isEmpty);
      await order('m1');
      expect(posts, hasLength(1));
    },
  );

  test(
    'unpriced manual order reserves server remainder, never when another charge is pending',
    () async {
      social.remove('普通照');
      prefs['day_cap_cents'] = 90;
      cents = 10;
      billed = 45;
      album['making'] = [
        {'order_id': 'sm_7', 'kind': 'song', 'state': 'finding'},
      ];
      await order('m0');
      expect(posts, isEmpty);
      album.remove('making');
      await order('mNoQueue');
      expect(posts, isEmpty);
      album['making'] = [];
      await recordIslandMediaReceipt(db, 'me', {
        'action': 'song',
        'order_id': 'other_1',
        'spent_yuan': '0.35',
        'ok': true,
        'state': 'making',
      });
      await order('mOtherPending');
      expect(posts, isEmpty);
      await recordIslandMediaReceipt(db, 'me', {
        'action': 'song',
        'order_id': 'other_1',
        'state': 'refunded',
      });
      expect(
        await store.stageTurn(
          'me',
          'queuedgift',
          {},
          now.millisecondsSinceEpoch + 10000,
          now,
          reserveCents: 5,
          spentMicros: 450000,
        ),
        isTrue,
      );
      await order('m1');
      expect(posts, isEmpty);
      await store.settleHold('me', 'queuedgift', {
        'action': 'gift',
        'ok': false,
        'spent_yuan': '0.00',
      });
      await order('m2');
      expect(posts, hasLength(1));
      expect(await store.heldMicros('me'), 450000);
      await order('m3');
      expect(posts, hasLength(1));
    },
  );

  test(
    'individual billed total and available balance override optimistic status',
    () async {
      billed = 80;
      await order('m0');
      billed = 0;
      balance = '0.20';
      await order('m1');
      expect(posts, isEmpty);
      balance = '2.00';
      prefs['social_day_cents'] = 0;
      await order('m2');
      expect(posts, isEmpty);
      expect(await store.heldMicros('me'), 0);
    },
  );

  test(
    'switch or binding change during quote collection cancels order',
    () async {
      whenReading = () async {
        nonce = 'new';
      };
      await order('m1');
      expect(posts, isEmpty);
      nonce = 'n';
      whenReading = () async {
        await store.setEnabled('me', false);
      };
      await order('m2');
      expect(posts, isEmpty);
      expect(await store.heldMicros('me'), 0);
      await store.setEnabled('me', true);
      whenReading = null;
      await order('turn:ot7', packet: {});
      expect(posts, isEmpty);
    },
  );

  test(
    'rate refusal frees slot, authenticated receipt settles unknown submission',
    () async {
      outcome = 'rate';
      await order('m1');
      expect(await store.heldMicros('me'), 0);
      outcome = 'lost';
      await order('m2');
      expect(await store.heldMicros('me'), 250000);
      final receipt = {
        'action': 'photo',
        'order_id': 'sm_new',
        'ref': posts.last['ref'],
        'state': 'done',
        'ok': true,
        'spent_yuan': '0.25',
      };
      await recordIslandMediaReceipt(db, 'me', {
        ...receipt,
        'fish_id': 'other',
      });
      expect(await store.heldMicros('me'), 250000);
      await recordIslandMediaReceipt(db, 'me', receipt);
      expect(await store.heldMicros('me'), 0);
      expect(
        (await db.query(
          'island_decisions',
          where: 'key=?',
          whereArgs: [posts.last['ref']],
        )).single['state'],
        '已完成',
      );
      expect((await store.orderCounts('me', now)).single['n'], 1);
      await recordIslandMediaReceipt(db, 'me', {
        ...receipt,
        'state': 'refunded',
      });
      expect(await store.orderCounts('me', now), isEmpty);
    },
  );

  test(
    'a zero-charge rejection clears an accepted order, foreign refunds do not',
    () async {
      await store.configure('me', 100, {...islandQuotas, 'photo': 1});
      await order('m1');
      await recordIslandMediaReceipt(db, 'me', {
        'action': 'photo',
        'order_id': 'sm_1',
        'state': 'refunded',
        'paid_by': {'fish_id': 'other'},
      });
      expect(await store.heldMicros('me'), 250000);
      expect((await store.orderCounts('me', now)).single['n'], 1);
      await recordIslandMediaReceipt(db, 'me', {
        'action': 'photo',
        'order_id': 'sm_1',
        'state': 'refused',
        'ok': false,
        'spent_yuan': '0.00',
      });
      expect(await store.heldMicros('me'), 0);
      expect(await store.orderCounts('me', now), isEmpty);
    },
  );

  test('song deposit must fit all limits even with a cheaper quote', () async {
    outcome = 'finding';
    await store.configure('me', 50, islandQuotas);
    await song('local');
    await store.configure('me', 200, islandQuotas);
    prefs['day_cap_cents'] = 99;
    await song('server');
    prefs['day_cap_cents'] = null;
    balance = '0.99';
    await song('balance');
    balance = '1.00';
    social['今天还能花'] = '0.99';
    await song('turn:social', packet: {});
    social['今天还能花'] = '1.00';
    social.remove('点歌');
    await song('unpriced');
    prefs['day_cap_cents'] = 99;
    await song('unpriced-low-cap');
    prefs['day_cap_cents'] = 100;
    await song('turn:unpriced', packet: {});
    expect(posts, isEmpty);
    expect(await store.heldMicros('me'), 0);
    await song('manual-cap');
    expect(posts.single['path'], 'song');
    expect(await store.heldMicros('me'), 1000000);
  });

  test(
    'finding holds the full deposit until the actual song cost arrives',
    () async {
      outcome = 'finding';
      await store.configure('me', 200, islandQuotas);
      await song('song');
      expect(posts.single['path'], 'song');
      expect(await store.heldMicros('me'), 1000000);
      final receipt = {
        'order_id': 'sm_1',
        'action': 'song',
        'state': 'making',
        'ok': true,
        'spent_yuan': '0.30',
      };
      await recordIslandMediaReceipt(db, 'me', receipt);
      expect(await store.heldMicros('me'), 1000000);
      await recordIslandMediaReceipt(db, 'me', {
        ...receipt,
        'state': 'done',
        'spent_yuan': '0.46',
      });
      await recordIslandMediaReceipt(db, 'me', receipt);
      expect(await store.heldMicros('me'), 0);
      final ledger = await IslandStore.spendLedger(db, 'me', '2026-12-12', 0);
      expect(ledger.base, 460000);
      expect((await store.orderCounts('me', now)).single['state'], 'done');
    },
  );

  test(
    'higher quote wins and song refund remains terminal across Beijing weeks',
    () async {
      now = DateTime.utc(2026, 12, 13, 15, 59);
      outcome = 'finding';
      social['点歌'] = '1.20';
      await store.configure('me', 200, {...islandQuotas, 'song': 1});
      await song('song');
      expect(await store.heldMicros('me'), 1200000);
      now = now.add(const Duration(minutes: 1));
      expect(islandWeek(now), '2026-12-14');
      expect((await store.orderCounts('me', now)).single['week'], '2026-12-07');
      await song('still-pending');
      expect(posts, hasLength(1));
      final item = {
        'order_id': 'sm_1',
        'kind': 'song',
        'state': 'done',
        'price_yuan': '0.50',
        'paid_by': {'fish_id': 'me'},
      };
      await merge({
        'items': [item],
      });
      expect(await store.orderCounts('me', now), isEmpty);
      expect(
        (await store.orderCounts(
          'me',
          now.subtract(const Duration(days: 1)),
        )).single['state'],
        'done',
      );
      await merge({
        'given_back': [
          {'order_id': 'sm_1', 'kind': 'song', 'state': 'refunded'},
        ],
      });
      await merge({
        'items': [item],
      });
      final old = await IslandStore.spendLedger(db, 'me', '2026-12-13', 0);
      expect(old.base, 0);
      expect(await song('song'), contains('退款'));
      await song('next-week');
      expect(posts, hasLength(2));
    },
  );

  test(
    'later payer price settles an unpriced completion exactly once',
    () async {
      await store.configure('me', 100, islandQuotas);
      social.remove('普通照');
      prefs['day_cap_cents'] = 100;
      await order('one');
      await recordIslandMediaEvent(db, 'me', {
        'what': 'photo_done',
        'order_id': 'sm_1',
      });
      expect(await order('one'), contains('已经完成'));
      final photo = {
        'order_id': 'sm_1',
        'kind': 'photo',
        'state': 'done',
        'style': 'plain',
        'price_yuan': '0.25',
        'paid_by': {'fish_id': 'me'},
      };
      for (final invalid in [
        {
          '_staleRead': true,
          'items': [photo],
        },
        {
          'fish_id': 'other',
          'items': [photo],
        },
        {
          'items': [
            {...photo, 'currency': 'WHALE'},
          ],
        },
        {
          'items': [
            {...photo, 'ref': 'med_unrelated'},
          ],
        },
        {
          'items': [
            {
              ...photo,
              'paid_by': {'fish_id': 'other'},
            },
          ],
        },
        {
          'items': [
            {...photo, 'paid_by': null},
          ],
        },
        {
          'items': [
            {...photo, 'price_yuan': '0.00'},
          ],
        },
        {
          'items': [
            {...photo, 'state': 'making'},
          ],
        },
      ]) {
        await merge(invalid);
        expect(await store.heldMicros('me'), 1000000);
      }
      await merge({
        'items': [photo, photo],
      });
      await merge({
        'items': [
          {...photo, 'price_yuan': '0.01'},
        ],
      });
      await recordIslandMediaReceipt(db, 'me', {
        'order_id': 'sm_1',
        'action': 'photo',
        'state': 'refused',
        'ok': false,
        'spent_yuan': '0.00',
      });
      final ledger = await IslandStore.spendLedger(
        db,
        'me',
        '2026-12-12',
        250000,
      );
      expect(ledger.base, 250000);
      expect(ledger.floor, 250000);
      expect(ledger.held, 0);
      expect((await store.orderCounts('me', now)).single['n'], 1);
      expect(posts, hasLength(1));
    },
  );

  for (final via in ['receipt', 'album']) {
    test(
      'older $via cannot recreate a slot after zero-charge rejection',
      () async {
        await store.configure('me', 100, {...islandQuotas, 'photo': 1});
        await order('one');
        final receipt = {
          'action': 'photo',
          'order_id': 'sm_1',
          'style': 'plain',
          'fish_id': 'me',
          if (via == 'receipt') 'ref': posts.single['ref'],
        };
        await recordIslandMediaReceipt(db, 'me', {
          ...receipt,
          'receipt_id': 12,
          'ts': 1797069562,
          'state': 'refused',
          'ok': false,
          'spent_yuan': '0.00',
        });
        expect(await store.orderCounts('me', now), isEmpty);
        if (via == 'receipt') {
          await recordIslandMediaReceipt(db, 'me', {
            ...receipt,
            'receipt_id': 11,
            'ts': 1797069560,
            'state': 'making',
            'ok': true,
            'spent_yuan': '0.25',
          });
        } else {
          await merge({
            'making': [
              {
                ...receipt,
                'kind': 'photo',
                'state': 'making',
                'paid_by': {'fish_id': 'me'},
              },
            ],
          });
        }
        expect(await store.orderCounts('me', now), isEmpty);
        expect(await store.heldMicros('me'), 0);
        expect(await order('one'), contains('没有接受'));
        await order('next');
        expect(posts, hasLength(2));
      },
    );
  }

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

  for (final reply in ['making', 'lost']) {
    test(
      'an early completion beats a late $reply response and keeps its own price',
      () async {
        outcome = reply;
        beforeAck = () async {
          await recordIslandMediaEvent(db, 'me', {
            'what': 'photo_done',
            'ref': posts.single['ref'],
            if (reply == 'lost') 'order_id': 'sm_1',
          });
        };
        expect(await order('race'), contains('已经完成'));
        expect((await store.decisions('me')).single['state'], '已完成');
        final request = (await db.query('island_media_requests')).single;
        expect(request['phase'], 'done');
        expect(request['oid'], 'sm_1');
        expect(await store.heldMicros('me'), 250000);
        final row = {
          'order_id': 'sm_1',
          'kind': 'photo',
          'style': 'plain',
          'state': 'done',
          'paid_by': {'fish_id': 'me'},
          'price_yuan': '0.19',
        };
        await recordIslandMediaEvent(db, 'me', {
          'what': 'song_refunded',
          'order_id': 'sm_1',
        });
        await recordIslandMediaReceipt(db, 'me', {
          'action': 'song',
          'order_id': 'sm_1',
          'state': 'done',
          'ok': true,
          'spent_yuan': '0.01',
        });
        await merge({
          'items': [
            {...row, 'style': 'art'},
          ],
        });
        expect(await store.heldMicros('me'), 250000);
        await merge({
          'items': [row],
        });
        final ledger = await IslandStore.spendLedger(db, 'me', '2026-12-12', 0);
        expect(ledger.base, 190000);
        expect(ledger.held, 0);
        expect(posts, hasLength(1));
      },
    );
  }

  test('non-yuan prices cannot be counted as CNY quotes', () async {
    social['unit'] = '鲸币';
    await order('m1');
    social.remove('unit');
    social.remove('普通照');
    social['media_prices'] = {'currency': 'WHALE', '普通照': '0.25'};
    await order('m2');
    expect(posts, isEmpty);
  });

  test(
    'past work, negation and requests for quotes never initiate orders',
    () async {
      for (final user in [
        '不要在岛上拍照',
        '你在岛上拍的照片发给我看看',
        '岛上拍照多少钱',
        '岛上之前拍过吗',
        '我想看看你上次的照片',
        '鱼缸岛，你拍照了吗？',
        '鱼缸岛，拍照的功能坏了吗？',
        '鱼缸岛，先设计一下拍照场景，等我确认。',
        '鱼缸岛，一小时后去拍张普通照。',
        '你在鱼缸岛可以拍照吗？',
        '鱼缸岛，别拍照片。',
        '鱼缸岛，拍照了吗',
        '鱼缸岛，先别拍张普通照',
        '鱼缸岛，等我确认后再拍张普通照吧',
      ]) {
        await order(user, user: user);
      }
      await order(
        'songQuestion',
        kind: 'song',
        user: '鱼缸岛，点歌了吗？',
        args: {'title': '一首歌', 'to': 'f_x'},
      );
      expect(posts, isEmpty);
      expect(await db.query('island_media_requests'), isEmpty);
      await order('photoAndShow', user: '在岛上拍张照片发给我看看');
      await order('explicit', user: '鱼缸岛，去拍照，拍一张普通照吧。');
      expect(posts, hasLength(2));
    },
  );
}
