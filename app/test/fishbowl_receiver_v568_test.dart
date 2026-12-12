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
  late Future<http.Response> Function() agency;
  late Future<http.Response> Function(http.Request) answer;
  Completer<void>? started, unblock, visited;
  late bool awake, paused;
  late String seat;
  late bool staleStatus;
  late int statusCooldown;
  final prompts = <String, String>{};
  bool failRules = false, failModel = false;
  String? credential;
  Iterable<http.Request> sent(String path) =>
      calls.where((r) => r.url.pathSegments.last == path);
  void advance(int seconds) {
    now = now.add(Duration(seconds: seconds));
  }

  Future<Duration> poll({
    bool continuous = true,
    IslandService? target,
    Future<bool> Function()? allowStartup,
  }) => (target ?? island).pollOnce(
    awake: () async => awake,
    allowStartup: allowStartup,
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
          case 'settings':
            return json({
              'fish_id': 'fishA',
              'settings': {'paused': paused},
            });
          case 'status':
            if (statusCooldown > 0) {
              return json(
                {'error': 'TOWN_RESTARTING'},
                status: 503,
                headers: {'Retry-After': '$statusCooldown'},
              );
            }
            return json({
              'fish_id': 'fishA',
              'outside_state': seat,
              if (staleStatus) 'piggy_stale': true,
              'isle': {'here': true, 'open': true},
            });
          case 'turns':
            return page();
          case 'agency':
            return agency();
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
          prompts[lane] = jsonEncode(messages);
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
    paused = false;
    seat = 'in_town';
    staleStatus = false;
    statusCooldown = 0;
    prompts.clear();
    failRules = false;
    failModel = false;
    credential = null;
    started = unblock = visited = null;
    models = [];
    calls = [];
    page = () async => json({'turns': []});
    agency = () async => json({'ok': true});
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

  group('v572 receiver recovery', () {
    test('an expired decision cannot consume the one startup pull', () async {
      page = () async => json({
        'turns': [turn(duration: 2)],
      });
      await poll();
      await island.receiver.drain();
      page = () async => json({'turns': []});
      for (var n = 0; n < 4; n++) {
        advance(25);
        await poll();
        await island.receiver.drain();
      }
      expect(sent('route_1'), isEmpty);
      expect(models, isEmpty);
      expect((await stats())['expired'], 1);
      expect(sent('agency'), hasLength(1));
    });

    test('valid agency in an expired batch wins over startup', () async {
      page = () async => json({
        'turns': [turn(duration: 1), turn(id: 'route_live')],
      });
      await poll();
      await island.receiver.drain();
      page = () async => json({'turns': []});
      advance(1);
      await poll();
      await island.receiver.drain();
      expect(sent('route_1'), isEmpty);
      expect(sent('route_live'), hasLength(1));
      expect(sent('agency'), isEmpty);
    });

    for (final interrupted in [false, true]) {
      test(
        '503 server wait outlives poll owner, interrupted=$interrupted',
        () async {
          page = () async {
            if (interrupted) awake = false;
            return json(
              {'error': 'TOWN_RESTARTING'},
              status: 503,
              headers: {'Retry-After': '120'},
            );
          };
          await poll();
          await island.receiver.drain();
          final next = engine();
          awake = true;
          page = () async => json({'turns': []});
          advance(49);
          await poll(target: next, allowStartup: () async => false);
          expect(sent('turns'), hasLength(1));
          advance(70);
          await poll(target: next, allowStartup: () async => false);
          expect(sent('turns'), hasLength(1));
          advance(1);
          await poll(target: next, allowStartup: () async => false);
          await next.receiver.drain();
          expect(sent('turns'), hasLength(2));
          expect(sent('agency'), isEmpty);
        },
      );
    }

    test(
      'unpause with no connection permits only a read probe until verified',
      () async {
        await island.store.save('fishA', {
          'id': 'fishA',
          'websitePaused': true,
          'state': 'paused',
        }, now);
        seat = 'not_connected';
        staleStatus = true;
        await island.checkActivityPause();
        await poll();
        expect(sent('turns'), isEmpty);
        staleStatus = false;
        await island.checkActivityPause();
        page = () async => json({
          'turns': [turn()],
        });
        await poll();
        await island.receiver.drain();
        expect(sent('turns').single.url.queryParameters['wait'], '1');
        expect(island.receiver.online, isFalse);
        expect(await island.receiverCanAsk(), isFalse);
        expect(models, isEmpty);
        // The settings read is POST /settings with an empty object.
        for (final request in calls.where((r) => r.method == 'POST')) {
          expect(request.url.pathSegments.last, 'settings');
          expect(jsonDecode(request.body), isEmpty);
        }
        advance(15);
        seat = 'ready';
        page = () async => json({'turns': []});
        await poll();
        await island.receiver.drain();
        expect(sent('turns'), hasLength(2));
        expect(sent('agency'), hasLength(1));
        expect(await island.receiverCanAsk(), isTrue);
      },
    );
    test(
      'first binding without website settings follows the ordinary handshake',
      () async {
        await island.store.save('fishA', {
          'id': 'fishA',
          'state': 'not_connected',
        }, now);
        calls.clear();
        await poll();
        await island.receiver.drain();
        expect(sent('turns'), hasLength(1));
        expect(sent('settings'), isEmpty);
        expect(sent('agency'), hasLength(1));
        expect(await island.receiverCanAsk(), isTrue);
      },
    );

    test(
      'a reloaded not_connected status still verifies the probe and honors 503',
      () async {
        // A regular full refresh replaces the whole status map.
        await island.store.save('fishA', {
          'id': 'fishA',
          'state': 'not_connected',
          'websitePaused': false,
        }, now);
        page = () async => json({
          'turns': [turn()],
        });
        statusCooldown = 61;
        await poll();
        await island.receiver.drain();
        expect(sent('turns'), hasLength(1));
        expect(models, isEmpty);
        expect(island.receiver.online, isFalse);
        advance(60);
        statusCooldown = 0;
        await poll();
        expect(sent('turns'), hasLength(1));
        advance(1);
        await poll();
        await island.receiver.drain();
        expect(sent('turns'), hasLength(2));
        expect(models, hasLength(1));
        expect(sent('route_1'), hasLength(1));
        expect(sent('agency'), isEmpty);
      },
    );

    test(
      'website paused during the reconnect probe cannot start work',
      () async {
        await island.store.save('fishA', {
          'id': 'fishA',
          'state': 'paused',
          'websitePaused': true,
        }, now);
        seat = 'not_connected';
        await island.checkActivityPause();
        page = () async {
          paused = true;
          seat = 'ready';
          return json({
            'turns': [turn()],
          });
        };
        await poll();
        await island.receiver.drain();
        expect(sent('turns'), hasLength(1));
        // The settings read is POST /settings with an empty object.
        for (final request in calls.where((r) => r.method == 'POST')) {
          expect(request.url.pathSegments.last, 'settings');
          expect(jsonDecode(request.body), isEmpty);
        }
        expect(models, isEmpty);
        expect(await island.receiverCanAsk(), isFalse);
      },
    );

    test(
      'retry same answer through three short 503s without extra decisions',
      () async {
        page = () async => json({
          'turns': [turn(duration: 25)],
        });
        var n = 0;
        answer = (r) async => ++n <= 3
            ? json({'error': 'TOWN_RESTARTING', 'retry_after': 1}, status: 503)
            : json({'ok': true});
        await poll();
        await island.receiver.drain().timeout(const Duration(seconds: 10));
        expect(models, hasLength(1));
        expect(sent('route_1'), hasLength(4));
        expect(sent('route_1').map((r) => r.body).toSet(), hasLength(1));
        expect((await stats())['answered'], 1);
        expect(sent('agency'), isEmpty);
      },
    );
    test(
      'a late retry or revoked receiver does not submit after gateway failure',
      () async {
        page = () async => json({
          'turns': [turn(duration: 25)],
        });
        answer = (r) async {
          awake = false;
          return json({
            'error': 'TOWN_RESTARTING',
            'retry_after': 1,
          }, status: 503);
        };
        await poll();
        await island.receiver.drain();
        expect(sent('route_1'), hasLength(1));
        expect(models, hasLength(1));
      },
    );
    test(
      'cached town reference applies to agency but not to non-agency turns',
      () async {
        await db.update('island_guide', {'body': '静态规则不属于座位题'});
        final visit = turn(id: 'visit_1', kind: 'visit');
        page = () async => json({
          'turns': [turn(), visit],
        });
        await poll();
        await island.receiver.drain();
        expect(prompts['fishbowl_agency'], contains('静态规则不属于座位题'));
        expect(prompts['fishbowl_visit'], isNot(contains('静态规则不属于座位题')));
        for (final text in prompts.values) {
          expect(text, contains('只交朋友'));
          expect(text, contains('勿透露'));
          expect(text, contains('今天可以去'));
        }
      },
    );
  });

  group('v571 receiver and activity boundaries', () {
    Future<IslandSession> openSession() async {
      await island.changeIslandSession(
        nonce,
        'start',
        messageId: 'start',
        aim: '去书店',
        destination: 'B-0421',
        minutes: 15,
        cancelled: () async => false,
      );
      return (await island.tickIslandSession(online: true))!;
    }

    Future<void> stopSession(IslandSession event) async {
      await island.changeIslandSession(
        nonce,
        'stop',
        expectedRef: event.ref,
        messageId: 'stop',
        cancelled: () async => false,
      );
    }

    test(
      'paused session cannot be picked up as a normal background wish during long poll',
      () async {
        await poll(allowStartup: () async => false);
        await island.receiver.drain();
        expect(sent('agency'), isEmpty);
        await openSession();
        paused = true;
        await island.checkActivityPause();
        expect((await island.readActiveSession())!.paused, isTrue);
        // The local socket is still open. Neither a plain follow-up nor
        // one with the correct activity ID may bypass the website pause.
        expect(island.receiver.canAsk, isTrue);
        expect(await island.receiverCanAsk(), isFalse);
        expect(await island.tickIslandSession(online: true), isNull);
        await island.retryIslandWish();
        await island.retryIslandWish(
          sessionRef: (await island.readActiveSession())!.ref,
        );
        expect(sent('agency'), isEmpty);
        expect((await db.query('island_wishes')).single['phase'], 'pending');
      },
    );
    test(
      'old decision after arrival must not be replayed after session was stopped',
      () async {
        final event = await openSession();
        // The trip is already complete. Later decisions have no open wish.
        await db.rawUpdate(
          "UPDATE island_wishes SET phase='closed',receipt='receipt-1',result='已完成'",
        );
        await db.rawUpdate('UPDATE island_sessions SET arrived=1');
        expect(await island.islandIntention(nonce), contains(event.ref));
        final route = turn();
        page = () async => json({
          'turns': [route],
        });
        answer = (_) async => throw http.ClientException('disconnected');
        await expectLater(poll(continuous: false), throwsA(isA<IslandError>()));
        expect(sent('route_1'), hasLength(1));
        expect(sent('route_1').single.body, isNot(contains(event.ref)));
        expect(jsonEncode(await stats()), isNot(contains(event.ref)));
        await stopSession(event);
        expect(await island.sessionActive(), isFalse);
        answer = (_) async => json({'ok': true});
        advance(10);
        await poll(continuous: false, target: engine());
        expect(sent('route_1'), hasLength(1));
        page = () async => json({
          'turns': [turn(id: 'route_free')],
        });
        await poll(continuous: false);
        expect(sent('route_free'), hasLength(1));
      },
    );
    test(
      'long decision must not be submitted under an expired receiver lease',
      () async {
        final route = turn();
        page = () async => json({
          'turns': [route],
        });
        started = Completer<void>();
        unblock = Completer<void>();
        await poll();
        await started!.future.timeout(const Duration(seconds: 2));
        expect(island.receiver.online, isTrue);
        advance(48); // e.g., Android suspended before lease could be renewed
        expect(island.receiver.online, isFalse);
        expect(
          (await db.query('island_poll_lease')).single['until_ms'] as int,
          lessThan(now.millisecondsSinceEpoch),
        );
        unblock!.complete();
        await island.receiver.drain();
        expect(sent('route_1'), isEmpty);
      },
    );
    test(
      'replacement binding cannot pull a decision on an old polling connection',
      () async {
        await poll(allowStartup: () async => false);
        await island.receiver.drain();
        expect(island.receiver.online, isTrue);
        await island.bind('fbo_replace');
        final fresh = (await island.current())!['binding'] as String;
        expect(fresh, isNot(nonce));
        await island.enable(fresh, true);
        await island.setAutonomous(fresh, true);
        await island.changeIslandSession(
          fresh,
          'start',
          messageId: 'new-event',
          aim: '去书店',
          minutes: 15,
          cancelled: () async => false,
        );
        expect(await island.receiverCanAsk(), isFalse);
        final session = await island.tickIslandSession(online: true);
        expect(session!.connected, isFalse);
        await island.retryIslandWish(sessionRef: session.ref);
        expect(
          sent('turns').where(
            (req) => req.headers['Authorization'] == 'Bearer fbo_replace',
          ),
          isEmpty,
        );
        expect(sent('agency'), isEmpty);
        await poll(allowStartup: () async => false);
        await island.receiver.drain();
        expect(await island.receiverCanAsk(), isTrue);
        await island.retryIslandWish(sessionRef: session.ref);
        expect(
          sent('agency').single.headers['Authorization'],
          'Bearer fbo_replace',
        );
      },
    );
    test(
      '429 received as an activity ends must survive the next wake',
      () async {
        page = () async {
          awake = false; // scheduled window ended while the GET was in flight
          return json({
            'error': 'rate_limited',
            'retry_after': 40,
          }, status: 429);
        };
        await poll(allowStartup: () async => false);
        awake = true; // next scheduled window opens
        page = () async => json({'turns': []});
        final resumed = engine();
        advance(15);
        await poll(target: resumed, allowStartup: () async => false);
        expect(sent('turns'), hasLength(1));
        advance(25);
        await poll(target: resumed, allowStartup: () async => false);
        await resumed.receiver.drain();
        expect(sent('turns'), hasLength(2));
      },
    );
    test(
      'a redelivery after 10s must respect the answer Retry-After',
      () async {
        final route = turn();
        page = () async => json({
          'turns': [route],
        });
        answer = (_) async =>
            json({'error': 'rate_limited', 'retry_after': 40}, status: 429);
        await poll();
        await island.receiver.drain();
        expect(sent('route_1'), hasLength(1));
        answer = (_) async => json({'ok': true});
        advance(10);
        await poll();
        await island.receiver.drain();
        expect(sent('route_1'), hasLength(1));
        advance(30);
        await poll();
        await island.receiver.drain();
        expect(sent('route_1'), hasLength(2));
        expect(models, hasLength(1));
      },
    );
    test(
      'the first two ticks after autonomy restart must not charge new session using the old receiver',
      () async {
        await poll(allowStartup: () async => false);
        await island.receiver.drain();
        expect(island.receiver.online, isTrue);
        await island.setAutonomous(nonce, false);
        await island.setAutonomous(nonce, true);
        await island.changeIslandSession(
          nonce,
          'start',
          messageId: 'opening',
          aim: '去书店',
          minutes: 1,
          cancelled: () async => false,
        );
        await island.tickIslandSession(online: island.receiver.online);
        advance(5);
        final session = await island.tickIslandSession(
          online: island.receiver.online,
        );
        expect(session, isNotNull);
        expect(session!.elapsed, 0);
        await poll(allowStartup: () async => false);
        await island.receiver.drain();
        await island.tickIslandSession(online: true);
        advance(5);
        expect((await island.tickIslandSession(online: true))!.elapsed, 5000);
      },
    );
    test(
      'a pause outliving the activity can resume ordinary awake hours',
      () async {
        final event = await openSession();
        paused = true;
        await island.checkActivityPause();
        await stopSession(event);
        await poll();
        expect(sent('turns'), isEmpty);
        paused = false;
        await island.checkActivityPause();
        await poll();
        await island.receiver.drain();
        expect(sent('turns'), hasLength(1));
        expect(sent('agency'), hasLength(1));
      },
    );
    test('a renewed lease cannot revive a suspended model result', () async {
      page = () async => json({
        'turns': [turn()],
      });
      started = Completer<void>();
      unblock = Completer<void>();
      await poll();
      await started!.future.timeout(const Duration(seconds: 2));
      advance(48);
      page = () async => json({'turns': []});
      await poll();
      expect(island.receiver.online, isTrue);
      unblock!.complete();
      await island.receiver.drain();
      expect(sent('route_1'), isEmpty);
    });
    test(
      'a short reconnect gap is excluded even between heartbeat checks',
      () async {
        await poll(allowStartup: () async => false);
        await island.receiver.drain();
        await openSession();
        advance(1);
        page = () async => http.Response('', 503);
        await poll();
        advance(3);
        page = () async => json({'turns': []});
        await poll(allowStartup: () async => false);
        await island.receiver.drain();
        expect((await island.tickIslandSession(online: true))!.elapsed, 0);
        advance(5);
        expect((await island.tickIslandSession(online: true))!.elapsed, 5000);
      },
    );
  });

  group('v570 startup recovery', () {
    Future<void> tick(int seconds) async {
      advance(seconds);
      await poll();
      await island.receiver.drain();
    }

    test(
      'sleep checks stay local and keep the server retry deadline',
      () async {
        Future<bool> scheduled() async => false;
        awake = false;
        expect(await poll(), const Duration(seconds: 30));
        expect(
          await poll(continuous: false, allowStartup: scheduled),
          const Duration(seconds: 30),
        );
        expect(await poll(allowStartup: scheduled), const Duration(seconds: 5));
        expect(sent('turns'), isEmpty);
        awake = true;
        page = () async => json({
          'error': 'TOWN_RATE_LIMITED',
          'retry_after': 40,
        }, status: 429);
        await poll(allowStartup: scheduled);
        awake = false;
        advance(5);
        expect(await poll(allowStartup: scheduled), const Duration(seconds: 5));
        awake = true;
        advance(5);
        await poll(allowStartup: scheduled);
        expect(island.receiver.online, isFalse);
        expect(sent('turns'), hasLength(1));
        advance(30);
        page = () async => json({'turns': []});
        await poll(allowStartup: scheduled);
        await island.receiver.drain();
        expect(sent('turns'), hasLength(2));
        expect(island.receiver.online, isTrue);
      },
    );

    test(
      'activity owns startup, lease expires offline and waits visibly',
      () async {
        expect(island.receiver.online, isFalse);
        await poll(allowStartup: () async => false);
        await island.receiver.drain();
        expect(island.receiver.canAsk, isTrue);
        expect(sent('agency'), isEmpty);
        final resumed = engine();
        expect(await poll(target: resumed), const Duration(seconds: 5));
        expect(resumed.receiver.online, isFalse);
        expect((await island.decisions(nonce)).single['state'], '等待接管');
        advance(46);
        await poll(target: resumed);
        expect(sent('turns'), hasLength(1));
        advance(1);
        expect(island.receiver.online, isFalse);
        await poll(target: resumed, allowStartup: () async => false);
        await resumed.receiver.drain();
        expect(resumed.receiver.online, isTrue);
        expect(sent('turns').last.url.queryParameters['wait'], '1');
        expect((await island.decisions(nonce)).single['state'], '已恢复');
        expect(sent('agency'), isEmpty);
      },
    );

    test(
      'local cooldown ends on a valid poll, not an expired or busy lease',
      () async {
        await db.insert('island_agency_guard', {
          'fish': 'fishA',
          'until_ms': now.millisecondsSinceEpoch + 15000,
        });
        await tick(0);
        await tick(14);
        expect(sent('agency'), isEmpty);
        page = () async => http.Response('', 503);
        await tick(1);
        expect(island.receiver.online, isFalse);
        page = () async => json({'turns': []});
        await tick(3);
        expect(island.receiver.online, isTrue);
        expect(sent('agency'), hasLength(1));
        await tick(65);
        expect(sent('agency'), hasLength(1));
      },
    );

    test(
      'one bounded recovery respects the longer server delay even after sleep',
      () async {
        agency = () async => json({
          'error': 'TOWN_RATE_LIMITED',
          'retry_after': 91,
        }, status: 429);
        await tick(0);
        expect((await island.decisions(nonce)).single['state'], '首轮暂缓');
        await tick(92);
        expect(sent('agency'), hasLength(1));
        await tick(1);
        expect(sent('agency'), hasLength(2));
        expect((await island.decisions(nonce)).single['state'], '未确认');
        await tick(95);
        expect(sent('agency'), hasLength(2));
        expect(island.receiver.online, isTrue);
      },
    );

    test(
      'a decision arriving before deferred startup cancels the extra pull',
      () async {
        agency = () async => http.Response('', 503);
        await tick(0);
        page = () async => json({
          'turns': [turn()],
        });
        await tick(12);
        expect(sent('route_1'), hasLength(1));
        expect(
          (await island.decisions(
            nonce,
          )).singleWhere((r) => r['title'] == '申请岛上首轮')['state'],
          '已收到',
        );
        page = () async => json({'turns': []});
        await tick(48);
        await tick(20);
        expect(sent('agency'), hasLength(1));
      },
    );

    test(
      'a server wake takes priority over local cooldown and normal startup',
      () async {
        await island.islandDecision(
          nonce,
          {'next_wake': 5},
          {'ok': true},
          hint: '',
        );
        await db.update('island_agency_guard', {
          'until_ms': now.millisecondsSinceEpoch + 15000,
        });
        await tick(0);
        await tick(15);
        for (var i = 0; i < 10; i++) {
          await tick(30);
        }
        expect(sent('agency'), isEmpty);
        expect(island.receiver.online, isTrue);
      },
    );

    test(
      'a transient startup failure cannot override a new activity',
      () async {
        agency = () async => http.Response('', 503);
        await tick(0);
        advance(60);
        await poll(allowStartup: () async => false);
        await island.receiver.drain();
        expect(island.receiver.canAsk, isTrue);
        await tick(20);
        expect(sent('agency'), hasLength(1));
      },
    );

    test(
      'short poll failure during launch defers an unsent pull until reconnected',
      () async {
        final entered = Completer<void>(), release = Completer<void>();
        await poll(
          allowStartup: () async {
            if (!entered.isCompleted) entered.complete();
            await release.future;
            return true;
          },
        );
        await entered.future.timeout(const Duration(seconds: 2));
        page = () async => http.Response('', 503);
        await poll();
        release.complete();
        await island.receiver.drain();
        expect(island.receiver.online, isFalse);
        expect(sent('agency'), isEmpty);
        page = () async => json({'turns': []});
        await tick(3);
        expect(island.receiver.canAsk, isTrue);
        expect(sent('agency'), hasLength(1));
      },
    );

    test(
      'HTTP 200 refusal is visible, with no retry for a non-transient error',
      () async {
        agency = () async => json({'ok': false, 'reason': 'paused'});
        await tick(0);
        expect((await island.decisions(nonce)).single['state'], '未确认');
        await tick(30);
        await tick(30);
        expect(island.receiver.online, isTrue);
        expect(sent('agency'), hasLength(1));
      },
    );

    test(
      'new turn arriving inside startup permission check wins the race',
      () async {
        final entered = Completer<void>(), release = Completer<void>();
        await poll(
          allowStartup: () async {
            if (!entered.isCompleted) entered.complete();
            await release.future;
            return true;
          },
        );
        await entered.future.timeout(const Duration(seconds: 2));
        page = () async => json({
          'turns': [turn()],
        });
        await poll();
        release.complete();
        await island.receiver.drain();
        expect(sent('agency'), isEmpty);
        expect(sent('route_1'), hasLength(1));
      },
    );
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
