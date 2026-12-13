import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_photo_library.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_reports.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_stories.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/dsh_events.dart';
import 'support/dsh_process.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final Directory root;
  @override
  Future<String?> getApplicationSupportPath() async => root.path;
  @override
  Future<String?> getTemporaryPath() async => root.path;
}

Future<List<int>> _picture(int index) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(ui.Color(0xff4811bb + index), ui.BlendMode.src);
  final picture = recorder.endRecording();
  final image = await picture.toImage(24, 32);
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  picture.dispose();
  return bytes!.buffer.asUint8List();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const channel = MethodChannel('ai_companion/system');
  late AppDatabase app;
  late Database db;
  late IslandStore store;
  late IslandPhotoLibrary photos;
  late PathProviderPlatform previous;
  late Directory temp;
  late DateTime now;
  late List<List<int>> images;
  final reads = <(int, int)>[];
  final routes = <String>[];
  final events = <Map>[];
  var wrongOrder = false, stale = false, rebind = false, seq = 0;
  String nonce = 'n';

  void add({String state = 'done', int frames = 1}) {
    events.add({
      'kind': 'paint_commission',
      'id': ++seq,
      'ts': now.millisecondsSinceEpoch / 1000,
      'data': {
        'state': state,
        'order_id': 'po_11',
        'shop': '云彩画铺',
        'fish_id': 'blue',
        'pictures': [
          for (int i = 0; i < frames; i++)
            {'n': i, 'parts': 2, if (i == 0) 'bytes': images[i].length},
        ],
      },
    });
  }

  IslandService service([OfflineNode? node]) => IslandService(
    store: store,
    clock: () => now,
    dshTransport: node ?? DshTestTransport(),
    readCredential: () async =>
        jsonEncode({'id': 'blue', 'nonce': nonce, 'token': 'fbo_fixture'}),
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
          expect(lane, 'fishbowl_task_result');
          expect(jsonEncode(messages), isNot(contains('po_11')));
          return {'text': '画好了，给你看看。'};
        },
    client: IslandClient(
      open: () => MockClient((r) async {
        final path = r.url.path.split('/outside/').last;
        routes.add(path);
        expect(r.headers['authorization'], 'Bearer fbo_fixture');
        http.Response reply(Map body) => http.Response.bytes(
          utf8.encode(jsonEncode(body)),
          200,
          headers: {
            'content-type': 'application/json',
            if (stale && path == 'paint_file') 'x-town-stale': '1',
          },
        );
        if (path == 'events') return reply({'items': events, 'next': seq});
        if (path == 'turns') {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          return reply({'turns': []});
        }
        if (path == 'status') {
          return reply({
            'fish_id': 'blue',
            'town_name': '小蓝',
            'state': 'ready',
          });
        }
        if (path == 'agency') return reply({'ok': true});
        if (path == 'paint_social') {
          return reply({'ok': true, 'order_id': 'po_11', 'state': 'making'});
        }
        if (r.method == 'GET' &&
            {'week', 'record', 'social', 'phone', 'room'}.contains(path)) {
          return reply({'ok': true});
        }
        if (path == 'album') return reply({'fish_id': 'blue', 'items': []});
        if (path == 'paint_file') {
          expect(r.method, 'POST');
          final params = jsonDecode(utf8.decode(r.bodyBytes)) as Map;
          expect(params['order_id'], 'po_11');
          final n = params['n'] as int, i = params['part'] as int;
          reads.add((n, i));
          if (rebind) nonce = 'another';
          final raw = images[n];
          final part = i == 0 ? raw.take(10) : raw.skip(10);
          return reply({
            if (n == 0) ...{
              'order_id': wrongOrder ? 'po_other' : 'po_11',
              'n': n,
              'part': i,
              'total': 2,
              'bytes': raw.length,
            },
            'data': base64Encode(part.toList()),
          });
        }
        throw StateError('Unexpected request $path');
      }),
    ),
  );
  setUp(() async {
    previous = PathProviderPlatform.instance;
    temp = await Directory.systemTemp.createTemp('island-canvas-');
    PathProviderPlatform.instance = _Paths(temp);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      channel,
      (call) async =>
          call.method == 'runtimeProcessEpoch' ? 'commission-a' : null,
    );
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 13,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    app = await AppDatabase.createForTesting(databaseFactoryFfi);
    photos = IslandPhotoLibrary(database: app);
    now = DateTime.now();
    nonce = 'n';
    seq = 0;
    events.clear();
    reads.clear();
    routes.clear();
    wrongOrder = stale = rebind = false;
    images = [await _picture(0), await _picture(1)];
    store = IslandStore(open: () async => db);
    await store.save('blue', {'id': 'blue', 'name': '小蓝'}, now);
    await store.setEnabled('blue', true);
  });
  tearDown(() async {
    await app.closeForTesting();
    await db.close();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    PathProviderPlatform.instance = previous;
    await temp.delete(recursive: true);
  });
  Future<void> sync() => service().syncEventsOnce(alsoReceipts: false);
  Future<void> recover() => service().syncIslandPhotos(library: photos);

  test(
    'upgrading a v13 inbox adds a manifest without replacing originals',
    () async {
      await db.execute('ALTER TABLE island_album_inbox DROP COLUMN commission');
      await db.insert('island_album_inbox', {
        'fish': 'blue',
        'rid': 'event:media:old',
        'at': now.millisecondsSinceEpoch,
        'oid': 'old',
        'identity_hash': 'old-photo',
        'album': 'saved',
      });
      await IslandStore.prepareDsh(db);
      await IslandStore.prepareDsh(db);
      final row = (await db.query('island_album_inbox')).single;
      expect(row['commission'], '');
      expect(row['album'], 'saved');
    },
  );

  for (final first in [true, false]) {
    test(
      'commission and media notification share one result, commission first=$first',
      () async {
        void notify() => events.add({
          'kind': 'media',
          'id': ++seq,
          'ts': now.millisecondsSinceEpoch / 1000,
          'data': {
            'order_id': 'po_11',
            'what': 'paint_done',
            'fish_id': 'blue',
          },
        });
        if (!first) notify();
        add();
        if (first) notify();
        await sync();
        await recover();
        expect(await db.query('receipts'), hasLength(1));
        expect(await db.query('island_stories'), hasLength(1));
        expect(
          (await db.query('island_album_inbox')).single['album'],
          isNotEmpty,
        );
        expect(reads, [(0, 0), (0, 1)]);
      },
    );
  }

  for (final switchOwner in [true, false]) {
    test(
      'stale reads and a change of binding cannot publish a file, rebind=$switchOwner',
      () async {
        add();
        await sync();
        rebind = switchOwner;
        stale = !switchOwner;
        await recover();
        expect(reads, [(0, 0)]);
        expect((await db.query('island_album_inbox')).single['album'], isEmpty);
        expect(await app.companionAlbumItems(), isEmpty);
      },
    );
  }

  test(
    'ordered commission sends one owner report with the imported original',
    () async {
      final node = OfflineNode();
      await node.open();
      try {
        await store.autonomy('blue', true);
        await store.configure('blue', 300, islandQuotas);
        final client = service(node);
        final result = await client.dshInvoke(
          'n',
          'fishbowl_town_friends',
          {'do': 'paint', 'venue_id': 'P-0001', 'wish': '小溪边'},
          messageId: 'paint1',
          effectId: 'order1',
          cancelled: () async => false,
        );
        expect(
          routes.where((r) => r == 'paint_social'),
          hasLength(1),
          reason: '$result',
        );
        final reports = IslandReports(app, service: client);
        expect(await reports.deliverOne(), isNull);
        add(frames: 2);
        await sync();
        expect(
          (await db.query('island_media_requests')).single['phase'],
          'done',
        );
        expect(await reports.deliverOne(), isNull);
        await client.syncIslandPhotos(library: photos);
        final reply = await reports.deliverOne();
        expect(reply?.content, '画好了，给你看看。');
        final lead = (await db.query(
          'island_album_inbox',
          orderBy: 'rowid',
        )).first['album'];
        expect(reply!.attachments.single.source, 'assistant_album_image:$lead');
        expect(await reports.deliverOne(), isNull);
        expect(await IslandStories(app, service: client).offer(now), isNull);
        expect(routes.where((r) => r == 'paint_social'), hasLength(1));
        expect(node.errors, isEmpty);
      } finally {
        await node.dispose();
      }
    },
    skip: OfflineNode.available()
        ? false
        : 'Requires a desktop Node supporting registerHooks',
  );

  for (final mode in ['sync', 'active']) {
    test(
      'official $mode runner stages each commission once, then imports into chat album',
      () async {
        final node = OfflineNode();
        await node.open();
        try {
          if (mode == 'active') await store.autonomy('blue', true);
          add(frames: 2);
          final client = service(node);
          await client.dshBackground('n', mode, cancelled: () async => false);
          for (int i = 0; i < 500; i++) {
            if ((await db.query('island_album_inbox')).length == 2 &&
                (await db.query('island_dsh_pages')).isEmpty) {
              break;
            }
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          expect(
            await db.query('island_album_inbox'),
            hasLength(2),
            reason: '$routes ${node.errors}',
          );
          expect(reads, isEmpty);
          expect(await app.companionAlbumItems(), isEmpty);
          await Future.wait([
            for (int i = 0; i < 2; i++)
              client.syncIslandPhotos(library: photos),
          ]);
          expect(
            await app.companionAlbumItems(),
            hasLength(2),
            reason: '$routes ${node.errors}',
          );
          final rows = await db.query('island_album_inbox', orderBy: 'rowid');
          expect(rows.first['rid'], 'event:paint_commission:po_11');
          final attached = <String>[];
          final answer = await client.queueIslandPhoto(
            'n',
            '最新',
            ownerRequest: '给我看看鱼缸岛定制画',
            library: photos,
            attach: (id) async => attached.add(id),
          );
          expect(attached, [rows.first['album']], reason: answer);
          expect(answer, contains('云彩画铺'));
          expect(answer, isNot(contains('po_11')));
          await client.islandImagesDelivered('n', attached);
          expect((await db.query('island_stories')).single['shared'], -1);
          await client.syncIslandPhotos(library: photos);
          expect(reads, unorderedEquals([(0, 0), (0, 1), (1, 0), (1, 1)]));
          expect(
            routes.toSet().difference({
              'paint_file',
              'events',
              'status',
              if (mode == 'active') ...[
                'turns',
                'phone',
                'week',
                'record',
                'agency',
                'social',
                'room',
                'album',
              ],
            }),
            isEmpty,
          );
          if (mode == 'sync') expect(routes, isNot(contains('turns')));
          expect(node.errors, isEmpty);
        } finally {
          await node.dispose();
        }
      },
      skip: OfflineNode.available()
          ? false
          : 'Requires a desktop Node supporting registerHooks',
    );
  }

  test(
    'wrong part survives restart, owner can ask before automatic recovery',
    () async {
      add();
      await sync();
      wrongOrder = true;
      await recover();
      expect(await app.companionAlbumItems(), isEmpty);
      expect(reads, [(0, 0)]);
      wrongOrder = false;
      now = now.add(const Duration(minutes: 2));
      final attached = <String>[];
      final answer = await service().queueIslandPhoto(
        'n',
        '最新',
        ownerRequest: '定制画给我看看',
        library: photos,
        attach: (id) async => attached.add(id),
      );
      expect(attached, hasLength(1), reason: answer);
      await recover();
      expect(reads, [(0, 0), (0, 0), (0, 1)]);
      expect((await app.companionAlbumItems()).single.id, attached.single);
    },
  );

  test(
    'completed late picture, refund and replay never resurrect the job',
    () async {
      add(frames: 0);
      await sync();
      expect(await db.query('island_album_inbox'), isEmpty);
      now = now.add(const Duration(minutes: 2));
      add();
      await sync();
      expect(await db.query('island_album_inbox'), hasLength(1));
      now = now.add(const Duration(minutes: 2));
      add(state: 'refunded');
      add();
      await sync();
      await recover();
      expect(await db.query('island_album_inbox'), isEmpty);
      expect((await db.query('island_stories')).single['shared'], -1);
      expect(reads, isEmpty);
    },
  );

  test(
    'restore repairs the original but never reimports a deleted commission',
    () async {
      final client = service();
      final stories = IslandStories(app, service: client);
      await client.synchronizeLineage(
        await app.getSetting('runtime_state_epoch_v1') ?? '',
      );
      final before = await app.exportAll();
      add();
      await sync();
      await recover();
      final saved = (await app.companionAlbumItems()).single.id;
      Future<void> restore(String value) async {
        await stories.prepareRestore(value);
        await app.importAll(
          before,
          runtimeSettingOverrides: {'runtime_state_epoch_v1': value},
        );
        await client.synchronizeLineage(value);
        now = now.add(const Duration(minutes: 2));
        await recover();
      }

      await restore('first');
      expect((await app.companionAlbumItems()).single.id, saved);
      await app.deleteCompanionAlbumItem(saved);
      await restore('second');
      expect(await app.companionAlbumItems(), isEmpty);
      expect(reads, [(0, 0), (0, 1), (0, 0), (0, 1)]);
      expect(
        routes.where((r) => r.contains('buy') || r.contains('done')),
        isEmpty,
      );
    },
  );
}
