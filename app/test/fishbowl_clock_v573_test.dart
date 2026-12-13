// Android timer, restore and pause boundaries. The official runner owns polls.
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
  group('DSH session clock and website pause', () {
    late DateTime now;
    late Database db;
    late IslandService service;
    late int epoch;
    late bool paused, stale, legacy;
    final wire = <String>[];
    const nonce = 'n';
    setUp(() async {
      sqfliteFfiInit();
      now = morning;
      paused = stale = legacy = false;
      wire.clear();
      db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          singleInstance: false,
          version: 13,
          onCreate: (d, _) => IslandStore.create(d),
        ),
      );
      final store = IslandStore(open: () async => db);
      await store.save('fishA', {'state': 'in_town', 'id': 'fishA'}, now);
      await store.setEnabled('fishA', true);
      await store.autonomy('fishA', true);
      epoch = (await store.profile('fishA', withBudget: false))['epoch'];
      service = IslandService(
        store: store,
        clock: () => now,
        readCredential: () async =>
            jsonEncode({'id': 'fishA', 'nonce': nonce, 'token': 'dummy'}),
        writeCredential: (_) async {},
        eraseCredential: () async {},
        client: IslandClient(
          open: () => MockClient((request) async {
            final path = request.url.pathSegments.last;
            wire.add(path);
            expect(path, anyOf('settings', 'status'));
            return http.Response(
              jsonEncode({
                'ok': true,
                'fish_id': 'fishA',
                if (path == 'settings' && !legacy)
                  'settings': {'paused': paused}
                else
                  'outside_state': paused ? 'paused' : 'in_town',
              }),
              200,
              headers: {if (stale) 'x-town-stale': '1'},
            );
          }),
        ),
      );
    });
    tearDown(() async => db.close());

    Future<String> start({bool fixed = false, DateTime? when}) =>
        service.changeIslandSession(
          nonce,
          'start',
          messageId: 'm',
          cancelled: () async => false,
          startAt: when,
          endAt: fixed ? now.add(const Duration(minutes: 1)) : null,
          minutes: fixed ? null : 1,
          aim: '去书店',
        );
    Future<Future<bool> Function()> online() async {
      final guard = (await service.acquireDshLease(nonce, epoch, 'active'))!;
      await service.recordDshPoll('fishA', epoch, status: 200);
      return guard;
    }

    Future<IslandSession?> tick() =>
        service.tickIslandSession(online: service.dshOnline);

    test(
      'sleeping checks stay local, a website pause ends online time immediately',
      () async {
        await service.checkActivityPause();
        expect(wire, isEmpty);
        final guard = await online();
        paused = true;
        await service.checkActivityPause();
        expect(wire, ['settings']);
        expect(await guard(), isTrue);
        expect(service.dshOnline, isFalse);
        expect(await start(), contains('暂停'));
        expect(await db.query('island_wishes'), isEmpty);
      },
    );

    test(
      'timed aim survives pause, stale settings cannot authorize resume',
      () async {
        await start();
        await online();
        final before = (await tick())!;
        paused = true;
        await service.checkActivityPause();
        expect((await service.readActiveSession())?.paused, isTrue);
        paused = false;
        stale = true;
        await service.checkActivityPause();
        expect(await service.sessionActive(), isFalse);
        stale = false;
        legacy = true;
        await service.checkActivityPause();
        expect(await service.sessionActive(), isTrue);
        await online();
        expect((await tick())?.ref, before.ref);
        expect(
          (await db.query('island_wishes')).single['phase'],
          'dsh_pending',
        );
        expect(wire, ['settings', 'settings', 'settings']);
      },
    );

    test('a delayed appointment has no effect before opening time', () async {
      final open = now.add(const Duration(minutes: 20));
      await start(when: open);
      await online();
      expect(await tick(), isNull);
      expect(await db.query('island_wishes'), isEmpty);
      now = open;
      await online();
      expect((await tick())!.online(now.millisecondsSinceEpoch), isTrue);
      expect(await db.query('island_wishes'), hasLength(1));
    });

    for (final fixed in [true, false]) {
      test(
        'a long poll at the exact boundary cannot revive a window fixed=$fixed',
        () async {
          await start(fixed: fixed);
          await online();
          await tick();
          for (var i = 0; i < 11; i++) {
            now = now.add(const Duration(seconds: 5));
            await service.acquireDshLease(nonce, epoch, 'active');
            if (i == 4) {
              await service.recordDshPoll('fishA', epoch, status: 200);
            }
            expect(await tick(), isNotNull);
          }
          now = now.add(const Duration(seconds: 5));
          expect(await service.readActiveSession(), isNull);
          await service.recordDshPoll('fishA', epoch, status: 200);
          expect(await tick(), isNull);
          expect(await service.readActiveSession(), isNull);
          expect((await db.query('island_wishes')).single['phase'], 'closed');
          expect(wire, isEmpty);
        },
      );
    }
  });
}
