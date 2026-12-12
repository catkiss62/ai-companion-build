// The island fixtures reproduce the public DSH turnLoop / pullAtStart lifecycle
// and AstrBot's startup probe. All HTTP, storage, model and clock inputs are local.
import 'dart:async';
import 'dart:convert';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

http.Response json(Map map, {int status = 200, Map<String, String>? headers}) =>
    http.Response.bytes(
      utf8.encode(jsonEncode(map)),
      status,
      headers: headers ?? {},
    );

void main() {
  late Database db;
  late IslandService island;
  late DateTime now;
  late String nonce;
  late List<http.Request> calls;
  late List<String> models;
  late Future<http.Response> Function() page;
  late Future<http.Response> Function(http.Request) answer;
  Completer<void>? started, unblock, visited;
  late bool awake;
  bool failRules = false, failModel = false;
  String? credential;
  Iterable<http.Request> sent(String path) =>
      calls.where((r) => r.url.pathSegments.last == path);
  void advance(int seconds) {
    now = now.add(Duration(seconds: seconds));
  }

  Future<Duration> poll({bool continuous = true, IslandService? target}) =>
      (target ?? island).pollOnce(
        awake: () async => awake,
        suggestion: () async => '',
        continuous: continuous,
      );
  Future<Map> stats() => island.receiverDiagnostics('fishA');
  Map turn({
    String id = 'route_1',
    String kind = 'agency',
    int duration = 95,
  }) => {
    'kind': kind,
    'turn_id': id,
    'deadline': now.millisecondsSinceEpoch / 1000 + duration,
    'packet': {
      if (kind == 'agency')
        'isle': {
          'static': 'abc123',
          'within_s': 120,
          'ask': {'type': 'plan', 'stops': 8},
        },
      'reply': {'format': kind == 'visit' ? 'text' : 'json', 'max_chars': 800},
      'messages': [
        {'role': 'user', 'content': '今天可以去 B-0421 看书。'},
      ],
    },
  };

  IslandService engine() => IslandService(
    store: IslandStore(open: () async => db),
    clock: () => now,
    readCredential: () async => credential,
    writeCredential: (v) async {
      credential = v;
    },
    eraseCredential: () async {
      credential = null;
    },
    client: IslandClient(
      clock: () => now,
      open: () => MockClient((r) async {
        calls.add(r);
        switch (r.url.pathSegments.last) {
          case 'status':
            return json({
              'fish_id': 'fishA',
              'outside_state': 'in_town',
              'isle': {'here': true, 'open': true},
            });
          case 'turns':
            return page();
          case 'agency':
            return json({'ok': true});
          case 'static':
            if (failRules) return http.Response('', 404);
            return json({
              'version': 'abc123',
              'blocks': {
                'rules': '书店开放。',
                'verbs': ['walk', 'look'],
              },
            });
          case 'visit_1':
            if (visited != null && !visited!.isCompleted) visited!.complete();
            return json({'ok': true});
          default:
            if (r.url.pathSegments.last.startsWith('route_')) return answer(r);
            throw StateError(r.url.path);
        }
      }),
    ),
    decide:
        ({
          required messages,
          required lane,
          required cancelled,
          window,
          fixedHigh = false,
        }) async {
          models.add(lane);
          if (failModel) throw const IslandError('fbo_test');
          if (lane == 'fishbowl_game') return {'text': '跟'};
          if (lane == 'fishbowl_visit') return {'text': '你好'};
          if (started != null && !started!.isCompleted) started!.complete();
          if (unblock != null) await unblock!.future;
          return {
            'action': 'none',
            'plan': {
              'stops': [
                {'go': 'B-0421', 'do': 'look', 'stay': 20},
              ],
            },
          };
        },
  );

  setUp(() async {
    sqfliteFfiInit();
    now = DateTime.utc(2026, 12, 12, 10);
    awake = true;
    failRules = false;
    failModel = false;
    credential = null;
    started = unblock = visited = null;
    models = [];
    calls = [];
    page = () async => json({'turns': []});
    answer = (_) async => json({'ok': true});
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 1,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    island = engine();
    await island.bind('fbo_unit');
    nonce = (await island.current())!['binding'] as String;
    await island.enable(nonce, true);
    await island.setAutonomous(nonce, true);
  });
  tearDown(() async {
    if (unblock != null && !unblock!.isCompleted) unblock!.complete();
    await island.receiver.drain().timeout(const Duration(seconds: 3));
    await db.close();
  });

  test(
    'initial probe before asking; normal poll, short failure, long reconnect, no competing listener',
    () async {
      await poll();
      await island.receiver.drain();
      expect(calls.map((r) => r.url.pathSegments.last), [
        'status',
        'static',
        'turns',
        'agency',
      ]);
      expect(sent('turns').first.url.queryParameters, {
        'wait': '1',
        'kinds': 'activity,jingyu:10',
      });
      await poll(target: engine());
      expect(sent('turns'), hasLength(1));
      await poll();
      expect(sent('turns').last.url.queryParameters['wait'], '25');
      for (final gap in [3, 61]) {
        page = () async => http.Response('', 503);
        expect(await poll(), const Duration(seconds: 3));
        expect((await stats())['problem'], 'gateway');
        advance(gap);
        page = () async => json({'turns': []});
        await poll();
        await island.receiver.drain();
        expect(sent('turns').last.url.queryParameters['wait'], '1');
        expect(sent('agency').length, gap == 3 ? 1 : 2);
      }
      final s = await stats();
      expect(s['problem'], '');
      expect(s['reconnects'], 2);
      expect(s['lastStage'], 'poll');
      expect(s['lastError'], 'gateway');
      expect(s['empty'], 4);
      expect((await island.decisions(nonce)).single['state'], '已恢复');
      expect(models, isEmpty);
    },
  );

  test(
    'success after failed first probe still wakes once, and pause stays offline',
    () async {
      awake = false;
      await poll();
      expect(sent('turns'), isEmpty);
      awake = true;
      page = () async => http.Response('busy', 502);
      await poll();
      expect(sent('agency'), isEmpty);
      advance(4);
      page = () async => json({'turns': []});
      await poll();
      await island.receiver.drain();
      expect(sent('agency'), hasLength(1));
      await island.setAutonomous(nonce, false);
      await poll();
      expect(sent('turns'), hasLength(2));
    },
  );

  test(
    '429 cooldown is progressive, honors larger delay, resets only after a valid poll',
    () async {
      page = () async =>
          json({'error': 'rate_limited', 'retry_after': 5}, status: 429);
      for (final wait in [5, 10, 20, 40, 60, 60]) {
        await poll();
        final s = await stats();
        expect(s['problem'], 'limit');
        expect(s['retrySeconds'], wait);
        final before = sent('turns').length;
        advance(wait - 1);
        await island.client.read(IslandRead.status, 'fbo_unit');
        await poll();
        expect(sent('turns'), hasLength(before));
        advance(1);
      }
      page = () async => json({'turns': []});
      await poll();
      await island.receiver.drain();
      page = () async =>
          json({'ok': false, 'code': 'TOWN_RATE_LIMITED', 'retry_after': 1.1});
      await poll();
      expect((await stats())['retrySeconds'], 5);
      advance(5);
      page = () async => json(
        {'ok': false, 'code': 'TOWN_RATE_LIMITED', 'retry_after': 8.1},
        headers: {'Retry-After': '68'},
      );
      await poll();
      expect((await stats())['retrySeconds'], 68);
    },
  );
  test(
    'fractional body-only and HTTP header-only limits are both respected',
    () async {
      for (final n in [14, 49]) {
        page = () async => json(
          {
            'ok': false,
            'code': 'rate_limited',
            if (n == 14) 'retry_after': 13.2,
          },
          status: 429,
          headers: {if (n == 49) 'Retry-After': '49'},
        );
        await expectLater(
          island.client.turns('fbo_test'),
          throwsA(
            isA<IslandError>().having(
              (e) => e.retryAfter?.inSeconds,
              'retry',
              n,
            ),
          ),
        );
      }
    },
  );
  test(
    'two failed turns polls use the official backup even when unrelated status succeeds',
    () async {
      page = () async => throw http.ClientException('private host ipv6');
      for (var n = 0; n < 2; n++) {
        await poll();
        await island.client.read(IslandRead.status, 'fbo_unit');
        advance(3);
      }
      page = () async => json({'turns': []});
      await poll();
      expect(sent('turns').map((r) => r.url.host), [
        'api.fishbowltown.com',
        'api.fishbowltown.com',
        'fishbowltown.com',
      ]);
      advance(601);
      await poll();
      expect(sent('turns').last.url.host, 'api.fishbowltown.com');
    },
  );
  test(
    'slow agency work does not block next poll or independent visit; redelivery cannot double invoke',
    () async {
      started = Completer();
      unblock = Completer();
      visited = Completer();
      final route = turn();
      page = () async => json({
        'turns': [route],
      });
      await poll().timeout(const Duration(seconds: 3));
      await started!.future.timeout(const Duration(seconds: 3));
      expect((await db.query('island_claims')).single['owner'], isNotEmpty);
      advance(10);
      page = () async => json({
        'turns': [route, turn(id: 'visit_1', kind: 'visit'), route],
      });
      await poll();
      await visited!.future.timeout(const Duration(seconds: 3));
      expect(sent('route_1'), isEmpty);
      expect(sent('agency'), isEmpty);
      unblock!.complete();
      await island.receiver.drain();
      await poll();
      await island.receiver.drain();
      expect(sent('route_1'), hasLength(1));
      expect(sent('visit_1'), hasLength(1));
      expect(models, ['fishbowl_agency', 'fishbowl_visit']);
      final s = await stats();
      expect(s['answered'], 2);
      expect(s['skipped'], greaterThanOrEqualTo(4));
      expect(s['inflight'], 0);
    },
  );
  test(
    'stale turn, malformed packets and unknown codes never leak content to receiver diagnostics',
    () async {
      page = () async => json({'fish_id': 'private', 'turns': []});
      await poll();
      expect((await stats())['problem'], 'stale');
      advance(3);
      page = () async => json({
        'turns': [
          {'turn_id': 'secret', 'packet': {}},
          turn(duration: -5),
        ],
      });
      await poll();
      await island.receiver.drain();
      expect((await stats())['malformed'], 1);
      expect((await stats())['expired'], 1);
      page = () async =>
          json({'error': 'fbo_unit', 'text': 'private'}, status: 401);
      await poll();
      final s = await stats();
      expect(s['problem'], 'auth');
      expect(s['retrySeconds'], 600);
      expect(
        jsonEncode(s),
        isNot(matches(r'secret|private|fbo_|route_1|fishA|B-0421')),
      );
      expect(models, isEmpty);
      expect(sent('agency'), isEmpty);
    },
  );
  test(
    'replay preserves staged decision and visible failure stage after a lost answer',
    () async {
      final route = turn();
      page = () async => json({
        'turns': [route],
      });
      answer = (_) async => throw http.ClientException('disconnected');
      await expectLater(poll(continuous: false), throwsA(isA<IslandError>()));
      expect((await stats())['lastStage'], 'answer');
      answer = (_) async => json({'ok': true, 'reason': '计划一站也没收下：B-0421 去不了'});
      advance(10);
      await poll(continuous: false);
      expect((await island.decisions(nonce)).single['state'], '未办成');
      expect(sent('route_1').first.body, sent('route_1').last.body);
      expect((await stats())['replays'], 1);
      expect(models, hasLength(1));
    },
  );

  test(
    'DSH prefix skips network when static is absent; explicit valid unavailable guide still permits free sightseeing',
    () async {
      await db.delete('island_guide');
      calls.clear();
      failRules = true;
      final route = turn();
      final isle = route['packet']['isle'] as Map;
      isle.remove('static');
      isle['version'] = 'v1';
      page = () async => json({
        'turns': [route, turn(id: 'visit_1', kind: 'visit')],
      });
      await poll();
      await island.receiver.drain();
      expect(sent('static'), isEmpty);
      expect(sent('route_1'), hasLength(1));
      expect(sent('visit_1'), hasLength(1));
      page = () async => json({
        'turns': [turn(id: 'route_2')],
      });
      await poll();
      await island.receiver.drain();
      expect(sent('static'), hasLength(1));
      expect(sent('route_2'), hasLength(1));
      expect((await stats())['lastStage'], 'read');
    },
  );

  test(
    'new lease owner recovers a crashed claim, not a different epoch',
    () async {
      final epoch = (await island.store.profile('fishA'))['epoch'] as int;
      for (final i in [0, 1]) {
        await db.insert('island_claims', {
          'fish': 'fishA',
          'turn': 'route_$i',
          'owner': 'dead',
          'attempts': 1,
          'expires': now.millisecondsSinceEpoch + 50000,
          'epoch': epoch - i,
        });
      }
      page = () async => json({
        'turns': [turn(id: 'route_0'), turn()],
      });
      await poll();
      await island.receiver.drain();
      expect(models, hasLength(1));
      expect(sent('route_0'), hasLength(1));
      expect(sent('route_1'), isEmpty);
    },
  );

  test(
    'DSH #56b marks prior automatic game moves as platform actions; successful poll retains independent model error',
    () async {
      final game = turn(id: 'route_game', kind: 'game');
      game['packet']['reply'] = {'format': 'text', 'max_chars': 4};
      game['packet']['missed'] = [
        {'cause': 'timeout', 'purpose': 'play', 'seq': 4, 'move': 'pass'},
        {'cause': 'invalid', 'purpose': 'play', 'seq': 6, 'move': ''},
      ];
      page = () async => json({
        'turns': [game, turn()],
      });
      failModel = true;
      await poll();
      await island.receiver.drain();
      page = () async => json({'turns': []});
      await poll();
      await island.receiver.drain();
      final s = await stats();
      expect(s['lastStage'], 'model');
      expect(s['problem'], '');
      expect(s['errors'], 2);
      expect(s['platformMoves'], 2);
      expect(
        (await island.decisions(nonce)).any((m) => m['title'] == '岛上游戏 · 平台代打'),
        isTrue,
      );
    },
  );
}
