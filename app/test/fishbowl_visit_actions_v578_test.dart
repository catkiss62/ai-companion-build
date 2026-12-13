import 'package:ai_companion_localfirst/core/fishbowl/island_coin_ledger.dart';
import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_turn_policy.dart';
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
  final now = DateTime.utc(2026, 12, 13, 7);
  late IslandService service;
  late String binding;
  late Database db;
  const me = 'f_synthetic';
  const peer = {'fish_id': 'f_02', 'name': '海星'};
  const dm = {'to': 'f_02', 'text': '看见彩色玻璃了吗？'};
  const scene = {
    '社交': {
      '朋友那边': [
        peer,
        {'fish_id': 'f_03', 'name': '晚风'},
      ],
      '存钱罐': '挺鼓的',
    },
    '小手机': {
      '新消息': [
        {'from': peer},
      ],
    },
  };
  const speech = {'say': '那边的树开花啦。'};
  final submitted = <Map>[];
  final routes = <String>[];
  late Map<String, dynamic> draft;
  late String kind;
  var turnId = 'ot_01';
  var socialCents = 300;
  late String failure;
  late int calls;
  late Map ack;
  Future<void> poll(String type, Map<String, dynamic> choice) async {
    kind = type;
    draft = choice;
    await service.pollOnce(awake: () async => true, suggestion: () async => '');
  }

  http.Response json(Object data, [int code = 200]) =>
      http.Response.bytes(utf8.encode(jsonEncode(data)), code);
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
    String? credential;
    failure = '';
    turnId = 'ot_01';
    socialCents = 300;
    calls = 0;
    submitted.clear();
    routes.clear();
    ack = {'ok': true};
    service = IslandService(
      store: IslandStore(open: () async => db),
      clock: () => now,
      readCredential: () async => credential,
      writeCredential: (s) async {
        credential = s;
      },
      eraseCredential: () async {
        credential = null;
      },
      decide:
          ({
            required lane,
            required messages,
            required cancelled,
            window,
            fixedHigh = false,
          }) async {
            calls++;
            return draft;
          },
      client: IslandClient(
        open: () => MockClient((req) async {
          final path = req.url.pathSegments.last;
          routes.add(path);
          if (path == turnId) {
            submitted.add(jsonDecode(utf8.decode(req.bodyBytes))['answer']);
            if (failure.isNotEmpty && submitted.length == 1) {
              if (failure == 'lost') {
                throw http.ClientException('lost response');
              }
              return json({
                'error': 'TOWN_RESTARTING',
                'retry_after': failure == 'late' ? 120 : 1,
              }, 503);
            }
            return json(ack);
          }
          return json(switch (path) {
            'status' => {
              'fish_id': me,
              'town_name': '雨点',
              'outside_state': 'in_town',
              'isle': {'here': true, 'open': true},
              'piggy_known': true,
              'piggy_yuan': '4.00',
              'today_town_spend_yuan': '0',
            },
            'settings' => {
              'settings': {
                'paused': false,
                'social_day_cents_effective': socialCents,
              },
            },
            'static' => {
              'version': 'abc123',
              'blocks': {'rules': '当前岛规', 'verbs': '逛店'},
            },
            'turns' => {
              'turns': [
                {
                  'turn_id': turnId,
                  'kind': kind,
                  'deadline': now.millisecondsSinceEpoch / 1000 + 25,
                  'packet': {
                    'fish_id': me,
                    'as': '雨点',
                    'ref': 'v_example',
                    if (kind == 'agency') 'isle': {'within_s': 120},
                    if (kind == 'visit')
                      'offers': [
                        {'kind': 'invite', 'game': 'mj', 'seat_fee': 1},
                        for (final k in ['meal', 'photo', 'paint', 'song'])
                          {'kind': k, 'enabled': true, 'price_yuan': '0.02'},
                      ],
                    'messages': [
                      {'role': 'system', 'content': '按照当前座位作答。'},
                      {
                        'role': 'user',
                        'content': kind == 'visit'
                            ? '【材料】${jsonEncode({
                                '能花的': {
                                  for (final k in ['meal', 'photo', 'paint', 'song']) k: {'enabled': true, 'price_yuan': '0.02'},
                                  '请客': {
                                    'cafe': {'拿铁': '0.02'},
                                  },
                                },
                              })}'
                            : '【情况】${jsonEncode(scene)}',
                      },
                    ],
                    'reply': {
                      'format': 'json',
                      'max_chars': 1200,
                      if (kind == 'visit') 'hint': '{"say":"这句话","act":null}',
                    },
                  },
                },
              ],
            },
            'look' => {
              'ok': true,
              'fish_id': me,
              'text': '鲸币 200（一个主人的鱼共用）\n饭票 ¥4.00；兑换所现在买一枚鲸币 ¥0.0100\n我的：',
            },
            'spending' => {
              'fish_id': me,
              'currency': 'CNY',
              'today': '0.00',
              'items': [],
            },
            'receipts' => {'fish_id': me, 'receipts': []},
            'album' => {
              'fish_id': me,
              'items': [],
              'making': [],
              'given_back': [],
            },
            'social' => {
              'fish_id': me,
              '今天还能花': '3.00',
              '普通照': '0.25',
              '艺术照': '0.35',
              '点歌': '0.30',
            },
            'bonds' => {
              'friends': [peer],
            },
            'residents' => {'ok': true, 'residents': []},
            'phone' => {'meets': []},
            _ => throw StateError(path),
          });
        }),
      ),
    );
    await service.bind('fbo_fixture');
    binding = (await service.current())!['binding'];
    await service.enable(binding, true);
    await service.setAutonomous(binding, true);
    await IslandStore(open: () async => db).configure(me, 300, islandQuotas);
    await IslandCoinLedger.sync(db, me, now, {
      'coinBalance': '123.5',
      'coinRate': '0.01',
    });
    routes.clear();
  });

  Future<void> configure({
    int cents = 300,
    String category = 'photo',
    int quota = 1,
  }) async {
    await IslandStore(
      open: () async => db,
    ).configure(me, cents, {...islandQuotas, category: quota});
  }

  for (final (act, category) in <(Map<String, Object>, String?)>[
    ({'kind': 'meal', 'item': '鱼面'}, null),
    ({'kind': 'invite', 'game': 'mj', 'treat': true}, null),
    ({'kind': 'invite', 'game': 'mj', 'treat': false}, null),
    ({'kind': 'photo'}, 'photo'),
    ({'kind': 'photo', 'pay': 'me'}, 'photo'),
    ({'kind': 'photo', 'style': 'art'}, 'art'),
    ({'kind': 'song', 'title': '晴天', 'words': '生日快乐'}, 'song'),
    ({'kind': 'paint', 'venue_id': 'v_1', 'wish': '湖边'}, 'paint'),
  ]) {
    test('visit charges once and keeps the independent line: $act', () async {
      final proposed = {...speech, 'act': act};
      await poll('visit', proposed);
      expect(submitted, [proposed]);
      expect(routes.where(['photo', 'song', 'paint_social'].contains), isEmpty);
      expect(await db.query('island_coin_orders'), hasLength(1));
      final orders = await db.query('media_orders');
      if (category == null) {
        expect(orders, isEmpty);
      } else {
        expect(orders.single['category'], category);
      }
      await poll('visit', proposed);
      expect(submitted, hasLength(1));
      expect(calls, 1);
    });
  }
  for (final type in ['trip', 'party']) {
    test(
      'embedded group photo uses one shared slot and keeps other replies',
      () async {
        await configure();
        final Map<String, dynamic> command = {
          'action': 'none',
          type: type == 'party'
              ? {
                  'guests': ['f_02', 'f_03'],
                  'title': '湖边相遇',
                  'kind': '小聚会',
                  'venue': 'cafe',
                  'photo': 'plain',
                }
              : {'place': 'pier', 'with': 'f_02', 'photo': 'plain'},
          'phone': [dm],
        };
        await poll('agency', command);
        expect(submitted.single, command);
        final debit = (await db.query('island_coin_orders')).single;
        expect(debit['yuan'], type == 'party' ? 270000 : 290000);
        expect((await db.query('media_orders')).single['category'], 'photo');
        turnId = 'ot_02';
        await poll('agency', command);
        expect(submitted.last['phone'], [dm]);
        expect(submitted.last.containsKey(type), isFalse);
        expect(await db.query('media_orders'), hasLength(1));
        expect(await db.query('island_coin_orders'), hasLength(1));
      },
    );
  }
  test(
    'jingyu new photo shares the photo budget; an ordinary post does not',
    () async {
      await configure();
      const post = {'do': 'post', 'text': '岛上好热闹。', 'photo': 'new'};
      await poll('jingyu', {
        'jy': [post],
      });
      expect(submitted.single['jy'], [post]);
      expect((await db.query('media_orders')).single['category'], 'photo');
      expect((await db.query('island_coin_orders')).single['yuan'], 250000);
      turnId = 'ot_02';
      const extra = {'do': 'post', 'text': '落日很好看。'};
      await poll('jingyu', {
        'jy': [post, extra],
      });
      expect(submitted.last['jy'], [extra]);
      expect(await db.query('media_orders'), hasLength(1));
    },
  );
  for (final reason in ['week', 'day', 'paused', 'song deposit']) {
    test('cannot bypass $reason by using a visit attachment', () async {
      if (reason == 'week') await configure(quota: 0);
      if (reason == 'day') await configure(cents: 10);
      if (reason == 'paused') socialCents = 0;
      if (reason == 'song deposit') await configure(cents: 50);
      await poll('visit', {
        ...speech,
        'act': reason == 'song deposit'
            ? {'kind': 'song', 'title': '晴天'}
            : {'kind': 'photo'},
      });
      expect(submitted.single, speech);
      expect(await db.query('media_orders'), isEmpty);
      expect(await db.query('island_coin_orders'), isEmpty);
    });
  }
  test(
    'order identity, terminal refund and redelivery are reconciled without double-counting',
    () async {
      const act = {'kind': 'photo'};
      await configure();
      await poll('visit', {...speech, 'act': act});
      const row = {
        'kind': 'photo',
        'fish_id': me,
        'state': 'done',
        'order_id': 'photo_1',
        'turn_id': 'ot_01',
        'style': 'plain',
        'paid_by': {'fish_id': me},
        'price_yuan': '0.25',
      };
      await settleIslandMedia(db, me, {
        'fish_id': me,
        'items': [row],
      });
      await settleIslandMedia(db, me, {
        'fish_id': me,
        'items': [row],
      });
      final order = (await db.query('media_orders')).single;
      expect(order['oid'], 'photo_1');
      expect(order['state'], 'done');
      await recordIslandMediaEvent(db, me, {...row, 'what': 'photo_refunded'});
      await recordIslandMediaEvent(db, me, {...row, 'what': 'photo_done'});
      expect((await db.query('media_orders')).single['state'], 'refunded');
    },
  );
  test('an uncertain response cannot create a repeat generation', () async {
    failure = 'lost';
    const draft = {
      ...speech,
      'act': {'kind': 'photo'},
    };
    try {
      await poll('visit', draft);
    } on IslandError catch (_) {}
    await poll('visit', draft);
    expect(submitted, hasLength(1));
    expect(await db.query('media_orders'), hasLength(1));
  });
  test(
    'a delayed photo may use the exact turn but not an unrelated order id',
    () async {
      await configure();
      ack = {'ok': true, 'order_id': 'outer_order', 'state': 'done'};
      await poll('visit', {
        ...speech,
        'act': {'kind': 'photo'},
      });
      expect((await db.query('island_media_requests')).single['oid'], isNull);
      const receipt = {
        'turn_id': 'ot_01',
        'action': 'visit',
        'ok': true,
        'photo': {'order_id': 'nested_1', 'state': 'done', 'style': 'plain'},
      };
      await recordIslandMediaReceipt(db, me, {
        ...receipt,
        'fish_id': 'f_other',
      });
      expect((await db.query('island_media_requests')).single['oid'], isNull);
      await recordIslandMediaReceipt(db, me, receipt);
      await recordIslandMediaReceipt(db, me, receipt);
      expect((await db.query('media_orders')).single['oid'], 'nested_1');
      expect((await db.query('media_orders')).single['state'], 'done');
    },
  );
  test('an explicit refusal without charge releases the weekly slot', () async {
    await configure();
    ack = {'ok': false, 'spent_yuan': '0', 'state': 'refused'};
    await poll('visit', {
      ...speech,
      'act': {'kind': 'photo'},
    });
    expect(submitted.single, contains('act'));
    expect(await db.query('media_orders'), isEmpty);
  });
  test(
    'a per-seat fee with an explicit unit counts both seats for a treat',
    () {
      final turn = {
        'kind': 'visit',
        'packet': {
          'offers': [
            {'kind': 'invite', 'game': 'mj', 'seat_fee': 3, 'unit': '鲸币'},
          ],
        },
      };
      final charge = IslandTurnPolicy.spendIntent(turn, {
        'act': {'kind': 'invite', 'game': 'mj', 'treat': true},
      });
      expect(charge?['coin'], '6');
    },
  );
  test('a visit cannot divert orders or set a price supplied by the model', () {
    final turn = {
      'kind': 'visit',
      'packet': {
        'messages': [
          {'role': 'user', 'content': '【材料】{"能花的":{"拍照":true}}'},
        ],
      },
    };
    for (final act in [
      {'kind': 'photo', 'pay': 'other'},
      {'kind': 'song', 'title': '晴天', 'to': 'f_03'},
      {'kind': 'paint', 'venue_id': 'v_1', 'fee': 0},
      {'kind': 'photo', 'price': 0},
      {'kind': 'invite', 'game': 'mj', 'treat': 'true'},
      {'kind': 'meal', 'bank': 100},
    ]) {
      expect(
        IslandTurnPolicy.bounded(turn, {
          ...speech,
          'act': act,
        }, allowOrdinarySpend: true),
        speech,
      );
    }
  });
}
