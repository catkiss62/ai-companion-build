// Replaces the old pollOnce/hand-built answer tests from +567/+577/+578.
// The mock stands in for DSH and the island. Service, policy, wire format,
// duplicate control, accounting and device settings all use production code.
import 'dart:convert';
import 'package:ai_companion_localfirst/core/fishbowl/dsh/transport.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/dsh_events.dart';

typedef _Row = Map<String, dynamic>;
const _name = 'f_synthetic';
const _binding = 'fixture';
const _speech = {'say': '那边的树开花啦。'};
const _dm = {'to': 'f_02', 'text': '看见彩色玻璃了吗？'};
const _new = {'do': 'post', 'text': '黄昏', 'photo': 'new'};
const _like = {'do': 'like', 'post': 'p1'};
const _avatar = {'do': 'avatar', 'photo': 'al_07'};

class _Turn {
  var now = DateTime.utc(2026, 12, 13, 7);
  late final Database db;
  late final IslandService service;
  late final IslandStore store;
  var id = 'ot_01';
  var kind = 'agency';
  var calls = 0;
  var cue = '';
  final prompts = <String>[];
  _Row? wallet;
  var abort = false;
  var switchInModel = false;
  var fail = false;
  var plain = false;
  var poll = true;
  var deadline = 60;
  var ackStatus = 200;
  var ack = <String, dynamic>{'ok': true};
  var packet = <_Row>[];
  final sent = <Object?>[];
  final paths = <String>[];
  final results = <int>[];
  final modelAnswers = <_Row>[];
  _Row choices = {};
  _Row? override;

  Future<void> start() async {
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
    await store.save(_name, {
      'id': _name,
      'name': '雨点',
      'coinRate': '0.01',
      'coinBalance': '200',
    }, now);
    await store.setEnabled(_name, true);
    await store.autonomy(_name, true);
    await store.configure(_name, 300, islandQuotas);
    service = IslandService(
      store: store,
      clock: () => now,
      preference: () async => cue,
      client: IslandClient(open: () => MockClient(_respond)),
      readCredential: () async =>
          jsonEncode({'id': _name, 'nonce': _binding, 'token': 'fbo_fixture'}),
      writeCredential: (_) async {},
      eraseCredential: () async {},
      dshTransport: DshTestTransport(dispatch: dispatch),
      decide:
          ({
            required lane,
            required messages,
            required cancelled,
            window,
            fixedHigh = false,
          }) async {
            prompts.add(jsonEncode(messages));
            calls++;
            if (switchInModel) {
              await store.autonomy(_name, false);
              await store.autonomy(_name, true);
            }
            return choices;
          },
    );
  }

  Future<http.Response> _respond(http.Request req) async {
    final path = req.url.pathSegments.last;
    paths.add(path);
    expect(req.headers['authorization'], 'Bearer fbo_fixture');
    Object response;
    if (path == 'look' && wallet != null) {
      response = wallet!;
    } else if (path == 'turns') {
      response = {
        'turns': [
          {
            'turn_id': id,
            'kind': kind,
            'deadline': now.millisecondsSinceEpoch ~/ 1000 + deadline,
            'packet': {
              'fish_id': _name,
              'reply': {'format': plain ? 'text' : 'json'},
              for (final fields in packet) ...fields,
            },
          },
        ],
      };
    } else if (path == id) {
      final raw = jsonDecode(utf8.decode(req.bodyBytes))['answer'];
      expect(raw, isA<String>());
      sent.add(plain ? raw : jsonDecode(raw));
      if (fail) throw http.ClientException('fixture: lost response');
      response = ack;
    } else {
      throw StateError('unexpected request ${req.method} $path');
    }
    return http.Response.bytes(
      utf8.encode(jsonEncode(response)),
      path == id ? ackStatus : 200,
      headers: {'content-type': 'application/json'},
    );
  }

  Future<Object?> dispatch(
    String key,
    String method,
    _Row data,
    DshCallback callback,
  ) async {
    if (method != 'setMode') return {};
    final ctx = {'source': 'background', 'turnId': id, 'kind': kind};
    Future<_Row> fetch(String route, [_Row? body]) async {
      return (await callback('fetch', {
            '__key': key,
            'method': body == null ? 'GET' : 'POST',
            'url': 'https://api.fishbowltown.com/town/api/outside/$route',
            'credential': true,
            'context': route == 'turns' ? {'source': 'background'} : ctx,
            'headers': {'content-type': 'application/json'},
            if (body != null)
              'body': base64Encode(utf8.encode(jsonEncode(body))),
          }, () async => abort))
          as _Row;
    }

    if (poll) await fetch('turns');
    final reply =
        await callback('model', {
              '__key': key,
              'context': ctx,
              'turnId': id,
              'kind': kind,
              'slot': kind,
              'format': plain ? 'text' : 'json',
              'messages': [
                {'role': 'user', 'content': '当前回合'},
              ],
            }, () async => abort)
            as _Row;
    modelAnswers.add(reply);
    if (reply['blocked'] == true) return {};
    final answer = override == null ? reply['text'] : jsonEncode(override);
    final result = await fetch('turns/$id', {'answer': answer});
    results.add(result['status']);
    return {};
  }

  Future<void> run(
    String mode,
    _Row draft, {
    String hostMode = 'active',
  }) async {
    kind = mode;
    choices = draft;
    await service.dshBackground(
      _binding,
      hostMode,
      cancelled: () async => false,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late _Turn visit;
  setUp(() async {
    visit = _Turn();
    await visit.start();
  });

  for (final (act, media) in <(_Row, String?)>[
    ({'kind': 'meal', 'item': '鱼面'}, null),
    ({'kind': 'invite', 'game': 'mj', 'treat': true}, null),
    ({'kind': 'invite', 'game': 'mj', 'treat': false}, null),
    ({'kind': 'photo'}, 'photo'),
    ({'kind': 'photo', 'pay': 'me'}, 'photo'),
    ({'kind': 'photo', 'style': 'art'}, 'art'),
    ({'kind': 'song', 'title': '晴天', 'words': '生日快乐'}, 'song'),
    ({'kind': 'paint', 'venue_id': 'v_1', 'wish': '湖边'}, 'paint'),
  ]) {
    test(
      'visit keeps independent reply and sends one encoded order for $act',
      () async {
        visit.packet = [
          {
            'offers': [
              {'kind': 'invite', 'game': 'mj', 'seat_fee': 1, 'unit': 'coin'},
            ],
          },
        ];
        final answer = {..._speech, 'act': act};
        await visit.run('visit', answer);
        expect(visit.calls, 1);
        expect(visit.sent, [answer]);
        expect(visit.paths, ['turns', visit.id]);
        expect(visit.results, [200]);
        expect(await visit.db.query('island_coin_orders'), hasLength(1));
        final orders = await visit.db.query('media_orders');
        if (media == null) {
          expect(orders, isEmpty);
        } else {
          expect(orders.single['category'], media);
        }
      },
    );
  }

  for (final type in ['trip', 'party']) {
    test('$type photo cannot exhaust a separate direct media quota', () async {
      await visit.store.configure(_name, 300, {...islandQuotas, 'art': 1});
      final order = {
        type: {
          'photo': 'art',
          if (type == 'trip') 'place': 'pier',
          if (type == 'party') 'guests': ['f1', 'f2'],
        },
        'phone': [_dm],
      };
      await visit.run('agency', order);
      expect(visit.sent, [order]);
      visit.id = 'ot_02';
      await visit.run('visit', {
        ..._speech,
        'act': {'kind': 'photo', 'style': 'art'},
      });
      final direct = {
        ..._speech,
        'act': {'kind': 'photo', 'style': 'art'},
      };
      expect(visit.sent, [order, direct]);
      expect(await visit.db.query('media_orders'), hasLength(1));
      expect(jsonDecode(visit.modelAnswers.last['text']), direct);
      visit.id = 'ot_03';
      await visit.run('agency', order);
      expect(visit.sent.last, order);
      expect(await visit.db.query('media_orders'), hasLength(1));
    });
  }

  test(
    'Jingyu filters only prohibited entries before DSH and keeps replies in the same round',
    () async {
      final proposal = {
        'phone': [_dm],
        'jy': [_avatar, _like, _new],
        'note': '今天拍了照片',
      };
      final allowed = {
        ...proposal,
        'jy': [_like, _new],
      };
      await visit.run('jingyu', proposal);
      expect(jsonDecode(visit.modelAnswers.single['text']), allowed);
      expect(visit.sent, [allowed]);
      expect(await visit.db.query('media_orders'), isEmpty);
      expect(
        jsonEncode(await visit.service.decisions(_binding)),
        isNot(contains(_dm['text'])),
      );
    },
  );

  test(
    'a new autonomous turn goes to the server even for a previously registered name',
    () async {
      const draft = {
        'action': 'world',
        'world': {'do': 'build', 'car': '星海 GT', 'plate': 'yes'},
      };
      visit.ack = {
        'ok': true,
        'receipt': {
          'ok': true,
          'state': 'done',
          'code': 'done',
          'action': 'isle:build',
          'spent_coin': 723,
          'receipt_id': 'r_plate_1',
        },
      };
      await visit.run('agency', draft);
      expect(visit.prompts.single, contains('自主首次上牌'));
      expect(
        jsonDecode(visit.prompts.single)[0]['content'],
        contains('"plate":"yes"'),
      );
      expect(visit.sent, [draft], reason: visit.modelAnswers.toString());
      final profile = await visit.service.current();
      expect(profile!['assetSpent'], '723');
      expect(profile['coinSpent'], '0');
      visit.id = 'ot_02';
      visit.ack = {
        'ok': true,
        'receipt': {
          'code': 'WORLD_REFUSED',
          'ok': false,
          'reason': '已登记，无需再办。',
        },
      };
      await visit.run('agency', draft);
      expect(visit.sent, [draft, draft]);
      expect((await visit.service.current())!['assetSpent'], '723');
      visit.id = 'ot_03';
      await visit.run('agency', {
        'action': 'world',
        'world': {'do': 'buy', 'what': 'car', 'name': '新车'},
      });
      expect(visit.sent, [draft, draft]);
    },
  );

  test(
    'a delivered turn with a refused registration permits a corrected reply',
    () async {
      const old = {
        'world': {'do': 'build', 'car': '星海 GT', 'plate': true},
      };
      const draft = {
        'world': {'do': 'build', 'car': '星海 GT', 'plate': 'yes'},
      };
      visit.ack = {
        'ok': true,
        'receipt': {'code': 'WORLD_REFUSED', 'reason': '请确认上牌。'},
      };
      await visit.run('agency', old);
      expect((await visit.service.current())!['assetSpent'], '0');
      visit.id = 'ot_02';
      visit.ack = {
        'ok': true,
        'receipt': {
          'ok': true,
          'state': 'done',
          'spent_coin': 723,
          'receipt_id': 'r_plate_2',
        },
      };
      await visit.run('agency', draft);
      expect(visit.sent, [old, draft]);
      expect((await visit.service.current())!['assetSpent'], '723');
    },
  );

  test('an ACK is not a charge or a veto on a later autonomous turn', () async {
    const draft = {
      'world': {'do': 'build', 'car': '星海 GT', 'plate': true},
    };
    visit.ack = {'ok': true, 'plate_fee_coin': 30, 'purchase_tax_coin': 693};
    await visit.run('agency', draft);
    expect(visit.sent, [draft]);
    expect((await visit.service.current())!['assetSpent'], '0');
    visit.id = 'ot_02';
    visit.ack = {
      'ok': true,
      'receipt': {
        'state': 'done',
        'ok': true,
        'spent_coin': 723,
        'receipt_id': 'second',
      },
    };
    const confirmation = {
      'world': {'do': 'build', 'car': '星海 GT', 'plate': 'yes'},
    };
    await visit.run('agency', confirmation);
    expect(visit.sent, [draft, confirmation]);
    expect((await visit.service.current())!['assetSpent'], '723');
  });

  test(
    'independent registration and meal in the same turn keep separate receipts',
    () async {
      const draft = {
        'world': {'do': 'build', 'car': '星海 GT', 'plate': true},
        'act': {'kind': 'meal', 'item': '鱼面'},
      };
      visit.ack = {
        'ok': true,
        'receipts': [
          {
            'ok': true,
            'state': 'done',
            'action': 'isle:build',
            'spent_coin': 723,
            'receipt_id': 'r_plate_1',
          },
          {
            'ok': true,
            'state': 'done',
            'action': 'meal',
            'spent_coin': 5,
            'receipt_id': 'r_meal_1',
          },
        ],
      };
      await visit.run('agency', draft);
      expect(visit.sent, [draft], reason: visit.modelAnswers.toString());
      final profile = await visit.service.current();
      expect(profile!['assetSpent'], '723');
      expect(profile['coinSpent'], '5');
    },
  );

  test('R29.7.18 current photo week and separate song balance reach the agency model', () async {
    await visit.store.configure(_name, 150, {...islandQuotas, 'song': 1});
    await visit.run('agency', {'action': 'none'});
    final first = visit.prompts.single;
    expect(first, contains('本周还剩1天（含今天）'));
    expect(first, isNot(contains('之后几天')));
    expect(first, contains('岛内点歌本机本周剩余1/1次，费用计入日常消费参考。'));
    for (final category in ['photo', 'song']) {
      await visit.db.insert('island_media_requests', {
        'fish': _name, 'ref': 'pending_$category', 'category': category,
        'phase': 'making', 'week': islandWeek(visit.now),
        'reserved_until': visit.now.millisecondsSinceEpoch + 60000,
      });
    }
    visit.id = 'ot_02';
    await visit.run('agency', {'action': 'none'});
    final next = visit.prompts.last;
    expect(next, contains('另有1单制作中'));
    expect(next, contains('岛内点歌本机本周剩余0/1次，费用计入日常消费参考。'));
    expect(next, isNot(matches('之后几天|抓紧|pending_song')));
    expect(visit.calls, 2);
    expect(await visit.db.query('media_orders'), isEmpty);
  });

  test(
    'only agency receives a soft App preference, no extra decision request',
    () async {
      visit.cue = '现在比较想探索。';
      await visit.run('agency', {'action': 'none'});
      expect(visit.prompts.single, contains(visit.cue));
      visit.id = 'ot_02';
      await visit.run('visit', _speech);
      expect(visit.prompts.last, isNot(contains(visit.cue)));
      expect(visit.calls, 2);
    },
  );

  test(
    'a current timed island outing takes priority over the bedtime cue',
    () async {
      final now = visit.now.millisecondsSinceEpoch;
      visit.cue = '回当前住处休息。';
      await visit.db.insert('island_sessions', {
        'ref': 'time_dsh_bedtime',
        'fish': _name,
        'binding': _binding,
        'epoch': (await visit.service.current())!['epoch'],
        'begin_ms': now - 1000,
        'end_ms': now + 120000,
        'duration_ms': 0,
        'aim': '看展',
        'destination': '广场',
      });
      await visit.run('agency', {'action': 'none'});
      expect(visit.prompts.single, isNot(contains(visit.cue)));
      expect(visit.calls, 1);
    },
  );

  for (final fresh in [false, true]) {
    test(
      'a turn does not wait for a wallet request, rate available=$fresh',
      () async {
        await visit.db.delete('island_coin_days');
        visit.wallet = {
          'ok': true,
          'topic': '我的',
          if (fresh) 'yuan_per_coin': '0.02',
        };
        const item = {'do': 'act', 'go': '海边', 'what': '买小面包'};
        const walk = {'do': 'look', 'go': '镜湖'};
        visit.packet = [
          {
            'isle': {
              'ask': {
                'type': 'plan',
                'offers': [
                  {...item, 'price_coin': 1},
                ],
              },
            },
          },
        ];
        await visit.run('agency', {
          'phone': _dm,
          'plan': {
            'stops': [item, walk],
          },
        });
        expect(visit.sent.single, {
          'phone': _dm,
          'plan': {
            'stops': [item, walk],
          },
        });
        expect(visit.paths, ['turns', visit.id]);
        expect(visit.calls, 1);
        final p = await visit.service.current();
        expect(p!['coinRateDay'], isNull);
        expect(p['coinRateMissing'], true);
        expect(p['coinRateEstimate'], '0.004');
      },
    );
  }

  test('a low reference preserves every paid stop, walk and DM', () async {
    await visit.store.configure(_name, 1, islandQuotas);
    const a = {'do': 'act', 'go': '海边', 'what': '买可颂'};
    const b = {'do': 'act', 'go': '港口', 'what': '喝茶'};
    const walk = {'do': 'look', 'go': '镜湖'};
    visit.packet = [
      {
        'isle': {
          'ask': {
            'type': 'plan',
            'offers': [
              {...a, 'coin': 1},
              {...b, 'coin': 1},
            ],
          },
        },
      },
    ];
    await visit.run('agency', {
      'phone': _dm,
      'plan': {
        'stops': [a, b, walk],
      },
    });
    expect(visit.sent, [
      {
        'phone': _dm,
        'plan': {
          'stops': [a, b, walk],
        },
      },
    ]);
    expect(visit.calls, 1);
  });

  test(
    'no reference preserves messages, new and previously published images',
    () async {
      await visit.store.configure(_name, 0, islandQuotas);
      const old = {'do': 'post', 'photo': 'al_08', 'text': '天晴'};
      await visit.run('jingyu', {
        'phone': [_dm],
        'jy': [_new, old],
      });
      expect(visit.sent, [
        {
          'phone': [_dm],
          'jy': [_new, old],
        },
      ]);
      expect(await visit.db.query('media_orders'), isEmpty);
      expect(await visit.db.query('island_coin_orders'), hasLength(1));
    },
  );

  test('plain text visit answers stay text rather than a new action', () async {
    visit.plain = true;
    await visit.run('visit', {'text': '没关系，明天见。'});
    expect(visit.sent, ['没关系，明天见。']);
  });

  test(
    'all forbidden yields a local refusal without a network write',
    () async {
      await visit.run('jingyu', {
        'jy': [_avatar],
      });
      expect(visit.modelAnswers.single['blocked'], true);
      expect(visit.sent, isEmpty);
      expect(visit.paths, ['turns']);
    },
  );

  test(
    'changed body cannot switch the approved action to a forbidden one',
    () async {
      visit.override = {
        'world': {'do': 'buy_land'},
      };
      await visit.run('agency', {
        'world': {'do': 'walk', 'to': '码头'},
      });
      expect(visit.sent, isEmpty);
      expect(visit.results, [409]);
    },
  );

  test(
    'official normalization is not overridden by a stale destination draft',
    () async {
      visit.override = {
        'world': {'do': 'walk', 'to': 'B-0012', 'how': '开车'},
      };
      await visit.run('agency', {
        'world': {'do': 'walk', 'to': 'B-12', 'how': '开车'},
      });
      expect(visit.sent, [visit.override]);
      expect(visit.results, [200]);
    },
  );
  test('a duplicate answer cannot create another generation', () async {
    final order = {
      ..._speech,
      'act': {'kind': 'photo'},
    };
    await visit.run('visit', order);
    try {
      await visit.run('visit', order);
    } on IslandError {
      // The host can also reject the redelivered turn before generation.
    }
    expect(visit.sent, [order]);
    expect(await visit.db.query('media_orders'), hasLength(1));
  });

  const photo = {
    ..._speech,
    'act': {'kind': 'photo'},
  };
  const restart = {'error': 'TOWN_RESTARTING', 'retry_after': 3};
  test('explicit restart reuses just one turn and media reservation', () async {
    visit.ackStatus = 503;
    visit.ack = restart;
    await visit.run('visit', photo);
    await visit.run('visit', photo);
    visit.ackStatus = 200;
    visit.ack = {'ok': true};
    await visit.run('visit', photo);
    await visit.run('visit', photo);
    expect(visit.results, [503, 503, 200, 409]);
    expect(visit.sent, [photo, photo, photo]);
    expect(await visit.db.query('island_dsh_effects'), hasLength(1));
    expect(await visit.db.query('media_orders'), hasLength(1));
    expect((await visit.db.query('island_decisions')).single['state'], '已交回合');
  });

  for (final (why, body) in <(String, _Row)>[
    ('unknown 503', {}),
    ('stale', {...restart, 'stale': true}),
    ('accepted', {...restart, 'accepted': true}),
    (
      'receipt',
      {
        ...restart,
        'receipt': {'ok': true},
      },
    ),
    ('different answer', restart),
    ('expired', restart),
    ('settled', restart),
  ]) {
    test('a $why reply cannot authorize a second delivery', () async {
      visit.ackStatus = 503;
      visit.ack = body;
      await visit.run('visit', photo);
      if (why == 'expired') {
        visit.now = visit.now.add(const Duration(minutes: 2));
      } else if (why == 'settled') {
        await visit.db.update('island_dsh_effects', {'phase': 'confirmed'});
      }
      visit.ackStatus = 200;
      visit.ack = {'ok': true};
      await visit.run('visit', why == 'different answer' ? _speech : photo);
      expect(visit.sent, [photo]);
      expect(visit.results, [503, 409]);
      expect(await visit.db.query('media_orders'), hasLength(1));
    });
  }

  test(
    'a lost reply is not retried or reported as a successful photo',
    () async {
      final order = {
        ..._speech,
        'act': {'kind': 'photo'},
      };
      visit.fail = true;
      try {
        await visit.run('visit', order);
      } on IslandError {
        // The transport may surface the original failure to DSH.
      } on http.ClientException {
        // Local simulation of a connection lost after dispatch.
      }
      expect(visit.sent, [order]);
      final effects = await visit.db.query('island_dsh_effects');
      expect(effects.single['phase'], 'pending');
    },
  );

  test(
    'no active response may be fabricated without a real polled turn',
    () async {
      visit.poll = false;
      await expectLater(
        visit.run('visit', _speech),
        throwsA(isA<IslandError>()),
      );
      expect(visit.paths, isEmpty);
      expect(visit.sent, isEmpty);
    },
  );

  test('cancellation stops even a valid polled model request', () async {
    visit.abort = true;
    await expectLater(visit.run('visit', _speech), throwsA(isA<IslandError>()));
    expect(visit.paths, isEmpty);
  });

  test(
    'switching autonomy off then on discards the already-running decision',
    () async {
      visit.switchInModel = true;
      await expectLater(
        visit.run('visit', _speech),
        throwsA(isA<IslandError>()),
      );
      expect(visit.sent, isEmpty);
      expect(await visit.db.query('island_dsh_effects'), isEmpty);
    },
  );
  test(
    'disabled autonomy prevents a response even if a host requests active mode',
    () async {
      await visit.store.autonomy(_name, false);
      await expectLater(
        visit.run('visit', _speech),
        throwsA(isA<IslandError>()),
      );
      expect(visit.sent, isEmpty);
      expect(visit.calls, 0);
    },
  );
  test('expired turns never reserve or send', () async {
    visit.deadline = -1;
    try {
      await visit.run('visit', {
        ..._speech,
        'act': {'kind': 'photo'},
      });
    } on IslandError {
      // A stale turn can be rejected prior to model invocation.
    }
    expect(visit.sent, isEmpty);
    expect(await visit.db.query('media_orders'), isEmpty);
  });
}
