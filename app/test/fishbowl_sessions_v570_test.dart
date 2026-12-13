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
  late IslandService service;
  late IslandStore store;
  late DateTime now;
  late bool paused;
  late int requests;
  Future<bool> alive() async => false;
  final begin = DateTime.utc(2026, 12, 31, 15, 30);
  final end = DateTime.utc(2026, 12, 31, 17);
  Future<String> book() => service.changeIslandSession(
    'n',
    'start',
    messageId: 'new-year',
    cancelled: alive,
    startAt: begin,
    endAt: end,
    aim: '在广场跨年',
    destination: '广场',
  );
  Future<String> play([int minutes = 15]) => service.changeIslandSession(
    'n',
    'start',
    messageId: 'play',
    cancelled: alive,
    minutes: minutes,
    aim: '去找朋友玩',
  );
  Future<IslandSession?> tick([bool online = true]) async {
    final epoch = (await store.profile('f', withBudget: false))['epoch'] as int;
    await service.acquireDshLease('n', epoch, online ? 'active' : 'sync');
    if (online) await service.recordDshPoll('f', epoch, status: 200);
    return service.tickIslandSession(online: online);
  }

  setUp(() async {
    paused = false;
    requests = 0;
    now = begin.subtract(const Duration(hours: 2));
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 9,
        onCreate: (d, _) => IslandStore.create(d),
      ),
    );
    store = IslandStore(open: () async => db);
    await store.save('f', {'id': 'f', 'state': 'ready'}, now);
    await store.setEnabled('f', true);
    await store.autonomy('f', true);
    service = IslandService(
      client: IslandClient(
        open: () => MockClient((r) async {
          requests++;
          if (r.url.pathSegments.last == 'status') {
            return http.Response(
              jsonEncode({
                'ok': true,
                'fish_id': 'f',
                'outside_state': paused ? 'paused' : 'ready',
                'piggy_yuan': '1.00',
                'today_town_spend_yuan': '0.00',
              }),
              200,
            );
          }
          expect(r.url.pathSegments.last, 'settings');
          return http.Response(
            jsonEncode({
              'ok': true,
              'fish_id': 'f',
              'settings': {'paused': paused},
            }),
            200,
          );
        }),
      ),
      store: store,
      clock: () => now,
      readCredential: () async =>
          jsonEncode({'nonce': 'n', 'id': 'f', 'token': 'stub'}),
      writeCredential: (_) async {},
      eraseCredential: () async {},
    );
  });
  tearDown(() async => db.close());

  test(
    'first turn at the opening instant gets one goal, persists after arrival, not after midnight deadline',
    () async {
      expect(await book(), startsWith('已预约'));
      expect(await tick(), isNull);
      expect(await service.readActiveSession(), isNull);
      now = begin;
      final session = (await service.readActiveSession())!;
      await Future.wait([tick(), tick()]);
      final wish = (await db.query('island_wishes')).single;
      expect(wish['ref'], session.ref);
      expect(wish['phase'], 'dsh_pending');
      await db.rawUpdate(
        "UPDATE island_wishes SET phase='closed',receipt='receipt-1',result='已完成'",
      );
      expect((await tick())!.arrived, false);
      await db.rawUpdate('UPDATE island_sessions SET arrived=1');
      now = DateTime.utc(2026, 12, 31, 16, 45);
      expect((await service.readActiveSession())?.aim, contains('跨年'));
      expect((await db.query('island_wishes')).single['phase'], 'closed');
      expect((await tick())!.arrived, true);
      now = end;
      expect(await service.sessionActive(), false);
      expect(await tick(), isNull);
      expect(await service.readActiveSession(), isNull);
      expect(requests, 0);
    },
  );

  test(
    'effective time excludes gaps and pauses, at zero no new turn even between ticks',
    () async {
      await play(1);
      await tick(false);
      now = now.add(const Duration(minutes: 3));
      expect((await tick())!.elapsed, 0);
      now = now.add(const Duration(seconds: 10));
      expect((await tick())!.elapsed, 10000);
      now = now.add(const Duration(minutes: 1));
      expect((await tick())!.elapsed, 10000);
      paused = true;
      await service.checkActivityPause();
      expect(await service.sessionActive(), false);
      expect(await tick(), isNull);
      expect(
        (await service.islandSession('n'))!.phase(now.millisecondsSinceEpoch),
        contains('暂停'),
      );
      now = now.add(const Duration(minutes: 3));
      paused = false;
      await service.checkActivityPause();
      expect((await tick())!.elapsed, 10000);
      for (var i = 0; i < 4; i++) {
        now = now.add(const Duration(seconds: 10));
        await tick();
      }
      now = now.add(const Duration(seconds: 10));
      expect(await service.sessionActive(), false);
      expect(await service.readActiveSession(), isNull);
      expect(await tick(), isNull);
      expect((await db.query('island_sessions')).single['elapsed_ms'], 60000);
      expect(requests, 2);
    },
  );

  test(
    'late or overlapping event never starts and absolute six-hour limit survives extension',
    () async {
      await book();
      final duplicate = await book();
      expect(duplicate, startsWith('已预约'));
      expect(await play(180), contains('已有活动'));
      expect(
        await service.changeIslandSession(
          'n',
          'extend',
          minutes: 271,
          messageId: 'extend1',
          cancelled: alive,
        ),
        contains('6 小时'),
      );
      for (var i = 0; i < 2; i++) {
        await service.changeIslandSession(
          'n',
          'extend',
          minutes: 30,
          messageId: 'extend2',
          cancelled: alive,
        );
      }
      expect(
        (await service.islandSession('n'))!.end,
        end.add(const Duration(minutes: 30)).millisecondsSinceEpoch,
      );
      now = end.add(const Duration(hours: 1));
      expect(await tick(), isNull);
      expect(await db.query('island_wishes'), isEmpty);
    },
  );

  test(
    'explicit target required with two events, stopping one preserves the other',
    () async {
      await book();
      await play();
      final a = (await tick())!;
      expect((await service.scheduledSessions('n')), hasLength(2));
      expect(
        await service.changeIslandSession(
          'n',
          'stop',
          messageId: 'stop',
          cancelled: alive,
        ),
        contains('多场'),
      );
      expect(
        await service.changeIslandSession(
          'n',
          'stop',
          messageId: 'stop-now',
          cancelled: alive,
          expectedRef: a.ref,
        ),
        startsWith('已结束'),
      );
      expect(await service.sessionActive(), false);
      expect((await service.scheduledSessions('n')).single.aim, contains('跨年'));
      expect((await db.query('island_wishes')).single['phase'], 'closed');
      expect(
        await service.changeIslandSession(
          'n',
          'stop',
          messageId: 'stop-now',
          cancelled: alive,
          expectedRef: a.ref,
        ),
        startsWith('已结束'),
      );
      expect((await service.scheduledSessions('n')).single.aim, contains('跨年'));
    },
  );

  test(
    'budget changes preserve free activities, restore and autonomy revoke them permanently',
    () async {
      await service.synchronizeLineage('first');
      await book();
      await play();
      await tick();
      final epoch = (await store.profile('f'))['epoch'];
      await store.configure('f', 100, islandQuotas);
      expect((await store.profile('f'))['epoch'], epoch);
      await store.configure('f', 0, islandQuotas);
      expect((await service.scheduledSessions('n')), hasLength(2));
      expect((await service.readActiveSession())?.aim, contains('去找朋友玩'));
      await service.synchronizeLineage('second');
      expect(await service.sessionActive(), false);
      expect(await service.readActiveSession(), isNull);
      now = begin;
      expect(await tick(), isNull);
      await service.changeIslandSession(
        'n',
        'start',
        minutes: 10,
        messageId: 'new',
        cancelled: alive,
        aim: '逛街',
      );
      expect(await service.sessionActive(), true);
      await store.autonomy('f', false);
      await store.autonomy('f', true);
      expect(await service.sessionActive(), false);
    },
  );
  test(
    'resuming the website rechecks a paused status for the same fish',
    () async {
      await play();
      await store.save('f', {
        'id': 'f',
        'state': 'paused',
        'websitePaused': true,
      }, now);
      expect(await service.sessionActive(), false);
      await service.checkActivityPause();
      expect(requests, 2);
      expect(await service.sessionActive(), true);
    },
  );

  test('ordinary outings keep names and destinations intact', () async {
    final result = await service.changeIslandSession(
      'n',
      'start',
      messageId: 'ordinary',
      cancelled: alive,
      aim: '去看看朋友开店的地方',
      destination: 'P-19',
      minutes: 20,
    );
    expect(result, startsWith('已开启'));
    final session = await tick();
    expect(session?.destination, 'P-19');
    expect(session?.aim, '去看看朋友开店的地方');
  });

  test('a pre-DSH scheduled row never creates a new island request', () async {
    await book();
    await db.rawUpdate("UPDATE island_sessions SET ref='time_legacy'");
    now = begin;
    expect(await tick(), isNull);
    expect(await service.readActiveSession(), isNull);
    expect(await db.query('island_wishes'), isEmpty);
    await book();
    expect(await db.query('island_sessions'), hasLength(1));
  });
}
