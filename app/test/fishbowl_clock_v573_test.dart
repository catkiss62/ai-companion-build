// Receiver integration with the same independent poll, heartbeat and private
// wish steps as Android. Clock, HTTP, model and SQLite stay local.
import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_time_request.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  final morning = DateTime.utc(2026, 12, 13, 2);
  IslandTimeRequest? parse(String text) =>
      IslandTimeRequest.parse(text, morning);
  test('a delay is never silently used as immediate play time', () {
    for (final phrase in [
      '过半小时去鱼缸岛玩',
      '30分钟后到鱼缸岛广场集合',
      '30分钟后帮我去鱼缸岛看看',
      '鱼缸岛先等半小时再出门',
      '半小时后再去鱼缸岛',
      '等半小时上鱼缸岛',
    ]) {
      final t = parse(phrase);
      expect(t?.action, 'start', reason: phrase);
      expect(
        t?.start,
        morning.add(const Duration(minutes: 30)),
        reason: phrase,
      );
      expect(t?.minutes, 15, reason: phrase);
    }
    expect(parse('去鱼缸岛玩半小时')!.minutes, 30);
    expect(parse('去鱼缸岛玩半小时')!.start, isNull);
    for (final s in [
      '如果过半小时去鱼缸岛呢',
      '不要过半小时去鱼缸岛',
      '一小时后去鱼缸岛玩半小时',
      '过半小时把鱼缸岛的活动安排好',
    ]) {
      expect(parse(s)?.action, isNot('start'), reason: s);
    }
  });
  test('inherit the first evening only for a compatible bare end clock', () {
    for (final s in ['今晚8点到10点去鱼缸岛玩', '今晚八点去鱼缸岛玩，十点回来']) {
      final t = parse(s)!;
      expect(t.start, DateTime.utc(2026, 12, 13, 12));
      expect(t.end, DateTime.utc(2026, 12, 13, 14));
    }
    expect(parse('明晚8点到9点去鱼缸岛')!.end, DateTime.utc(2026, 12, 14, 13));
    expect(parse('今晚11点玩鱼缸岛到1点')!.end, DateTime.utc(2026, 12, 13, 17));
    expect(
      parse('12月31日23:30去鱼缸岛跨年到1月1日01:00')!.end,
      DateTime.utc(2026, 12, 31, 17),
    );
    expect(parse('今晚8点去鱼缸岛到明天上午9点')!.action, 'clarify');
  });
  group('timed and ordinary receiver', () {
    late DateTime now;
    late Database db;
    late IslandService service;
    late String nonce;
    late List<String> wire;
    late int decisions;
    late bool paused, legacy, stale;
    late String seat;
    late Future<List<Map>> Function() page;
    late Future<void> Function() statusHook;
    void advance(int seconds) => now = now.add(Duration(seconds: seconds));
    Map turn([int seconds = 95]) => {
      'kind': 'agency',
      'turn_id': 'trip_1',
      'deadline': now.millisecondsSinceEpoch / 1000 + seconds,
      'packet': {
        'isle': {
          'within_s': 120,
          'ask': {'type': 'plan', 'stops': 8},
        },
        'reply': {'format': 'json', 'max_chars': 800},
        'messages': [
          {'role': 'user', 'content': '有一家书店 B-0421。'},
        ],
      },
    };
    setUp(() async {
      sqfliteFfiInit();
      now = morning;
      wire = [];
      decisions = 0;
      paused = false;
      legacy = false;
      stale = false;
      seat = 'in_town';
      page = () async => [];
      statusHook = () async {};
      db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          singleInstance: false,
          version: 1,
          onCreate: (d, _) => IslandStore.create(d),
        ),
      );
      String? credential;
      service = IslandService(
        store: IslandStore(open: () async => db),
        clock: () => now,
        readCredential: () async => credential,
        writeCredential: (c) async {
          credential = c;
        },
        eraseCredential: () async {
          credential = null;
        },
        client: IslandClient(
          clock: () => now,
          open: () => MockClient((req) async {
            final path = req.url.pathSegments.last;
            wire.add(path);
            http.Response ok(Map m) => http.Response.bytes(
              utf8.encode(jsonEncode(m)),
              200,
              headers: {if (stale && path == 'settings') 'x-town-stale': '1'},
            );
            switch (path) {
              case 'settings':
                expect(jsonDecode(req.body), isEmpty);
                return ok({
                  'fish_id': 'fishA',
                  'outside_state': seat,
                  if (!legacy) 'settings': {'paused': paused},
                });
              case 'status':
                await statusHook();
                return ok({
                  'fish_id': 'fishA',
                  'outside_state': seat,
                  'isle': {'open': true, 'here': true},
                });
              case 'turns':
                return ok({'turns': await page()});
              case 'static':
                return ok({
                  'version': 'abc123',
                  'blocks': {
                    'rules': '书店营业。',
                    'verbs': ['look'],
                  },
                });
              case 'receipts':
                return ok({'receipts': []});
              case 'agency':
              case 'trip_1':
                return ok({'ok': true});
              default:
                throw StateError(path);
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
              decisions++;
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
      await service.bind('fbo_unit');
      nonce = (await service.current())!['binding'] as String;
      await service.enable(nonce, true);
      await service.setAutonomous(nonce, true);
      wire.clear();
    });
    tearDown(() async {
      await service.receiver.drain();
      await db.close();
    });
    Future<void> start({bool fixed = false}) async {
      await service.changeIslandSession(
        nonce,
        'start',
        messageId: 's1',
        aim: '去书店',
        destination: 'B-0421',
        minutes: fixed ? null : 1,
        endAt: fixed ? now.add(const Duration(minutes: 1)) : null,
        cancelled: () async => false,
      );
    }

    Future<void> poll({bool day = false}) async {
      await service.pollOnce(
        awake: () async {
          final s = await service.readActiveSession();
          return s == null ? day : !s.paused;
        },
        allowStartup: () async => await service.readActiveSession() == null,
        continuous: true,
        suggestion: () async => '',
      );
      await service.receiver.drain();
    }

    Future<void> tick() async {
      final session = await service.tickIslandSession(
        online: service.receiver.online,
      );
      if (await service.receiverCanAsk()) {
        await service.retryIslandWish(sessionRef: session?.ref);
      }
    }

    test(
      'local pause blocks a new chat request until verified resume',
      () async {
        await service.store.save('fishA', {
          'state': 'in_town',
          'websitePaused': true,
        }, now);
        final result = await service.moveIsland(
          nonce,
          'go',
          '去书店',
          '',
          messageId: 'm',
          cancelled: () async => false,
        );
        expect(result, contains('暂停'));
        expect(wire, isEmpty);
        expect(await db.query('island_wishes'), isEmpty);
      },
    );

    test(
      'ordinary online pause prevents submitted turns, sleeping checks stay local',
      () async {
        await service.checkActivityPause();
        await poll();
        expect(wire, isEmpty);
        await poll(day: true);
        paused = true;
        seat = 'paused';
        advance(60);
        await service.checkActivityPause();
        page = () async => [turn()];
        await poll(day: true);
        expect(decisions, 0);
        expect(wire, isNot(contains('trip_1')));
        expect(await service.receiverCanAsk(), false);
      },
    );
    test(
      'first scheduled window checks before any use, then resumes once',
      () async {
        await start();
        paused = true;
        seat = 'paused';
        page = () async => [turn()];
        await poll();
        await tick();
        expect(decisions, 0);
        expect(wire, isNot(contains('turns')));
        expect((await service.readActiveSession())!.elapsed, 0);
        paused = false;
        seat = 'in_town';
        advance(60);
        await service.checkActivityPause();
        page = () async => [];
        await poll();
        await tick();
        for (var i = 0; i < 5; i++) {
          advance(5);
          await tick();
          await poll();
        }
        expect(wire.where((p) => p == 'agency'), hasLength(1));
        expect(wire.where((p) => p == 'settings').length, lessThanOrEqualTo(3));
      },
    );
    test(
      'a pause learned from status preserves the unsent timed wish',
      () async {
        await start();
        await poll();
        statusHook = () async {
          paused = true;
          seat = 'paused';
        };
        await tick();
        final before = (await db.query('island_wishes')).single;
        expect(before['phase'], isNot('closed'));
        expect(wire, isNot(contains('agency')));
        expect((await service.readActiveSession())!.paused, isTrue);
        statusHook = () async {};
        paused = false;
        seat = 'in_town';
        advance(61);
        await service.checkActivityPause();
        await poll();
        await tick();
        final after = (await db.query('island_wishes')).single;
        expect(after['ref'], before['ref']);
        expect(after['phase'], 'asked');
        expect(wire.where((p) => p == 'agency'), hasLength(1));
      },
    );
    test(
      'a newly scheduled window while a daytime poll is in flight is checked',
      () async {
        await poll(day: true);
        page = () async {
          await start();
          paused = true;
          seat = 'paused';
          return [turn()];
        };
        await poll(day: true);
        await tick();
        expect(decisions, 0);
        expect(wire.where((v) => v == 'agency'), hasLength(1));
      },
    );
    test(
      'stale settings cannot authorize a window, but a legacy status can',
      () async {
        await start();
        stale = true;
        await poll();
        await tick();
        expect(wire, isNot(contains('agency')));
        stale = false;
        legacy = true;
        advance(65);
        await poll();
        await tick();
        expect(wire.where((v) => v == 'agency'), hasLength(1));
      },
    );
    for (final fixed in [true, false]) {
      test(
        'long GET at exact boundary never revives ended window fixed=$fixed',
        () async {
          await start(fixed: fixed);
          await poll();
          await tick();
          for (var i = 0; i < 2; i++) {
            page = () async {
              for (var j = 0; j < 5; j++) {
                advance(5);
                await tick();
              }
              return [];
            };
            await poll();
          }
          page = () async {
            advance(5);
            await tick();
            advance(5);
            return [];
          };
          await poll();
          expect(await service.readActiveSession(), isNull);
          await tick();
          advance(15);
          await tick();
          page = () async => [turn()];
          await poll();
          expect(await service.readActiveSession(), isNull);
          expect(decisions, 0);
          expect(wire.where((p) => p == 'agency'), hasLength(1));
        },
      );
    }
    test(
      'first decision expires during local claim, startup remains available',
      () async {
        var checks = 0;
        page = () async => [turn(4)];
        await service.pollOnce(
          awake: () async {
            if (++checks == 3) {
              await Future<void>.delayed(const Duration(milliseconds: 1150));
            }
            return true;
          },
          continuous: true,
          suggestion: () async => '',
        );
        await service.receiver.drain();
        page = () async => [];
        advance(25);
        await poll(day: true);
        advance(25);
        await poll(day: true);
        expect(decisions, 0);
        expect(wire.where((p) => p == 'agency'), hasLength(1));
      },
    );
  });
}
