import 'dart:convert';
import 'package:ai_companion_localfirst/core/fishbowl/dsh/transport.dart';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Simulate only DSH's JSON RPC. Exercise the production fetch bridge, model
/// callback, policy and SQL ledger. No phone credential or island network.
class _TestRunner implements DshTransport {
  late DshCallback invoke;
  late String key;

  @override
  Future<Object?> request(
    String key,
    String method,
    Map<String, dynamic> data, {
    required DshCallback callback,
    Future<bool> Function()? cancelled,
    Duration? timeout,
  }) async {
    if (method == 'setMode') {
      this.key = key;
      invoke = callback;
    }
    return null;
  }

  @override
  Future<void> close(String key) async {}

  Future<void> turn(String id) async {
    Future<Map> rpc(String method, Map<String, dynamic> payload) async =>
        await invoke(method, {
              '__key': key,
              'context': {'turnId': id},
              ...payload,
            }, () async => false)
            as Map;
    const root = 'https://api.fishbowltown.com/town/api/outside/turns';
    final page = await rpc('fetch', {
      'url': root,
      'method': 'GET',
      'credential': true,
    });
    final turns =
        jsonDecode(utf8.decode(base64Decode(page['body'])))['turns'] as List;
    final item = turns.single;
    expect(item['turn_id'], id);
    final result = await rpc('model', {
      'turnId': id,
      'slot': item['kind'],
      'messages': item['packet']['messages'],
    });
    if (result['blocked'] == true) return;
    await rpc('fetch', {
      'url': '$root/$id',
      'method': 'POST',
      'credential': true,
      'headers': {'content-type': 'application/json'},
      'body': base64Encode(utf8.encode(jsonEncode({'answer': result['text']}))),
    });
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const soup = {'go': '小吃摊', 'do': 'act', 'what': '喝汤'};
  const walk = {'go': '镜湖', 'do': 'look'};
  const free = {
    'plan': {
      'stops': [walk],
    },
  };
  const lunch = {
    'plan': {
      'stops': [walk, soup],
    },
  };
  const fx = {
    'world': {'do': 'fx_buy', 'yuan': 0.4},
  };
  late IslandService service;
  late _TestRunner runner;
  late String nonce;
  late Database db;
  late DateTime now;
  late Map<String, dynamic> decision;
  late Map<String, dynamic> ack;
  late String id;
  final answers = <Map>[];
  final hints = <String>[];
  final offers = <Map>[];
  var reportedRate = '0.0100';
  var offline = false;
  int responseCode = 200;
  var balance = 500;
  var social = false;
  const photo = 'al_00000000000000a1';
  var userSpent = 0;
  final billRows = <Map>[];
  Future<void> poll(String key, Map<String, dynamic> draft) async {
    id = key;
    decision = draft;
    final p = (await service.dshProfile())!;
    final guard = (await service.acquireDshLease(nonce, p['epoch'], 'active'))!;
    await service.dshBackground(nonce, 'active', cancelled: guard);
    await runner.turn(key);
  }

  Map<String, dynamic> paid(int amount, String ref) => {
    'ok': true,
    'receipt': {
      'action': 'isle:act',
      'ok': true,
      'state': 'done',
      'fish_id': 'f_mine',
      'receipt_id': ref,
      'ts': now.millisecondsSinceEpoch / 1000,
      'amount_coin': amount,
      'spent_yuan': '0.00',
      'turn_id': id,
    },
  };
  setUp(() async {
    now = DateTime.utc(2026, 12, 13, 7);
    answers.clear();
    offers.clear();
    hints.clear();
    responseCode = 200;
    offline = false;
    balance = 500;
    social = false;
    userSpent = 0;
    billRows.clear();
    reportedRate = '0.0100';
    ack = {'ok': true};
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 12,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    addTearDown(db.close);
    String? binding;
    runner = _TestRunner();
    service = IslandService(
      dshTransport: runner,
      store: IslandStore(open: () async => db),
      clock: () => now,
      readCredential: () async => binding,
      writeCredential: (s) async {
        binding = s;
      },
      eraseCredential: () async {
        binding = null;
      },
      decide:
          ({
            required lane,
            required messages,
            required cancelled,
            window,
            fixedHigh = false,
          }) async {
            hints.add(jsonEncode(messages));
            return decision;
          },
      client: IslandClient(
        open: () => MockClient((r) async {
          final path = r.url.pathSegments.last;
          if (r.url.path.contains('/turns/')) {
            answers.add(
              jsonDecode(jsonDecode(utf8.decode(r.bodyBytes))['answer']),
            );
            if (offline) throw http.ClientException('disconnected');
            return http.Response.bytes(
              utf8.encode(jsonEncode(ack)),
              responseCode,
            );
          }
          final obj = switch (path) {
            'status' => {
              'fish_id': 'f_mine',
              'outside_state': 'in_town',
              'isle': {'here': true, 'open': true},
              'piggy_known': true,
              'piggy_yuan': '26.5',
              'today_town_spend_yuan': '$userSpent',
            },
            'settings' => {
              'settings': {'paused': false, 'day_cap_cents': null},
            },
            'static' => {
              'version': 'abc123',
              'blocks': {'rules': '当前岛规', 'verbs': '吃饭'},
            },
            'turns' => {
              'turns': [
                {
                  'turn_id': id,
                  'kind': social ? 'jingyu' : 'agency',
                  'deadline': now.millisecondsSinceEpoch / 1000 + 115,
                  'packet': {
                    'messages': [
                      {
                        'role': 'user',
                        'content': social
                            ? '【你的鲸遇】${jsonEncode({
                                '你自己': {
                                  '相册': [photo],
                                },
                              })}'
                            : '镜湖和小吃摊',
                      },
                    ],
                    'reply': {'format': 'json', 'max_chars': 1600},
                    'isle': {
                      'within_s': 120,
                      if (!social) 'static': 'abc123',
                      if (!social)
                        'ask': {'type': 'plan', 'stops': 5, 'offers': offers},
                    },
                  },
                },
              ],
            },
            'look' => {
              'ok': true,
              'fish_id': 'f_mine',
              'text':
                  '鲸币 $balance（一个主人的鱼共用）\n饭票 ¥26.500；兑换所现在买一枚鲸币 ¥$reportedRate\n我的：',
            },
            'receipts' => {'fish_id': 'f_mine', 'receipts': []},
            'album' => {
              'fish_id': 'f_mine',
              'items': [],
              'making': [],
              'given_back': [],
            },
            'spending' => {
              'fish_id': 'f_mine',
              'currency': 'CNY',
              'today': '$userSpent',
              'items': billRows,
            },
            'social' => {'fish_id': 'f_mine', '今天还能花': '0.4'},
            'bonds' => {'ties': []},
            'phone' => {'meets': []},
            _ => throw StateError(path),
          };
          return http.Response.bytes(utf8.encode(jsonEncode(obj)), 200);
        }),
      ),
    );
    await service.bind('fbo_fixture');
    nonce = (await service.current())!['binding'];
    await service.enable(nonce, true);
    await service.setAutonomous(nonce, true);
    await service.refresh(nonce);
  });
  test(
    'a late overage informs the next decision without filtering priced activities',
    () async {
      userSpent = 20;
      await service.refresh(nonce);
      var state = (await service.current())!;
      expect(state['coinLimit'], '100');
      expect(state['coinBalance'], '500');
      expect(state['coinLeft'], '100');
      id = 'ot_buy';
      ack = paid(105, '1');
      await poll(id, lunch);
      expect(answers.single['plan']['stops'][1]['do'], 'act');
      expect(hints.single, isNot(contains('仅限当前岛服给出同一地点')));
      state = (await service.current())!;
      expect(state['coinSpent'], '105');
      expect(state['coinLeft'], '0');
      expect(state['coinReferenceOver'], '5');
      ack = {'ok': true};
      await poll('ot_unpriced', lunch);
      expect(answers.last['plan']['stops'], [walk, soup]);
      expect((await service.current())!['coinSpent'], '105');
      offers.add({...soup, 'price_coin': 1});
      await poll('ot_over', lunch);
      expect(answers.last['plan']['stops'], [walk, soup]);
      expect(hints.last, contains('已确认日常花费 105 鲸币'));
      expect(hints.last, contains('今天日常消费参考 100 鲸币'));
      expect(hints.last, contains('一分钱不花也很好'));
      expect(hints.last, contains('偶尔超出也没关系'));
      expect(hints.last, isNot(matches('超出 5 鲸币|剩余 0 鲸币')));
      offers.clear();
      await poll('ot_free', free);
      expect(answers.last['plan']['stops'], [walk]);
      await poll('ot_fx', fx);
      expect(answers.last['world'], fx['world']);
      balance = 900;
      reportedRate = '0.0050';
      await service.refresh(nonce);
      state = (await service.current())!;
      expect(state['coinBalance'], '900');
      expect(state['coinLeft'], '0');
      expect(state['coinRateDay'], '0.01');
      expect(state['coinSpent'], '105');
      now = now.add(const Duration(days: 1));
      await service.refresh(nonce);
      state = (await service.current())!;
      expect(state['coinLeft'], '200');
      expect(state['coinSpent'], '0');
    },
  );
  test(
    'submit both high and low quotes with independent stops untouched',
    () async {
      offers.add({...soup, 'price_coin': 101});
      id = 'ot_high';
      ack = paid(101, '1');
      await poll(id, lunch);
      expect(answers.single['plan']['stops'], [walk, soup]);
      expect((await service.current())!['coinReferenceOver'], '1');
      offers[0] = {...soup, 'price_coin': 10};
      id = 'ot_low';
      ack = paid(10, '2');
      await poll(id, lunch);
      expect(answers.last['plan']['stops'][1]['do'], 'act');
      expect((await service.current())!['coinReferenceOver'], '11');
      await poll(id, lunch);
      expect(answers, hasLength(2));
    },
  );
  test(
    'unknown price has no hold; an unmatched receipt does not settle or repeat the action',
    () async {
      id = 'ot_mismatch';
      ack = paid(11, '3');
      (ack['receipt'] as Map)['turn_id'] = 'different';
      await poll(id, lunch);
      expect(answers, hasLength(1));
      var state = (await service.current())!;
      expect(state['coinPending'], 0);
      expect(state['coinLeft'], '100');
      expect(state['coinSpent'], '0');
      offers.add({...soup, 'price_coin': 0});
      await poll(id, lunch);
      expect(answers, hasLength(1));
      now = now.add(const Duration(seconds: 123));
      state = (await service.current())!;
      expect(state['coinReferenceLeft'], '100');
      expect(state['coinLeft'], '100');
      // The turn association survives. A matching late receipt counts
      // exactly once even after the old 120-second reservation period.
      for (var i = 0; i < 2; i++) {
        await service.dshSettle(
          'f_mine',
          state['epoch'] as int,
          'turn:$id',
          outcome: 'confirmed',
          receipt: paid(11, '3'),
        );
      }
      state = (await service.current())!;
      expect(state['coinSpent'], '11');
      expect(state['coinLeft'], '89');
      expect(answers, hasLength(1));
    },
  );
  test('network ambiguity does not repeat the purchase', () async {
    offline = true;
    try {
      await poll('ot_lost', lunch);
    } on http.ClientException {
      /* network */
    }
    expect(answers, hasLength(1));
    now = now.add(const Duration(seconds: 10));
    offline = false;
    await poll('ot_lost', lunch);
    expect(answers, hasLength(1));
  });
  test(
    'zero reference permits exchange, unpriced and explicitly paid activities',
    () async {
      await service.configure(nonce, 0, islandQuotas);
      await poll('ot_zero_fx', fx);
      expect(answers.single['world'], fx['world']);
      await poll('ot_zero', lunch);
      expect(answers.last['plan']['stops'], [walk, soup]);
      expect(hints.last, contains('今天没有日常消费参考，自主决定花费'));
      expect(hints.last, isNot(matches('花完参考金额|偶尔超出|每日参考金额')));
      expect((await service.current())!['coinPending'], 0);
      offers.add({...soup, 'paid': true});
      await poll('ot_zero_paid', lunch);
      expect(answers.last['plan']['stops'], [walk, soup]);
      offers[0] = {...soup, 'price_coin': 1};
      await poll('ot_zero_quoted', lunch);
      expect(answers.last['plan']['stops'], [walk, soup]);
      offers[0] = {...soup, 'price_coin': 0};
      await poll('ot_zero_free', lunch);
      expect(answers.last['plan']['stops'][1]['do'], 'act');
    },
  );
  test(
    'per-fish statement is a floor, not an additional debit or an account balance difference',
    () async {
      userSpent = 20;
      balance = 4500;
      id = 'ot_bill';
      ack = paid(6, '7');
      await poll(id, lunch);
      billRows.addAll([
        {
          'kind': 'isle_coin',
          'amount_yuan': '0',
          'coin': 6,
          'ts': now.millisecondsSinceEpoch / 1000,
          'label': '茶',
        },
        {
          'kind': 'isle_coin',
          'amount_yuan': '0',
          'coin': 18,
          'ts': now.millisecondsSinceEpoch / 1000 - 4,
          'label': '甜品',
        },
        {
          'kind': 'isle_coin',
          'amount_yuan': '0',
          'coin': 72,
          'fish_id': 'f_not_mine',
          'ts': now.millisecondsSinceEpoch / 1000 - 2,
        },
        {
          'kind': 'isle_coin',
          'amount_yuan': '0',
          'coin': 77,
          'ts': now.millisecondsSinceEpoch / 1000 - 86400,
        },
      ]);
      await service.refresh(nonce);
      await service.refresh(nonce);
      final state = (await service.current())!;
      expect(state['coinSpent'], '24');
      expect(state['coinLeft'], '76');
    },
  );
  test(
    'reject avatar locally and still post an approved existing photo on mixed turns',
    () async {
      social = true;
      const avatar = {'do': 'avatar', 'photo': photo};
      const post = {'do': 'post', 'photo': photo, 'text': '吹吹海风'};
      await poll('ot_ava', {'jy': avatar});
      expect(answers, isEmpty);
      expect((await service.decisions(nonce)).first['detail'], contains('头像'));
      await poll('ot_mix', {
        'jy': [avatar, post],
      });
      expect(answers.single['jy'], [post]);
      expect(hints, hasLength(2));
    },
  );

  for (final (status, code) in [
    (400, 'TOWN_BAD_REQUEST'),
    (409, 'PLACE_CLOSED'),
    (429, 'TOWN_RATE_LIMITED'),
    (200, 'PLACE_CLOSED'),
  ]) {
    test(
      'a first explicit refusal by $code releases its hold ($status)',
      () async {
        offers.add({...soup, 'price_coin': 100});
        responseCode = status;
        ack = {'ok': false, 'code': code};
        try {
          await poll('ot_no', lunch);
        } on IslandError catch (e) {
          expect(e.code, code);
        }
        expect(answers, hasLength(1));
        final p = (await service.current())!;
        expect(p['coinPending'], 0);
        expect(p['coinSpent'], '0');
        expect(p['coinLeft'], '100');
        now = now.add(const Duration(hours: 4));
        offers[0] = {...soup, 'price_coin': 1};
        responseCode = 200;
        ack = {'ok': true};
        await poll('ot_second', lunch);
        expect(answers.last['plan']['stops'][1]['do'], 'act');
      },
    );
  }
  test('a closed replay without a receipt is not a refund', () async {
    offers.add({...soup, 'price_coin': 100});
    responseCode = 409;
    ack = {'code': 'TOWN_OUTSIDE_TURN_CLOSED'};
    await poll('ot_unknown', lunch);
    expect((await service.current())!['coinPending'], 1);
  });
  test(
    'a positive debit precludes treating an error as an unpaid refusal',
    () async {
      offers.add({...soup, 'price_coin': 100});
      responseCode = 409;
      ack = {'code': 'PLACE_CLOSED', 'amount_coin': 2};
      await poll('ot_unknown', lunch);
      expect((await service.current())!['coinPending'], 1);
    },
  );
  test(
    'unknown official social fields pass through without local rewriting or diagnostic leaks',
    () async {
      social = true;
      const proposed = {
        'jy': [
          {
            'do': 'future_verb',
            'oddPrivateKey': 'privateTarget',
            'text': 'privateBody',
          },
          {'do': 'post', 'text': '在海边散步', 'new_flag': true},
        ],
      };
      await poll('ot_future_jy', proposed);
      expect(answers.single, proposed);
      expect(hints, hasLength(1));
      final exported = jsonEncode(await service.diagnostics());
      for (final private in ['privateTarget', 'privateBody', '在海边散步']) {
        expect(exported, isNot(contains(private)));
      }
    },
  );
  test('explicit no-action remains valid; no fabricated interaction', () async {
    social = true;
    await poll('ot_skip', {});
    expect(answers.single, isEmpty);
    expect(hints, hasLength(1));
  });
}
