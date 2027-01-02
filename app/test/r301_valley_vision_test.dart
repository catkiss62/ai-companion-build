import 'dart:async';
import 'dart:io';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/valley/valley_decision_grant.dart'
    show decisionHash;
import 'package:ai_companion_localfirst/core/valley/valley_vision.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'r2996_valley_views_test.dart' show ViewDevice;
import 'valley_fishing_test.dart' show Device, failure;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late Directory dir;
  late Database storage;
  late ViewDevice v;
  late ValleyVision host;
  Future<bool> live() async => true;
  Future<Database> open() => databaseFactoryFfi.openDatabase(
    '${dir.path}/vision.db',
    options: OpenDatabaseOptions(singleInstance: false),
  );

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('valley-look-');
    storage = await open();
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    v = ViewDevice(Device());
    await v.d.bind();
    host = v.host(db, storage);
    await host.enable(await host.access(), live);
  });
  tearDown(() async {
    await storage.close();
    await db.closeForTesting();
    await dir.delete(recursive: true);
  });

  test(
    'V06 excluded substitute never reads the map bytes or submits it',
    () async {
      v.fallback = true;
      final session = await host.session(live);
      await expectLater(
        session.look(
          'scene',
          requestId: 'one',
          focus: '只看 3D',
          allowMapFallback: false,
        ),
        failure('scene_unavailable'),
      );
      expect(v.events, contains('savedViewStamp:scene'));
      expect(v.events, isNot(contains('savedView:scene')));
      expect(v.requests, 0);
      expect(await host.lastStage(), isNull);
      v.fallback = false;
      expect(
        await session.look(
          'scene',
          requestId: 'next',
          focus: '只看 3D',
          allowMapFallback: false,
        ),
        contains('3D 风景'),
      );
      expect(v.requests, 1);
    },
  );

  test(
    'V06 V12 re-check the fetched view even if the 3D stamp was acceptable',
    () async {
      final swapped = ValleyVision(
        db,
        link: v.d.link,
        storage: storage,
        describe: v.describe,
        fetch: (method, view) async {
          if (method == 'savedView') v.fallback = true;
          return v.fetch(method, view);
        },
      );
      final session = await swapped.session(live);
      await expectLater(
        session.look(
          'scene',
          requestId: 'one',
          focus: '风景',
          allowMapFallback: false,
        ),
        failure('changed'),
      );
      expect(v.events, contains('savedView:scene'));
      expect(v.requests, 0);
      expect(session.seen, isFalse);
    },
  );

  test(
    'V12 permission withdrawn during the stamp check prevents the pixel read',
    () async {
      var active = true;
      final revoked = ValleyVision(
        db,
        link: v.d.link,
        storage: storage,
        describe: v.describe,
        fetch: (method, view) async {
          if (method == 'savedViewStamp') active = false;
          return v.fetch(method, view);
        },
      );
      final session = await revoked.session(() async => active);
      await expectLater(
        session.look(
          'scene',
          requestId: 'one',
          focus: '风景',
          allowMapFallback: false,
        ),
        failure('changed'),
      );
      expect(v.events, isNot(contains('savedView:scene')));
      expect(v.requests, 0);
    },
  );

  test(
    'V13 rewritten focus reuses only the current verified observation',
    () async {
      final session = await host.session(live);
      await session.look('scene', requestId: 'one', focus: '风景');
      final reuse = await session.look(
        'scene',
        requestId: 'one',
        focus: '看看风景',
      );
      expect(reuse, contains('未重复'));
      expect(reuse, contains('左上有一片蓝色'));
      expect(v.requests, 1);
      expect(
        session.viewDetails.where((item) => item.contains('蓝色')),
        hasLength(1),
      );
      v.stamps['location'] = '不同地块';
      await expectLater(
        session.look('scene', requestId: 'one', focus: '再看风景'),
        failure('changed'),
      );
      expect(v.requests, 1);
      v.stamps.clear();
      final rows = await storage.query('attempts');
      expect(rows, hasLength(1));
      expect(rows.toString(), isNot(contains('蓝色')));
      expect(rows.toString(), isNot(contains('风景')));
      await storage.close();
      storage = await open();
      final restarted = await v.host(db, storage).session(live);
      final retry = await restarted.look(
        'scene',
        requestId: 'one',
        focus: '再试试',
      );
      expect(retry, contains('未重复'));
      expect(retry, isNot(contains('蓝色')));
      expect(restarted.seen, isFalse);
      expect(v.requests, 1);
      await restarted.look('scene', requestId: 'next', focus: '再试试');
      expect(v.requests, 2);
    },
  );

  test(
    'V13 two sessions race and a late revoked result cannot be reused',
    () async {
      final started = Completer<void>();
      final release = Completer<void>();
      var active = true;
      v.during = () async {
        started.complete();
        await release.future;
      };
      final first = await host.session(() async => active);
      final second = await v.host(db, storage).session(live);
      final inFlight = first.look('scene', requestId: 'one', focus: '风景');
      await started.future;
      final other = await second.look('scene', requestId: 'one', focus: '再核对');
      expect(other, contains('未重复'));
      active = false;
      release.complete();
      await expectLater(inFlight, failure('changed'));
      expect(first.seen, isFalse);
      expect(first.viewDetails, isEmpty);
      expect(second.seen, isFalse);
      expect(v.requests, 1);
      expect(await storage.query('attempts'), hasLength(1));
    },
  );

  test('V13 no second bill after an uncertain timeout', () async {
    final session = await host.session(live);
    v.during = () async => throw TimeoutException('unknown');
    expect(
      await session.look('scene', requestId: 'one', focus: '风景'),
      contains('没有得到有效识图结果'),
    );
    v.during = null;
    expect(
      await session.look('scene', requestId: 'one', focus: '看看风景'),
      contains('未重复'),
    );
    expect(v.requests, 1);
    expect(session.seen, isFalse);
  });

  test(
    'V13 matching legacy receipt survives upgrade and subsequent rephrasing',
    () async {
      final nonce = (await storage.query('permission')).single['nonce'];
      final stamp = await v.fetch('savedViewStamp', 'scene');
      final oldFocus = '风景🐳' * 60;
      await storage.insert('attempts', {
        'key': decisionHash([nonce, 'one', stamp!['digest'], oldFocus]),
        'nonce': nonce,
        'stage': 'request',
        'at': 123,
      });
      final session = await host.session(live);
      for (final question in ['$oldFocus，看看风景', '再试试']) {
        expect(
          await session.look('scene', requestId: 'one', focus: question),
          contains('未重复'),
        );
      }
      expect(v.requests, 0);
      expect((await storage.query('attempts')).single['stage'], 'request');
    },
  );
}
