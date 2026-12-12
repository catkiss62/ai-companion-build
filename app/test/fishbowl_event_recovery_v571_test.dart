import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_model.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_photo_library.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_stories.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
// Use path_provider's platform interface to confine all test files to a temp dir.
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final Directory root;
  @override
  Future<String?> getApplicationSupportPath() async => root.path;
  @override
  Future<String?> getTemporaryPath() async => root.path;
}

Future<List<int>> _photoBytes() async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(const ui.Color(0xff4811bb), ui.BlendMode.src);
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
  late AppDatabase app;
  late Database local;
  late Directory root;
  late PathProviderPlatform old;
  late IslandService service;
  late IslandPhotoLibrary library;
  late IslandStories stories;
  late DateTime now;
  late List<Map> items, events;
  late List<String> files;
  late List<int> body;
  late String binding;
  late int receipts;
  late bool failure, toggleOnRead;
  late int retryAfter;
  late String limited;
  final requests = <String>[];
  bool consume = false;
  bool acknowledged = false;
  final cursors = <String?>[];
  const channel = MethodChannel('ai_companion/system');
  const imageId = 'al_00000000000000a1';
  const entry = {
    'item_id': imageId,
    'kind': 'photo',
    'state': 'done',
    'order_id': 'sm_9',
    'what': '普通照（合影）',
    'with': [
      {'name': '同伴'},
    ],
    'url': 'https://not-an-island.invalid/file',
  };
  const photo = {
    'what': 'photo_done',
    'order_id': 'sm_9',
    'facts': '和新朋友在桥边拍了一张照片。',
  };
  Map event(int id, String kind, Map data) => {
    'id': id,
    'kind': kind,
    'ts': now.millisecondsSinceEpoch / 1000,
    'data': data,
  };
  setUp(() async {
    consume = false;
    acknowledged = false;
    cursors.clear();
    root = await Directory.systemTemp.createTemp('island-album-');
    old = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (call) async =>
              call.method == 'runtimeProcessEpoch' ? 'photo-process' : null,
        );
    app = await AppDatabase.createForTesting(databaseFactoryFfi);
    local = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 9,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    final store = IslandStore(open: () async => local);
    now = DateTime.now();
    events = [];
    items = [entry];
    files = [];
    body = await _photoBytes();
    binding = 'n';
    receipts = 0;
    failure = false;
    toggleOnRead = false;
    retryAfter = 5;
    limited = '';
    requests.clear();
    await store.save('f1', {'id': 'f1'}, now);
    await store.setEnabled('f1', true);
    service = IslandService(
      client: IslandClient(
        open: () => MockClient((req) async {
          final action = req.url.pathSegments.last;
          requests.add(action);
          if (action == limited) {
            limited = '';
            now = now.add(const Duration(seconds: 2));
            return http.Response(
              '{"error":"TOWN_RATE_LIMITED","retry_after":$retryAfter}',
              429,
              headers: {
                'Retry-After': '95',
                'content-type': 'application/json',
              },
            );
          }
          if (action == 'file') {
            files.add(req.url.pathSegments[3]);
            expect(req.url.host, 'fishbowltown.com');
            expect(req.headers.containsKey('Authorization'), isFalse);
            return http.Response.bytes(
              body,
              200,
              headers: {'content-type': 'image/png'},
            );
          }
          if (consume && action == 'events') {
            final after = req.url.queryParameters['after'];
            cursors.add(after);
            final page = after == null
                ? (acknowledged ? [] : events)
                : events.where((e) => e['id'] > int.parse(after)).toList();
            acknowledged = true;
            if (toggleOnRead && cursors.length == 1) {
              await service.setAutonomous('n', false);
            }
            return http.Response.bytes(
              utf8.encode(jsonEncode({'items': page, 'next': 1})),
              200,
            );
          }
          if (action == 'receipts') {
            receipts++;
            if (consume && !toggleOnRead && cursors.length == 1) {
              await service.setAutonomous('n', false);
            }
            if (failure && receipts == 1) {
              return http.Response(
                '{"error":"TOWN_RESTARTING","retry_after":$retryAfter}',
                503,
              );
            }
          }
          final data = switch (action) {
            'events' => {'items': events, 'next': 'page-${events.length}'},
            'receipts' => {
              'receipts': [
                if (failure)
                  {
                    'fish_id': 'f1',
                    'action': 'isle:walk',
                    'state': 'done',
                    'receipt_id': 41,
                    'ok': true,
                    'facts': '已到达岛上书店',
                    'ts': now.millisecondsSinceEpoch / 1000,
                  },
              ],
            },
            'album' => {'items': items, 'fish_id': 'f1'},
            _ => throw StateError('unexpected: $action'),
          };
          return http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
        }),
      ),
      store: store,
      clock: () => now,
      readCredential: () async =>
          jsonEncode({'nonce': binding, 'id': 'f1', 'token': 'fbo_demo'}),
      writeCredential: (_) async {},
      eraseCredential: () async {},
      decide:
          ({
            required messages,
            required lane,
            required cancelled,
            IslandModelWindow? window,
            bool fixedHigh = false,
          }) async {
            throw StateError('unexpected model call $lane');
          },
    );
    library = IslandPhotoLibrary(database: app);
    stories = IslandStories(app, service: service);
  });

  tearDown(() async {
    await app.closeForTesting();
    await local.close();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    PathProviderPlatform.instance = old;
    await root.delete(recursive: true);
  });

  Future<void> restore(Map<String, dynamic> data, String epoch) async {
    await stories.prepareRestore(epoch);
    await app.importAll(
      data,
      runtimeSettingOverrides: {'runtime_state_epoch_v1': epoch},
    );
    await service.synchronizeLineage(epoch);
  }

  Future<Map<String, dynamic>> beforePhoto({bool remember = true}) async {
    await service.synchronizeLineage(
      await app.getSetting('runtime_state_epoch_v1') ?? '',
    );
    final before = await app.exportAll();
    events = [event(1, 'media', photo)];
    await service.syncEventsOnce();
    if (remember) await stories.remember();
    await service.syncIslandPhotos(library: library);
    expect(files, [imageId]);
    return before;
  }

  test(
    'first read is durable before an autonomy switch during receipts',
    () async {
      await service.store.autonomy('f1', true);
      consume = true;
      events = [event(1, 'media', photo)];
      await service.syncEventsOnce();
      expect(acknowledged, isTrue);
      expect((await local.query('island_stream')).single['cursor'], '1');
      now = now.add(const Duration(minutes: 2));
      await service.syncEventsOnce();
      expect(cursors, [null, '1']);
      expect(await local.query('receipts'), hasLength(1));
      expect(await local.query('island_album_inbox'), hasLength(1));
      expect(await local.query('island_stories'), hasLength(1));
    },
  );

  test(
    'switching autonomy during GET keeps the acknowledged first page',
    () async {
      await service.store.autonomy('f1', true);
      consume = true;
      toggleOnRead = true;
      events = [event(1, 'media', photo)];
      await service.syncEventsOnce();
      expect((await local.query('island_stream')).single['cursor'], '1');
      expect(await local.query('island_album_inbox'), hasLength(1));
    },
  );

  IslandService restart() => IslandService(
    client: IslandClient(open: service.client.open),
    store: IslandStore(open: () async => local),
    clock: () => now,
    readCredential: service.readCredential,
    writeCredential: service.writeCredential,
    eraseCredential: service.eraseCredential,
    decide: service.decide,
  );

  test(
    'an event rate limit survives restart without delaying album import',
    () async {
      events = [event(1, 'media', photo)];
      await service.syncEventsOnce();
      now = now.add(const Duration(minutes: 1));
      limited = 'events';
      retryAfter = 150;
      await expectLater(service.syncEventsOnce(), throwsA(isA<IslandError>()));
      final row = (await local.query('island_stream')).single;
      expect(
        row['until_ms'],
        now.add(const Duration(seconds: 150)).millisecondsSinceEpoch,
      );
      expect(row['owner'], '');
      expect(row['cursor'], 'page-1');
      final other = restart();
      now = now.add(const Duration(seconds: 149));
      await other.syncEventsOnce();
      expect(requests.where((v) => v == 'events'), hasLength(2));
      await other.syncIslandPhotos(library: library);
      expect(files, [imageId]);
      now = now.add(const Duration(seconds: 1));
      await other.syncEventsOnce();
      expect(requests.where((v) => v == 'events'), hasLength(3));
    },
  );

  for (final endpoint in ['album', 'file']) {
    test(
      'the $endpoint cooldown covers new jobs without consuming retries or delaying events',
      () async {
        events = [event(1, 'media', photo)];
        await service.syncEventsOnce();
        limited = endpoint;
        retryAfter = 150;
        await service.syncIslandPhotos(library: library);
        final row = (await local.query('island_album_inbox')).single;
        expect(
          row['retry_at'],
          now.add(const Duration(seconds: 150)).millisecondsSinceEpoch,
        );
        expect(row['attempts'], 1);
        final other = restart();
        now = now.add(const Duration(seconds: 149));
        events = [
          event(2, 'media', {...photo, 'order_id': 'sm_10'}),
        ];
        await other.syncEventsOnce();
        await other.syncIslandPhotos(library: library);
        final queue = await local.query('island_album_inbox', orderBy: 'at');
        expect(queue.map((q) => q['attempts']), [1, 0]);
        expect(requests.where((v) => v == 'album'), hasLength(1));
        now = now.add(const Duration(seconds: 1));
        await other.syncIslandPhotos(library: library);
        expect(files, [imageId]);
      },
    );
  }

  test(
    'a shorter Retry-After never shortens an existing exponential delay',
    () async {
      events = [event(1, 'media', photo)];
      await service.syncEventsOnce();
      await local.update('island_album_inbox', {'attempts': 2});
      limited = 'album';
      retryAfter = 10;
      final deadline = now.add(const Duration(seconds: 240));
      await service.syncIslandPhotos(library: library);
      final row = (await local.query('island_album_inbox')).single;
      expect(row['retry_at'], deadline.millisecondsSinceEpoch);
      expect(
        (await local.query('island_report_attempts')).single['retry_at'],
        now.add(const Duration(seconds: 95)).millisecondsSinceEpoch,
      );
    },
  );

  test(
    'a receipts cooldown does not pause events or retry too early',
    () async {
      failure = true;
      retryAfter = 150;
      await service.syncEventsOnce();
      events = [event(1, 'media', photo)];
      now = now.add(const Duration(minutes: 1));
      await service.syncEventsOnce();
      expect(receipts, 1);
      expect(await local.query('island_album_inbox'), hasLength(1));
      now = now.add(const Duration(minutes: 2));
      await service.syncEventsOnce();
      expect(receipts, 2);
    },
  );

  test(
    'failed receipt reconciliation retries under steady event polling',
    () async {
      failure = true;
      for (int i = 0; i < 5; i++) {
        await service.syncEventsOnce();
        now = now.add(const Duration(minutes: 1));
      }
      expect(receipts, 2);
      expect((await local.query('receipts')).single['rid'], '41');
      now = now.add(const Duration(minutes: 2));
      await service.syncEventsOnce();
      expect(receipts, 3);
      expect(await local.query('island_stories'), hasLength(1));
    },
  );

  test(
    'commission events collapse by order without inventing an album item',
    () async {
      const order = {
        'order_id': 'po_1234567890',
        'shop': '镇上的画铺',
        'price_yuan': '0.35',
      };
      events = [
        event(1, 'paint_commission', {...order, 'state': 'making'}),
      ];
      await service.syncEventsOnce();
      expect((await local.query('receipts')).single['label'], '制作中');
      events = [
        event(2, 'paint_commission', {
          ...order,
          'state': 'done',
          'pictures': [
            {'n': 0, 'work_id': 'w_mock', 'parts': 2, 'bytes': 40},
          ],
          'fetch': 'POST paint_file {order_id, n, part}',
        }),
        event(3, 'paint_commission', {...order, 'state': 'making'}),
        event(4, 'paint_commission', {
          ...order,
          'order_id': 'po_2',
          'state': 'refunded',
        }),
      ];
      now = now.add(const Duration(minutes: 2));
      await service.syncEventsOnce();
      final rows = await local.query('receipts', orderBy: 'rid');
      expect(rows, hasLength(2));
      expect(rows.first['label'], '已完成');
      expect(rows.first['detail'], contains('镇上的画铺'));
      expect(rows.first['detail'], contains('画好了'));
      expect(rows.last['label'], '没办成');
      expect(rows.last['detail'], contains('已全额退款'));
      expect(rows.last['spent'], '');
      expect(jsonEncode(rows), isNot(contains('paint_file')));
      expect(await local.query('island_album_inbox'), isEmpty);
    },
  );

  test(
    'restore repairs only the same local original even without a memory',
    () async {
      final before = await beforePhoto(remember: false);
      final id = (await app.companionAlbumItems()).single.id;
      await restore(before, 'restored');
      expect(await app.companionAlbumItems(), isEmpty);
      items.insert(0, {...entry, 'item_id': 'al_00000000000000b2'});
      await service.syncIslandPhotos(library: library);
      await service.syncIslandPhotos(library: library);
      expect((await app.companionAlbumItems()).single.id, id);
      expect((await local.query('island_album_inbox')).single['album'], id);
      expect(files, [imageId, imageId]);
    },
  );

  for (final mode in [
    'deleted',
    'soft_deleted',
    'absent',
    'rebound',
    'uncommitted',
    'kept',
  ]) {
    test(
      'photo restore honors $mode without fetching the original again',
      () async {
        final before = await beforePhoto();
        final id = (await app.companionAlbumItems()).single.id;
        final sql = await app.database;
        if (mode == 'deleted') await app.deleteCompanionAlbumItem(id);
        if (mode == 'soft_deleted') {
          await sql.update('companion_album_candidates', {
            'lifecycle_state': 'soft_deleted',
          });
        }
        if (mode == 'absent') await sql.delete('companion_album_candidates');
        if (mode == 'uncommitted') {
          await stories.prepareRestore('failed');
          await app.importAll(
            before,
            runtimeSettingOverrides: {'runtime_state_epoch_v1': 'other'},
          );
          await service.synchronizeLineage('other');
        } else {
          await restore(
            mode == 'kept' ? await app.exportAll() : before,
            'restored',
          );
        }
        if (mode == 'rebound') binding = 'other-binding';
        await service.syncIslandPhotos(library: library);
        expect(files, [imageId]);
        if (['deleted', 'soft_deleted', 'absent'].contains(mode)) {
          final row = (await local.query('island_album_inbox')).single;
          expect(row['album'], '');
          expect(row['attempts'], 6);
        }
        expect(
          await app.companionAlbumItems(),
          hasLength(mode == 'kept' ? 1 : 0),
        );
      },
    );
  }

  test('a deletion in the installed album vetoes a staged repair', () async {
    await beforePhoto();
    final id = (await app.companionAlbumItems()).single.id;
    final saved = await app.exportAll();
    await app.deleteCompanionAlbumItem(id);
    final deleted = await app.exportAll();
    await app.importAll(saved);
    await restore(deleted, 'restored');
    await service.syncIslandPhotos(library: library);
    expect(await app.companionAlbumItems(), isEmpty);
    final row = (await local.query('island_album_inbox')).single;
    expect(row['album'], '');
    expect(row['attempts'], 6);
    expect(files, [imageId]);
  });

  test(
    'pending memory and original follow two committed restores once',
    () async {
      final before = await beforePhoto();
      for (final id in ['first', 'second']) {
        await restore(before, id);
      }
      await stories.remember();
      await stories.remember();
      await service.syncIslandPhotos(library: library);
      final row = (await local.query('island_stories')).single;
      expect(row['memory_restore'], '');
      expect(row['shared'], -1);
      expect(
        await (await app.database).query(
          'memory_items',
          where: "source GLOB 'fishbowl:*'",
        ),
        hasLength(1),
      );
      expect(files, [imageId, imageId]);
    },
  );
}
