import 'support/dsh_events.dart';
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

Future<List<int>> _photoBytes([int i = 0]) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(ui.Color(0xff4811bb + i), ui.BlendMode.src);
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
  String currentFish = 'f1';
  String disconnected = '';
  bool staleAlbum = false;

  late bool variableFiles;
  final requests = <String>[];
  String limited = '';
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
    currentFish = 'f1';
    disconnected = limited = '';
    staleAlbum = variableFiles = false;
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
        version: 11,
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
    requests.clear();
    await store.save('f1', {'id': 'f1'}, now);
    await store.setEnabled('f1', true);
    service = IslandService(
      client: IslandClient(
        open: () => MockClient((req) async {
          final action = req.url.pathSegments.last;
          requests.add(action);
          if (action == disconnected) throw http.ClientException('offline');
          if (action == limited) {
            limited = '';
            now = now.add(const Duration(seconds: 2));
            return http.Response(
              '{"error":"TOWN_RATE_LIMITED","retry_after":300}',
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
              variableFiles
                  ? await _photoBytes(
                      int.parse(
                        req.url.pathSegments[3].substring(17),
                        radix: 16,
                      ),
                    )
                  : body,
              200,
              headers: {'content-type': 'image/png'},
            );
          }
          final data = switch (action) {
            'events' => {'items': events, 'next': 'page-${events.length}'},
            'status' => {
              'fish_id': currentFish,
              'town_name': '小鲸鱼',
              'outside_state': 'ready',
            },
            'receipts' => {'receipts': []},
            'album' => {'items': items, 'fish_id': currentFish},
            'look' ||
            'settings' ||
            'social' ||
            'phone' ||
            'bonds' ||
            'spending' => {'ok': true, 'fish_id': currentFish},
            _ => throw StateError('unexpected endpoint $action'),
          };
          return http.Response.bytes(
            utf8.encode(jsonEncode(data)),
            200,
            headers: action == 'album' && staleAlbum
                ? {'X-Town-Stale': '1'}
                : {},
          );
        }),
      ),
      store: store,
      clock: () => now,
      readCredential: () async => jsonEncode({
        'nonce': binding,
        'id': currentFish,
        'token': 'fbo_demo',
      }),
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

  Future<void> restore(
    Map<String, dynamic> data,
    String epoch, {
    bool failTrace = false,
  }) async {
    final stages = <String>[];
    await stories.prepareRestore(
      epoch,
      onStage: (stage) async {
        stages.add(stage);
        if (failTrace) throw StateError('progress unavailable');
      },
    );
    expect(stages, [
      'island_binding', 'island_store', 'island_epoch', 'island_inbox',
      'island_photos',
      if (stages.contains('island_recheck')) ...['island_recheck', 'island_stage'],
      'island_memories',
    ]);
    await app.importAll(
      data,
      runtimeSettingOverrides: {'runtime_state_epoch_v1': epoch},
    );
    await service.synchronizeLineage(epoch);
  }

  // Seed a real pre-upgrade original. New synchronization only indexes the
  // authenticated album, so restore tests must explicitly create old owners.
  Future<void> legacySaved({String fish = 'f1'}) async {
    for (final item in items) {
      final album = await library.importPhoto(
        fish: fish,
        item: item,
        download: service.client.albumFile,
        current: () async => true,
      );
      final hash = IslandPhotoLibrary.key(fish, item['item_id'] as String);
      await local.update(
        'island_album_inbox',
        {'album': album},
        where: 'fish=? AND identity_hash=?',
        whereArgs: [fish, hash],
      );
    }
  }

  Future<void> indexed(int count) async {
    final rows = await local.query('island_album_inbox', where: "album!=''");
    final keys = rows.map((row) => row['album'] as String).toSet();
    expect(keys, hasLength(count));
    expect(keys.every(IslandPhotoLibrary.remote), isTrue);
    expect(files, isEmpty);
    expect(await app.companionAlbumItems(), isEmpty);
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
    await indexed(1);
    await legacySaved();
    expect(files, [imageId]);
    return before;
  }

  Future<void> drain({int ticks = 7}) async {
    for (var i = 0; i < ticks; i++) {
      await service.syncIslandPhotos(library: library);
      now = now.add(Duration(minutes: 1 << i));
    }
  }

  Future<void> order({String category = 'photo'}) async {
    await local.insert('island_media_requests', {
      'fish': currentFish,
      'ref': 'media_1',
      'category': category,
      'phase': 'making',
      'week': 'w',
      'oid': 'sm_9',
      'reserved_until': now
          .add(const Duration(minutes: 1))
          .millisecondsSinceEpoch,
    });
  }

  Future<int> memories() async => (await (await app.database).query(
    'memory_items',
    where: "source GLOB 'fishbowl:*'",
  )).length;

  test(
    'v10 migration preserves inbox and deletion vetoes without repeated migration',
    () async {
      await local.execute('DROP TABLE island_album_veto');
      await local.execute(
        'ALTER TABLE island_album_inbox DROP COLUMN art_checks',
      );
      await local.execute(
        'ALTER TABLE island_album_inbox DROP COLUMN art_retry_at',
      );
      final key = IslandPhotoLibrary.key('f1', imageId);
      await local.insert('island_album_inbox', {
        'fish': 'f1',
        'rid': 'prior',
        'oid': 'sm_9',
        'identity_hash': key,
        'at': now.millisecondsSinceEpoch,
        'attempts': 6,
      });
      await local.insert('island_album_inbox', {
        'fish': 'f1',
        'rid': 'offline',
        'oid': 'sm_10',
        'identity_hash': '',
        'at': now.millisecondsSinceEpoch,
        'attempts': 6,
      });
      await IslandStore.upgrade(local, 10, 11);
      await IslandStore.upgrade(local, 10, 11);
      expect(
        (await local.query('island_album_veto')).single['identity_hash'],
        key,
      );
      final rows = await local.query('island_album_inbox', orderBy: 'rid');
      expect(rows.first['art_checks'], 0);
      expect(rows.first['attempts'], 0);
      expect(rows.last['attempts'], 6);
    },
  );
  for (final path in ['album', 'file', 'stale']) {
    test(
      'paid original resumes after six uninterrupted $path failures',
      () async {
        await order();
        items = [
          {
            ...entry,
            'price_yuan': '0.25',
            'paid_by': {'fish_id': 'f1'},
          },
        ];
        events = [event(1, 'media', photo)];
        await service.syncEventsOnce();
        if (path == 'stale') {
          staleAlbum = true;
        } else {
          disconnected = path;
        }
        if (path == 'file') {
          await service.syncIslandPhotos(library: library);
          final id =
              (await local.query('island_album_inbox')).single['album']
                  as String;
          for (var attempt = 0; attempt < 6; attempt++) {
            final source = await service.resolveChatPhoto(id);
            await expectLater(source.load(), throwsA(isA<IslandError>()));
            now = now.add(const Duration(minutes: 6));
          }
        } else {
          await drain(ticks: 6);
        }
        expect(files, isEmpty);
        expect(
          (await local.query('island_album_inbox')).single['attempts'],
          lessThan(6),
        );
        disconnected = '';
        staleAlbum = false;
        await service.refresh('n');
        await drain(ticks: 2);
        expect(
          (await local.query('island_media_requests')).single['phase'],
          'done',
        );
        await indexed(1);
        final id =
            (await local.query('island_album_inbox')).single['album'] as String;
        expect(await (await service.resolveChatPhoto(id)).load(), body);
        expect(files, [imageId]);
      },
    );
  }
  test(
    'sync off stages a local recovery only, reenable repairs once',
    () async {
      final before = await beforePhoto();
      await service.enable('n', false);
      requests.clear();
      await restore(before, 'second', failTrace: true);
      await stories.remember();
      await service.syncIslandPhotos(library: library);
      expect(requests, isEmpty);
      expect(await memories(), 0);
      expect(await app.companionAlbumItems(), isEmpty);
      await service.enable('n', true);
      for (var i = 0; i < 2; i++) {
        await stories.remember();
        await service.syncIslandPhotos(library: library);
      }
      expect(await memories(), 1);
      expect(await app.companionAlbumItems(), hasLength(1));
      expect(files, [imageId, imageId]);
      expect(await stories.offer(now), isNull);
    },
  );
  test(
    'a new binding does not activate a repair staged while disabled',
    () async {
      final before = await beforePhoto();
      await service.enable('n', false);
      await restore(before, 'second');
      binding = 'new-credential';
      await service.enable(binding, true);
      await stories.remember();
      await service.syncIslandPhotos(library: library);
      expect(await memories(), 0);
      expect(await app.companionAlbumItems(), isEmpty);
      expect(files, [imageId]);
    },
  );
  test(
    'manual lookup and restore keep a remote reference without a new story or local original',
    () async {
      await service.synchronizeLineage(
        await app.getSetting('runtime_state_epoch_v1') ?? '',
      );
      final before = await app.exportAll();
      await service.queueIslandPhoto('n', '最新照片', library: library);
      await restore(before, 'second');
      await service.syncIslandPhotos(library: library);
      await indexed(1);
      expect(await local.query('island_stories'), isEmpty);
      expect(await local.query('island_media_requests'), isEmpty);
    },
  );
  test(
    'a new notification ID cannot revive a deleted original after restore',
    () async {
      final before = await beforePhoto();
      await app.deleteCompanionAlbumItem(
        (await app.companionAlbumItems()).single.id,
      );
      await restore(before, 'after-delete');
      now = now.add(const Duration(minutes: 2));
      events = [
        event(2, 'media', {'what': 'photo_for_you', 'item_id': imageId}),
      ];
      await service.syncEventsOnce();
      await service.syncIslandPhotos(library: library);
      expect(files, [imageId]);
      expect(await app.companionAlbumItems(), isEmpty);
    },
  );
  test(
    'conflicting order and explicit item cannot supply an unrelated photo',
    () async {
      events = [
        event(1, 'media', {...photo, 'item_id': imageId}),
      ];
      items = [
        {...entry, 'order_id': 'sm_10'},
      ];
      await service.syncEventsOnce();
      await service.syncIslandPhotos(library: library);
      expect(files, isEmpty);
      items = [entry];
      now = now.add(const Duration(minutes: 2));
      await service.syncIslandPhotos(library: library);
      await indexed(1);
    },
  );
  test('same bytes across fish retain separate recovery identities', () async {
    final before = await beforePhoto();
    await service.enable('n', false);
    currentFish = 'f2';
    binding = 'nb';
    await service.store.save('f2', {'id': 'f2'}, now, resetSwitch: true);
    await service.store.setEnabled('f2', true);
    await service.synchronizeLineage(
      await app.getSetting('runtime_state_epoch_v1') ?? '',
    );
    const item2 = 'al_00000000000000b3';
    items = [
      {...entry, 'item_id': item2, 'order_id': 'sm_10'},
    ];
    events = [
      event(2, 'media', {...photo, 'order_id': 'sm_10'}),
    ];
    await service.syncEventsOnce();
    await service.syncIslandPhotos(library: library);
    await legacySaved(fish: 'f2');
    expect(await app.companionAlbumItems(), hasLength(1));
    await restore(before, 'secondForB');
    final stage = (await local.query(
      'island_album_inbox',
      where: "fish='f2'",
    )).single;
    expect(
      stage['identity_hash'],
      endsWith(IslandPhotoLibrary.key('f2', item2)),
    );
    await service.syncIslandPhotos(library: library);
    expect(files, [imageId, item2, item2]);
    expect(
      (await app.companionAlbumItems()).single.sourceId,
      IslandPhotoLibrary.key('f2', item2),
    );
  });
  test('a finished photo never schedules extra album reads, even after an outage', () async {
    variableFiles = true;
    events = [
      event(1, 'media', {
        ...photo,
        'order': {'style': 'art', 'kind': 'photo'},
      }),
    ];
    await service.syncEventsOnce();
    await service.syncIslandPhotos(library: library);
    disconnected = 'album';
    for (var i = 0; i < 4; i++) {
      now = now.add(const Duration(minutes: 6));
      await service.syncIslandPhotos(library: library);
    }
    expect((await local.query('island_album_inbox')).single['art_checks'], 0);
    disconnected = '';
    now = now.add(const Duration(minutes: 6));
    items = [
      for (var i = 1; i <= 4; i++)
        {...entry, 'item_id': 'al_00000000000000a$i'},
    ];
    await service.syncIslandPhotos(library: library);
    await indexed(1);
    expect(requests.where((e) => e == 'album'), hasLength(1));
  });
  for (final manual in [false, true]) {
    test(
      'late art attachments are discovered only on page refresh, mode ${manual ? "refresh" : "background"} without another notification',
      () async {
        variableFiles = true;
        await order(category: 'art');
        events = [
          event(1, 'media', {
            ...photo,
            'order': {'kind': 'photo', 'what': '艺术照（合影）'},
          }),
        ];
        final all = [
          for (var i = 1; i <= 4; i++)
            {
              ...entry,
              'item_id': 'al_00000000000000a$i',
              'n': i - 1,
              'what': '艺术照',
              'style': 'art',
              'price_yuan': '0.25',
              'paid_by': {'fish_id': 'f1'},
            },
        ];
        items = [all.first];
        await service.syncEventsOnce();
        await service.syncIslandPhotos(library: library);
        await indexed(1);
        if (manual) {
          await drain(ticks: 8);
          expect(requests.where((e) => e == 'album'), hasLength(1));
        }
        items = [
          ...all.reversed,
          all.first,
          {...entry, 'order_id': 'sm_other', 'item_id': 'al_00000000000000dd'},
        ];
        now = now.add(const Duration(minutes: 2));
        if (manual) await service.refresh('n');
        await drain(ticks: 4);
        await indexed(manual ? 4 : 1);
        expect(await local.query('island_album_inbox'), hasLength(manual ? 4 : 1));
        expect(await local.query('island_stories'), hasLength(1));
        expect(requests.where((e) => e == 'album'), hasLength(manual ? 3 : 1));
      },
    );
  }
  test('server receipt deadline also covers activity refresh', () async {
    limited = 'receipts';
    await service.syncEventsOnce();
    now = now.add(const Duration(seconds: 20));
    await service.refresh('n');
    expect(requests.where((e) => e == 'receipts'), hasLength(1));
    expect(requests, contains('album'));
    now = now.add(const Duration(seconds: 281));
    await service.refresh('n');
    expect(requests.where((e) => e == 'receipts'), hasLength(2));
  });
}
