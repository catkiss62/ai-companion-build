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
  late IslandService service;
  late String binding;
  late Database db;
  const me = 'f_synthetic';
  const peer = {'fish_id': 'f_02', 'name': '海星'};
  const dm = {'to': 'f_02', 'text': '看见彩色玻璃了吗？'};
  const scene = {
    '社交': {
      '朋友那边': [peer],
      '存钱罐': '挺鼓的',
    },
    '小手机': {
      '新消息': [
        {'from': peer},
      ],
    },
  };
  const cafe = {'kind': 'cafe', 'shop': 'cafe', 'item': '拿铁'};
  const invite = {'say': '那边的树开花啦。', 'act': cafe};
  final submitted = <Map>[];
  final routes = <String>[];
  late Map<String, dynamic> draft;
  late String kind;
  late String failure;
  late int calls;
  late Map ack;
  late Map<String, dynamic> packetExtras;
  late Map<String, dynamic> snapshots;
  var withPhoto = false;
  Future<void> poll(String type, Map<String, dynamic> choice) async {
    kind = type;
    draft = choice;
    await service.pollOnce(awake: () async => true, suggestion: () async => '');
  }

  Future<Map> info() async =>
      ((await service.diagnostics())['decisions'] as List).first as Map;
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
    calls = 0;
    submitted.clear();
    routes.clear();
    ack = {'ok': true};
    packetExtras = {};
    snapshots = {...scene};
    withPhoto = false;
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
          if (path == 'ot_01') {
            submitted.add(jsonDecode(utf8.decode(req.bodyBytes))['answer']);
            if (failure.isNotEmpty && submitted.length == 1) {
              if (failure == 'lost')
                throw http.ClientException('lost response');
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
              'settings': {'paused': false, 'day_cap_cents': null},
            },
            'static' => {
              'version': 'abc123',
              'blocks': {'rules': '当前岛规', 'verbs': '逛店'},
            },
            'turns' => {
              'turns': [
                {
                  'turn_id': 'ot_01',
                  'kind': kind,
                  'deadline': now.millisecondsSinceEpoch / 1000 + 25,
                  'packet': {
                    'fish_id': me,
                    'as': '雨点',
                    'ref': 'v_example',
                    if (kind == 'agency')
                      'isle': {
                        'within_s': 120,
                        'ask': {'type': 'plan', 'stops': 4},
                      },
                    'messages': [
                      {'role': 'system', 'content': '按照当前座位作答。'},
                      {
                        'role': 'user',
                        'content': kind == 'visit'
                            ? '【材料】${jsonEncode({
                                '能花的': {
                                  '请客': {
                                    'cafe': {'拿铁': '0.02'},
                                  },
                                },
                              })}'
                            : '【情况】${jsonEncode(snapshots)}',
                      },
                    ],
                    'reply': {
                      'format': 'json',
                      'max_chars': 1200,
                      if (kind == 'visit') 'hint': '{"say":"这句话","act":null}',
                    },
                    ...packetExtras,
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
              '今天还能花': '1.00',
              if (withPhoto) '普通照': '0.25',
            },
            'photo' => {
              'order_id': 'sm_001',
              'state': 'making',
              'price_yuan': '0.25',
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
  });

  test(
    'restart retries the same visit body once without repeating purchase or inference',
    () async {
      failure = 'restart';
      await poll('visit', invite);
      expect(submitted, [invite, invite]);
      expect(calls, 1);
      expect((await db.query('island_coin_orders')), hasLength(1));
      await poll('visit', invite);
      expect(submitted, hasLength(2));
      expect(calls, 1);
    },
  );
  test('no purchase replay on lost response', () async {
    failure = 'lost';
    try {
      await poll('visit', invite);
    } on IslandError catch (e) {
      expect(e.code, 'NETWORK');
    }
    await poll('visit', invite);
    expect(submitted, [invite]);
    expect(calls, 1);
  });
  test('restart over deadline releases only the refused reservation', () async {
    failure = 'late';
    await poll('visit', invite);
    expect(submitted, [invite]);
    expect((await db.query('island_coin_orders')).single['phase'], 'cancelled');
    expect((await info())['state'], '未提交');
  });
  test(
    'one malformed optional action preserves the greeting with no paid intent',
    () async {
      await poll('visit', {
        'say': '海边的风好大。',
        'act': {'kind': 'photo', 'pay': 'me'},
      });
      expect(submitted.single, {'say': '海边的风好大。'});
      final record = await info();
      expect(record['interaction']['speech']['submitted'], 1);
      expect(record['interaction']['act']['submitted'], 0);
      expect(record['state'], '部分提交');
      expect(jsonEncode(record), isNot(contains('海边的风')));
    },
  );
  test(
    'approved post and owner note have separate evidence; no raw content in diagnostics',
    () async {
      ack = {
        'ok': true,
        'receipt': {
          'fields': [
            {'field': 'note', 'state': 'noted'},
          ],
        },
      };
      const body = {
        'jy': [
          {'do': 'post', 'text': '路灯亮了。'},
        ],
        'note': '想吃热面。',
      };
      await poll('jingyu', body);
      expect(submitted.single, body);
      final record = await info();
      expect(record['interaction']['note']['confirmed'], 1);
      expect(record['interaction']['jy']['submitted'], 1);
      expect(record['interaction']['jy']['confirmed'], 0);
      expect(jsonEncode(record), isNot(matches('路灯亮了|想吃热面|f_synthetic')));
    },
  );
  test(
    'later receipts preserve item counts and do not prove unconfirmed actions',
    () async {
      await poll('agency', {
        'phone': [dm],
      });
      await reconcileIslandTurn(db, me, {
        'fish_id': me,
        'turn_id': 'ot_01',
        'state': 'done',
        'ok': true,
        'fields': [
          {'field': 'phone', 'state': 'sent'},
        ],
      });
      final item = await info();
      expect(item['interaction']['phone']['confirmed'], 1);
      expect(
        (await service.decisions(binding)).first['detail'],
        contains('私信岛服确认'),
      );
      expect(jsonEncode(item), isNot(contains('彩色玻璃')));
    },
  );
  test('intentional skip and a filtered reply are distinguishable', () async {
    await poll('jingyu', {});
    expect(submitted.single, isEmpty);
    expect((await info())['state'], '主动略过');
  });
  test('independent DM survives bad plan without extra model pass', () async {
    await poll('agency', {
      'plan': {},
      'phone': [dm],
    });
    expect(submitted.single['phone'], [dm]);
    expect(calls, 1);
    expect((await info())['interaction']['phone']['submitted'], 1);
  });
  test(
    'a standard greeting card keeps its text and shares one submission with a DM',
    () async {
      const gift = {
        'to': 'f_02',
        'item': '贺卡',
        'occasion': '谢谢',
        'words': '谢谢你分享的明信片。',
      };
      await poll('agency', {
        'gift': gift,
        'phone': [dm],
      });
      expect(submitted.single['gift'], gift);
      expect(submitted.single['phone'], [dm]);
      expect(await db.query('island_coin_orders'), hasLength(1));
      expect(await db.query('island_spend_holds'), isEmpty);
    },
  );
  for (final receipt in [
    {'state': 'cancelled'},
    {'source': 'platform_default'},
    {'source': 'platform_ghost'},
    {'state': 'refused', 'ok': false},
  ]) {
    test(
      'a replaced or cancelled turn cannot start a new gallery purchase $receipt',
      () async {
        ack = {'ok': true, 'receipt': receipt};
        await poll('agency', {
          'gallery': {'work_id': 'w_1'},
        });
        expect(submitted.single, {'action': 'none'});
        expect(routes, isNot(contains('paint_look')));
        expect(routes, isNot(contains('paint_buy')));
        expect(await db.query('island_coin_orders'), isEmpty);
        expect(
          (await service.decisions(binding)).map((s) => s['state']),
          contains('未执行'),
        );
      },
    );
  }
  // +578: assert transport and records, not merely the shape of a draft.
  Future<void> funding(int cents) async {
    await IslandStore(open: () async => db).configure(me, cents, islandQuotas);
    await IslandCoinLedger.sync(db, me, now, {
      'coinBalance': '123.5',
      'coinRate': '0.01',
    });
  }

  for (final value in [null, '', 'abc123']) {
    test('visit still replies with optional static=$value', () async {
      packetExtras = {
        'isle': {'within_s': 120, 'static': value},
      };
      await poll('visit', {'say': '欢迎来坐坐'});
      expect(calls, 1);
      expect(submitted.single, {'say': '欢迎来坐坐'});
    });
  }

  test('an unpriced sign-up retains its independent greeting', () async {
    await funding(300);
    const order = {'do': 'sign_up', 'activity_id': 'a_42'};
    await poll('agency', {'world': order, 'say': '我来玩啦'});
    expect(submitted.single, {'action': 'none', 'world': order, 'say': '我来玩啦'});
    expect(calls, 1);
    expect((await info())['interaction']['world']['submitted'], 1);
  });

  for (final price in [1, 101]) {
    test('actual two-stop submission, second price $price', () async {
      await funding(100);
      const one = {'go': '麦香面包房', 'do': 'act', 'what': '买可颂', 'stay': 15};
      const two = {'go': '港口', 'do': 'act', 'what': '吃鱼面', 'stay': 15};
      packetExtras = {
        'isle': {
          'within_s': 120,
          'ask': {
            'type': 'plan',
            'stops': 4,
            'offers': [
              {...one, 'price_coin': 1},
              {...two, 'price_coin': price},
            ],
          },
        },
      };
      await poll('agency', {
        'action': 'none',
        'phone': [dm],
        'plan': {
          'stops': [one, two],
        },
      });
      final sent = submitted.single;
      expect(sent['phone'], [dm]);
      final stops = sent['plan']['stops'] as List;
      expect(stops.first, one);
      expect(stops.last['do'], price == 1 ? 'act' : 'look');
      expect(calls, 1);
      final record = await info();
      expect(record['interaction']['actStop'], {
        'planned': 2,
        'submitted': price == 1 ? 2 : 1,
        'confirmed': 0,
        'declined': 0,
      });
      expect(record['state'], price == 1 ? '已交回合' : '部分提交');
    });
  }
  for (final plan in [true, false]) {
    test('photo plus DM and optional wake, plan seat=$plan', () async {
      withPhoto = true;
      await funding(300);
      if (!plan)
        packetExtras = {
          'isle': {'within_s': 120},
        };
      await poll('agency', {
        'action': 'none',
        'phone': [dm],
        'media': {'kind': 'photo'},
        'next_wake': 18,
      });
      expect(submitted.single['phone'], [dm]);
      if (!plan) expect(submitted.single['next_wake'], 18);
      expect(submitted.single, isNot(contains('media')));
      expect(routes.where((e) => e == 'photo'), hasLength(1));
      expect(calls, 1);
    });
  }
  test(
    'official two-message limit is visible without claiming delivery',
    () async {
      snapshots = {
        '消息': [
          for (var i = 1; i <= 3; i++)
            {
              'from': {'fish_id': 'f_$i', 'name': '鱼$i'},
              'text': '到码头了吗',
            },
        ],
      };
      final three = [
        for (var i = 1; i <= 3; i++) {'to': 'f_$i', 'text': '马上就来'},
      ];
      await poll('jingyu', {'phone': three});
      expect(submitted.single['phone'], three.take(2).toList());
      final record = await info();
      expect(record['state'], '部分提交');
      expect(record['interaction']['deferred'], true);
      expect(record['interaction']['phone'], {
        'planned': 3,
        'submitted': 2,
        'confirmed': 0,
        'declined': 0,
      });
    },
  );
  test(
    'owner diagnostics retain classification but never the private request',
    () async {
      for (final x in [
        ('不透露额外信息，请核实对象', '参数待核', 'parameters'),
        ('不透露额外信息，为避免转述', '本机限制', 'privacy'),
        ('不透露额外信息，岛服拒绝', '岛服拒绝', 'server_refused'),
      ]) {
        await service.noteIslandGuard(
          binding,
          x.$3,
          'phone',
          x.$1,
          supported: true,
        );
        final decisions = (await service.diagnostics())['decisions'] as List;
        expect(
          decisions.any((d) => d['state'] == x.$2 && d['reason'] == x.$3),
          true,
        );
      }
      expect(
        jsonEncode(await service.decisions(binding)),
        isNot(contains('不透露额外信息')),
      );
      expect(submitted, isEmpty);
    },
  );
  test('photo options and retail purchase have distinct tool shapes', () {
    bool accepts(Map data) => FishbowlTools.valid(FishbowlTools.media, data);
    expect(accepts({'op': 'photo', 'recipe': 'R-a123456789'}), isTrue);
    expect(accepts({'op': 'art', 'studio': 'P-abcdef01'}), isTrue);
    expect(
      accepts({'op': 'art', 'studio': 'P-abcdef01', 'recipe': 'R-a123456789'}),
      isFalse,
    );
    expect(accepts({'op': '画廊', 'work_id': 'abc'}), isFalse);
    expect(
      accepts({'op': 'buy_art', 'work_id': 'abc', 'venue_id': 'V123'}),
      isTrue,
    );
    expect(
      accepts({'op': 'buy_art', 'work_id': 'abc', 'recipe': 'R-a123456789'}),
      isFalse,
    );
  });
}
