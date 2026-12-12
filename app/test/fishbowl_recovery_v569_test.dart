import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  const fish = 'fish_abc';
  const token = 'fbo_unit';
  const unavailable = {'ok': false, 'code': 'unavailable', 'do': 'walk'};
  const limited = {'ok': false, 'code': 'rate_limited', 'retry_after': 8.1};
  const ready = {
    'fish_id': fish,
    'outside_state': 'ready',
    'isle': {'open': true, 'here': true},
  };
  late Database db;
  late IslandService service;
  late IslandClient client;
  late String nonce;
  late DateTime now;
  late bool cancel;
  late List<String> paths;
  late List<Map> actions;
  late Future<http.Response> Function() look;
  late Future<http.Response> Function() act;
  late Map status, settings;
  http.Response reply(
    Map answer, {
    int httpStatus = 200,
    Map<String, String> headers = const {},
  }) => http.Response.bytes(
    utf8.encode(jsonEncode(answer)),
    httpStatus,
    headers: headers,
  );
  Future<String> walk([String id = 'chat-1']) => service.moveIsland(
    nonce,
    'walk',
    '去镜湖',
    '镜湖',
    messageId: id,
    cancelled: () async => cancel,
  );
  Future<String> phase() async =>
      (await db.query('island_wishes')).single['phase'] as String;
  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 7,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    now = DateTime.utc(2026, 12, 13);
    cancel = false;
    paths = [];
    actions = [];
    status = ready;
    settings = {
      'fish_id': fish,
      'settings': {'paused': false},
    };
    look = () async =>
        reply({'ok': true, 'topic': '我的', 'fish_id': fish, 'text': '在家'});
    act = () async => reply(unavailable);
    String? credential;
    client = IslandClient(
      clock: () => now,
      open: () => MockClient((req) async {
        final path = req.url.pathSegments.last;
        paths.add(path);
        switch (path) {
          case 'status':
            return reply(status);
          case 'settings':
            expect(req.body, '{}');
            return reply(settings);
          case 'static':
            return reply({
              'version': 'v1',
              'blocks': {
                'rules': ['规矩'],
                'verbs': '散步',
              },
            });
          case 'act':
            actions.add(jsonDecode(req.body));
            return act();
          case 'look':
            expect(jsonDecode(req.body)['read']['topic'], '我的');
            return look();
          case 'read':
            return reply(limited);
          case 'receipts':
            return reply({'receipts': []});
          default:
            throw StateError(path);
        }
      }),
    );
    service = IslandService(
      store: IslandStore(open: () async => db),
      client: client,
      clock: () => now,
      writeCredential: (s) async {
        credential = s;
      },
      readCredential: () async => credential,
      eraseCredential: () async {
        credential = null;
      },
    );
    await service.bind(token);
    nonce = (await service.current())!['binding'] as String;
    await service.enable(nonce, true);
    await service.setAutonomous(nonce, true);
    paths.clear();
  });
  tearDown(() async => db.close());

  test('200 unavailable checks 我的 before exactly one identical walk', () async {
    act = () async => reply(
      actions.length == 1
          ? unavailable
          : {
              'ok': true,
              'do': 'walk',
              'ref': actions.last['ref'],
              'code': 'queued',
              'receipt': {'receipt_id': 'r_1', 'state': 'queued'},
            },
    );
    expect(await walk(), contains('还没确认到达'));
    expect(paths, ['status', 'act', 'look', 'status', 'settings', 'act']);
    expect(actions.first, actions.last);
    expect(actions.first['world'], {'do': 'walk', 'to': '镜湖'});
    expect(await phase(), 'walking');
    await walk();
    expect(actions, hasLength(2));
  });
  test(
    'unavailable twice leaves uncertain, background checks receipts only',
    () async {
      expect(await walk(), contains('还没确认'));
      expect(await phase(), 'uncertain');
      expect(actions.first, actions.last);
      now = now.add(const Duration(minutes: 2));
      await service.retryIslandWish();
      expect(paths.last, 'receipts');
      expect(actions, hasLength(2));
      expect(await phase(), 'uncertain');
    },
  );
  test(
    'limit after a connection loss never closes an unconfirmed walk',
    () async {
      act = () async {
        if (actions.length == 1) throw http.ClientException('disconnected');
        return reply(limited);
      };
      expect(await walk(), contains('即时行动'));
      expect(await phase(), 'uncertain');
      expect(actions, hasLength(2));
    },
  );
  test('throttled look cannot authorize a second write', () async {
    look = () async => reply(limited);
    expect(await walk(), contains('私聊查岛'));
    expect(await phase(), 'uncertain');
    expect(actions, hasLength(1));
  });
  for (final scenario in [
    'stale',
    'wrong fish',
    'status fish changed',
    'website pause',
    'wrong settings',
    'rebound',
    'paused',
    'cancel',
    'local off',
    'expired',
  ]) {
    test('recovery aborts on $scenario', () async {
      look = () async {
        switch (scenario) {
          case 'stale':
            return reply({'ok': true}, headers: {'X-Town-Stale': '1'});
          case 'wrong fish':
            return reply({'ok': true, 'fish_id': 'another'});
          case 'status fish changed':
            status = {...ready, 'fish_id': 'another'};
          case 'website pause':
            settings = {
              'settings': {'paused': true},
            };
          case 'wrong settings':
            settings = {...settings, 'fish_id': 'another'};
          case 'rebound':
            await service.bind('fbo_new');
          case 'paused':
            status = {...ready, 'outside_state': 'paused'};
          case 'cancel':
            cancel = true;
          case 'local off':
            await service.setAutonomous(nonce, false);
          case 'expired':
            now = now.add(const Duration(hours: 3));
        }
        return reply({'ok': true, 'topic': '我的'});
      };
      await walk();
      expect(paths, contains('look'));
      expect(actions, hasLength(1));
    });
  }
  test(
    'an unavailable reply with foreign ref never authorizes recovery',
    () async {
      act = () async => reply({...unavailable, 'ref': 'wrong'});
      await walk();
      expect(paths, ['status', 'act']);
      expect(await phase(), 'uncertain');
    },
  );
  test('long gateway restart cannot cause an early repeat', () async {
    act = () async =>
        reply({'error': 'TOWN_RESTARTING', 'retry_after': 40}, httpStatus: 503);
    await walk();
    expect(await phase(), 'uncertain');
    expect(paths, ['status', 'act']);
  });
  test('an explicit business refusal is terminal', () async {
    act = () async => reply({'ok': false, 'code': 'day_cap', 'text': '今日额度已满'});
    expect(await walk(), contains('今日额度已满'));
    expect(paths, ['status', 'act']);
    expect(await phase(), 'closed');
  });
  test(
    '200 quotas isolate look, read, act and never block status or other bindings',
    () async {
      look = () async => reply(limited, headers: {'Retry-After': '12'});
      act = () async => reply(limited);
      Matcher limit(String endpoint, int seconds) => throwsA(
        isA<IslandError>()
            .having((e) => e.status, 'status', 200)
            .having((e) => e.message, 'message', contains(endpoint))
            .having((e) => e.retryAfter?.inSeconds, 'delay', seconds),
      );
      await expectLater(client.look(token, '我的'), limit('私聊查岛', 12));
      await expectLater(
        client.turnLook(token, 'ot_1', '我的'),
        limit('回合内查岛', 9),
      );
      await expectLater(client.walk(token, '镜湖', 'walk1'), limit('即时行动', 9));
      now = now.add(const Duration(seconds: 4));
      await expectLater(client.look(token, '我的'), limit('私聊查岛', 8));
      await expectLater(
        client.turnLook(token, 'ot_2', '我的'),
        limit('回合内查岛', 5),
      );
      await expectLater(client.walk(token, '镜湖', 'walk2'), limit('即时行动', 5));
      expect(paths, ['look', 'read', 'act']);
      await client.read(IslandRead.status, token);
      look = () async => reply({'ok': true});
      await client.look('fbo_other', '我的');
      now = now.add(const Duration(seconds: 8));
      await client.look(token, '我的');
      expect(paths, ['look', 'read', 'act', 'status', 'look', 'look']);
    },
  );
  test(
    '429 is not an isle/act business quota or an unavailable retry',
    () async {
      act = () async =>
          reply({'error': 'rate_limited', 'retry_after': 5}, httpStatus: 429);
      final replyText = await walk();
      expect(replyText, contains('HTTP 429'));
      expect(replyText, contains('5 秒'));
      expect(replyText, isNot(contains('即时行动')));
      expect(paths, ['status', 'act']);
    },
  );
}
