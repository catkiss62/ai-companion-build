import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Drive the real receiver and SQL ledger. The island and model are both
/// in-process fakes. No API key or connected account is used.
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
    await service.pollOnce(awake: () async => true, suggestion: () async => '');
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
    service = IslandService(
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
            answers.add(jsonDecode(utf8.decode(r.bodyBytes))['answer'] as Map);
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
                            ? '【你的鲸遇】' +
                                  jsonEncode({
                                    '你自己': {
                                      '相册': [photo],
                                    },
                                  })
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
  });
  test(
    'shared wallet exchange does not consume the allowance, last unknown spend can cross cap only once',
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
      expect(state['canSpend'], false);
      ack = {'ok': true};
      await poll('ot_over', lunch);
      expect(answers.last['plan']['stops'][1]['do'], 'look');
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
    'reject known over-budget article, keep independent walk, accept affordable offer',
    () async {
      offers.add({...soup, 'price_coin': 101});
      await poll('ot_high', lunch);
      expect(answers.single['plan']['stops'][1]['do'], 'look');
      offers[0] = {...soup, 'price_coin': 10};
      id = 'ot_low';
      ack = paid(10, '2');
      await poll(id, lunch);
      expect(answers.last['plan']['stops'][1]['do'], 'act');
      expect((await service.current())!['coinLeft'], '90');
      await poll(id, lunch);
      expect(answers, hasLength(2));
    },
  );
  test(
    'missing price is allowed; unmatched receipt does not release or repeat the charge',
    () async {
      id = 'ot_mismatch';
      ack = paid(11, '3');
      (ack['receipt'] as Map)['turn_id'] = 'different';
      await poll(id, lunch);
      expect(answers, hasLength(1));
      var state = (await service.current())!;
      expect(state['coinPending'], 1);
      expect(state['coinSpent'], '0');
      offers.add({...soup, 'price_coin': 0});
      await poll(id, lunch);
      expect(answers, hasLength(1));
      now = now.add(const Duration(seconds: 123));
      state = (await service.current())!;
      expect(state['canSpend'], true);
    },
  );
  test('network ambiguity does not repeat the purchase', () async {
    offline = true;
    try {
      await poll('ot_lost', lunch);
    } on IslandError {
      /* network */
    }
    expect(answers, hasLength(1));
    now = now.add(const Duration(seconds: 10));
    offline = false;
    await poll('ot_lost', lunch);
    expect(answers, hasLength(1));
  });
  test(
    'zero means no autonomous exchange or spend, a free visit remains available',
    () async {
      await service.configure(nonce, 0, islandQuotas);
      await poll('ot_zero_fx', fx);
      expect(answers, isEmpty);
      await poll('ot_zero', lunch);
      expect(answers.single['plan']['stops'][1]['do'], 'look');
      offers.add({...soup, 'price_coin': 0});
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
      expect(
        (await service.decisions(nonce)).first['detail'],
        contains('头像由主人设置'),
      );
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
      try {
        await poll('ot_unknown', lunch);
      } on IslandError catch (e) {
        expect(e.turnRefused, false);
      }
      expect((await service.current())!['coinPending'], 1);
    },
  );
  test(
    'Jingyu repairs identify an invalid action without storing raw values',
    () async {
      social = true;
      await poll('ot_bad_jy', {
        'jy': [
          {
            'action': 'privateVerb',
            'text': 'privateBody',
            'oddPrivateKey': 'privateTarget',
          },
        ],
      });
      expect(hints, hasLength(2));
      expect(hints.last, contains('每项用 do'));
      expect(hints.last, isNot(contains('privateBody')));
      expect(answers, isEmpty);
      final diagnostic = await service.diagnostics();
      final info = (diagnostic['decisions'] as List).first;
      expect(info['reason'], 'social_format');
      expect(info['jingyuCheck']['issue'], 'verb');
      expect(info['jingyuCheck']['action'], 'unknown');
      expect(info['jingyuCheck']['fields'], ['action', 'text']);
      expect(jsonEncode(diagnostic), isNot(contains('private')));
    },
  );
  test(
    'Jingyu mixed answer keeps only the independent valid post, once',
    () async {
      social = true;
      await poll('ot_mixed_jy', {
        'jy': [
          {'do': 'invalid'},
          {'action': 'post', 'content': '在海边散步'},
        ],
      });
      expect(answers.single['jy'], [
        {'do': 'post', 'text': '在海边散步'},
      ]);
      expect(hints, hasLength(1));
      final info = ((await service.diagnostics())['decisions'] as List).first;
      expect(info['jingyuCheck']['issue'], 'verb');
    },
  );
  test('explicit no-action remains valid; no fabricated interaction', () async {
    social = true;
    await poll('ot_skip', {});
    expect(answers.single, isEmpty);
    expect(hints, hasLength(1));
  });
}
