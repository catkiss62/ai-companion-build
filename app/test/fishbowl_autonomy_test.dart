import 'dart:convert';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_stories.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

// DSH polling, turn execution and reservation cases live in the host, wire
// and ledger suites. Keep story delivery and prior-version state checks here.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Database db;
  late IslandService service;
  late IslandStore store;
  late DateTime now;
  const nonce = 'offline';
  final lanes = <String>[];
  final responses = <Map<String, dynamic>>[];
  setUp(() async {
    now = DateTime.utc(2026, 12, 12, 7);
    lanes.clear();
    responses.clear();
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
    await store.save('f1', {'id': 'f1', 'name': '雨点'}, now);
    service = IslandService(
      store: store,
      clock: () => now,
      client: IslandClient(open: () => throw StateError('offline fixture')),
      readCredential: () async =>
          jsonEncode({'id': 'f1', 'nonce': nonce, 'token': 'fbo_test'}),
      writeCredential: (_) async {},
      eraseCredential: () async {},
      decide:
          ({
            required lane,
            required messages,
            required cancelled,
            window,
            fixedHigh = false,
          }) async {
            lanes.add(lane);
            expect(lane, 'fishbowl_event_share');
            expect(messages.first['content'], contains('JSON'));
            expect(jsonEncode(messages), isNot(contains('fbo_test')));
            if (responses.isEmpty) throw const IslandError('model unavailable');
            return responses.removeAt(0);
          },
    );
  });
  test(
    'one failing story cannot block another, spin or lose the original event',
    () async {
      await service.enable(nonce, true);
      final main = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(main.closeForTesting);
      final stories = IslandStories(main, service: service);
      for (var n = 1; n <= 2; n++) {
        await db.insert('island_stories', {
          'fish': 'f1',
          'rid': 'event:visit:$n',
          'at': now.millisecondsSinceEpoch - n,
          'kind': 'visit',
          'detail': '书店见闻$n',
        });
      }
      final fence = (await main.captureBrainWorkFence())!;
      final first = (await stories.offer(now))!;
      expect(await stories.share(first, now, fence), isNull);
      expect(await stories.share(first, now, fence), isNull);
      expect(lanes.where((l) => l == 'fishbowl_event_share'), hasLength(1));
      final second = (await stories.offer(now))!;
      expect(first.id, isNot(second.id));
      responses.add({'share': false});
      expect(await stories.share(second, now, fence), isNull);
      for (final mins in [2, 10, 30]) {
        expect(await stories.offer(now), isNull);
        now = now.add(Duration(minutes: mins));
        final retry = (await stories.offer(now))!;
        expect(retry.id, first.id);
        if (mins == 2) responses.add({'bad': true});
        expect(await stories.share(retry, now, fence), isNull);
      }
      now = now.add(const Duration(hours: 1));
      expect(await stories.offer(now), isNull);
      expect(
        await db.query('island_stories', where: 'shared=-1 AND memory=0'),
        hasLength(2),
      );
      expect(await db.query('island_report_attempts'), isEmpty);
    },
  );
  test(
    'a confirmed island event is recalled and shared once across a restart, independent of ordinary contact quota',
    () async {
      // Only daytime stories can win nomination. This fixture calls share
      // directly. The pre-wake rejection is covered in island_share_quality.
      now = now.copyWith(hour: 12);
      await service.enable(nonce, true);
      final main = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(main.closeForTesting);
      final stories = IslandStories(main, service: service);
      await db.insert('island_stories', {
        'fish': 'f1',
        'rid': 'event:visit:1',
        'at': now.millisecondsSinceEpoch,
        'kind': 'visit',
        'detail': '在岛上的书店讨论了推理小说',
      });
      final sql = await main.database;
      expect(
        await sql.query(
          'memory_items',
          where: 'source=?',
          whereArgs: ['fishbowl:f1:event:visit:1'],
        ),
        isEmpty,
      );
      final story = (await stories.offer(now))!;
      final fence = (await main.captureBrainWorkFence())!;
      responses.add({'share': true, 'rich': true, 'text': '岛上那家书店居然也有推理小说。'});
      expect(await stories.share(story, now, fence), isNotNull);
      await db.update('island_stories', {'shared': 0});
      expect(await stories.share(story, now, fence), isNull);
      expect(
        await sql.query('messages', where: 'id=?', whereArgs: [story.id]),
        hasLength(1),
      );
      expect(
        await sql.query(
          'proactive_history',
          where: 'decision=?',
          whereArgs: ['sent'],
        ),
        isEmpty,
      );
      expect(await stories.offer(now), isNull);
    },
  );
  test(
    'upgrade from +562 preserves a bound fish, decimal budget and disabled sync without going online',
    () async {
      final former = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      try {
        await former.execute(
          'CREATE TABLE fish(id TEXT PRIMARY KEY,status TEXT NOT NULL,synced INTEGER NOT NULL,enabled INTEGER NOT NULL,cents INTEGER NOT NULL,quotas TEXT NOT NULL)',
        );
        await former.insert('fish', {
          'id': 'f_existing',
          'status': '{"id":"f_existing","name":"丶浅浅"}',
          'synced': 17,
          'enabled': 0,
          'cents': 150,
          'quotas': '{}',
        });
        await IslandStore.upgrade(former, 2, 3);
        // This fixture deliberately stops at v3, before the v12 coin ledger.
        final existing = await IslandStore(
          open: () async => former,
        ).profile('f_existing', withBudget: false);
        expect(existing['name'], '丶浅浅');
        expect(existing['cents'], 150);
        expect(existing['enabled'], false);
        expect(existing['autonomous'], false);
      } finally {
        await former.close();
      }
    },
  );
  test(
    'legacy ambiguous dispatched gift persists across a stop and only its own receipt can settle it',
    () async {
      await service.enable(nonce, true);
      await db.insert('island_turns', {
        'fish': 'f1',
        'turn': 'maybe',
        'answer': '{}',
        'expires': now.millisecondsSinceEpoch + 10000,
        'done': 0,
        'sent': 1,
      });
      await db.insert('island_spend_holds', {
        'fish': 'f1',
        'turn': 'maybe',
        'day': '2026-12-12',
        'micros': 50000,
      });
      await service.enable(nonce, false);
      expect(await store.heldMicros('f1'), 50000);
      for (final id in ['other', 'f1']) {
        await store.settleHold('f1', 'maybe', {
          'fish_id': id,
          'action': 'gift',
          'ok': false,
          'spent_yuan': '0.00',
        });
        expect(await store.heldMicros('f1'), id == 'f1' ? 0 : 50000);
      }
    },
  );
}
