import 'support/dsh_events.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:ai_companion_localfirst/core/agent/dsh_app_tools.dart';
import 'package:ai_companion_localfirst/core/agent/dsh_owner.dart';
import 'package:ai_companion_localfirst/core/agent/island_photo_question.dart';
import 'package:ai_companion_localfirst/core/agent/island_private_agent.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_model.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_photo_library.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_stories.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/message_attachment.dart';
import 'package:ai_companion_localfirst/core/models/companion_album.dart';
import 'package:ai_companion_localfirst/core/storage/pending_media_owner.dart';
import 'package:ai_companion_localfirst/features/fishbowl/island_photos.dart';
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

class _UnavailablePhoto extends IslandStories {
  _UnavailablePhoto(super.db, {required super.service});

  @override
  Future<MessageAttachment> prepareIslandPhoto(
    String albumId,
    String messageId,
    PendingMediaOwner owner,
  ) async => throw const IslandError('读取原图失败');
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
  late List<String> thumbs;
  late int albumReads;
  late List<String?> albumLimits;
  late List<int> body;
  late bool stale;
  late bool rich;
  late String account;
  const channel = MethodChannel('ai_companion/system');
  const imageId = 'al_00000000000000a1';
  const mp3 = [0x49, 0x44, 0x33, 0x03, 0, 0, 0, 0, 0, 0];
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
  var choose = true;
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
  Future<void> completedOrder(String oid, String category) async {
    await local.insert('island_media_requests', {
      'fish': 'f1',
      'ref': 'med_$oid',
      'category': category,
      'oid': oid,
      'phase': 'done',
      'week': 'test',
    });
  }

  setUp(() async {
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
        version: 6,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    final store = IslandStore(open: () async => local);
    // Delivery cases require a daytime offer, even on a pre-wake CI host.
    // island_share_quality_v595_test covers a change to before-wake at commit.
    now = DateTime.now().copyWith(hour: 12, minute: 0, second: 0);
    events = [];
    items = [entry];
    files = [];
    thumbs = [];
    albumReads = 0;
    albumLimits = [];
    body = await _photoBytes();
    stale = false;
    rich = false;
    choose = true;
    account = 'f1';
    await store.save('f1', {'id': 'f1'}, now);
    await store.setEnabled('f1', true);
    service = IslandService(
      client: IslandClient(
        open: () => MockClient((req) async {
          final action = req.url.pathSegments.last;
          if (action == 'album') {
            albumReads++;
            albumLimits.add(req.url.queryParameters['limit']);
          }
          if (action == 'file' || action == 'thumb') {
            (action == 'file' ? files : thumbs).add(req.url.pathSegments[3]);
            expect(req.url.host, 'fishbowltown.com');
            expect(req.headers.containsKey('Authorization'), isFalse);
            if (req.headers['accept'] == 'audio/mpeg') {
              expect(action, 'file');
              expect(req.followRedirects, isFalse);
              return http.Response.bytes(mp3, 200,
                  headers: {'content-type': 'audio/mpeg'});
            }
            return http.Response.bytes(
              body,
              200,
              headers: {'content-type': 'image/png'},
            );
          }
          final data = switch (action) {
            'events' => {'items': events, 'next': 'page-${events.length}'},
            'receipts' => {'receipts': []},
            'album' => {'items': items, 'fish_id': account},
            _ => throw StateError('unexpected: $action'),
          };
          return http.Response.bytes(
            utf8.encode(jsonEncode(data)),
            200,
            headers: {if (stale) 'X-Town-Stale': '1'},
          );
        }),
      ),
      store: store,
      clock: () => now,
      readCredential: () async =>
          jsonEncode({'nonce': 'n', 'id': 'f1', 'token': 'fbo_demo'}),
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
            expect(lane, 'fishbowl_event_share');
            expect(jsonEncode(messages), isNot(contains(imageId)));
            expect(jsonEncode(messages), isNot(contains('f_peer')));
            return {'share': choose, 'rich': rich, 'text': '桥边这张好喜欢。'};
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

  Future<void> seedShares(int n) async {
    for (var i = 0; i < n; i++) {
      await local.insert('island_stories', {
        'fish': 'f1',
        'rid': 'seed:$i',
        'at': now.millisecondsSinceEpoch,
        'kind': 'highlight',
        'detail': '不同的经历$i',
        'shared': now.millisecondsSinceEpoch,
      });
    }
  }

  test('R12.6 only explicit export stages original bytes, and always cleans up', () async {
    final album = await service.browseIslandAlbum('n');
    final bytes = await album.photos.single.original();
    var calls = 0;
    var saved = true;
    late File staged;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'saveImageToGallery') return null;
      calls++;
      expect(call.arguments['mimeType'], 'image/png');
      staged = File(call.arguments['sourcePath'] as String);
      expect(await staged.readAsBytes(), orderedEquals(body));
      return {'saved': saved};
    });
    expect(await saveIslandOriginal(bytes, album.current), isTrue);
    expect(await staged.parent.exists(), isFalse);
    saved = false;
    expect(await saveIslandOriginal(bytes, album.current), isFalse);
    expect(await staged.parent.exists(), isFalse);
    var checks = 0;
    expect(await saveIslandOriginal(bytes, () async => ++checks == 1), isFalse);
    expect(calls, 2);
    expect(files, [imageId]);
    expect(await app.companionAlbumItems(), isEmpty);
    expect(await app.allMediaBlobs(), isEmpty);
    expect(await root.list().where((e) => e.path.contains('island-export-')).isEmpty, isTrue);
  });

  test('R24 gallery permission resumes once for the same archive only', () async {
    final album = await service.browseIslandAlbum('n');
    final bytes = await album.photos.single.original();
    var granted = false;
    var current = true;
    final calls = <bool>[];
    late File staged;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'saveImageToGallery') return null;
      final request = call.arguments['requestAccess'] as bool;
      calls.add(request);
      if (request) {
        staged = File(call.arguments['sourcePath'] as String);
        return {'saved': false, 'galleryPermissionGranted': granted};
      }
      expect(call.arguments['sourcePath'], staged.path);
      expect(await staged.readAsBytes(), orderedEquals(body));
      return {'saved': true};
    });
    Future<bool> attempt() async {
      calls.clear();
      var checks = 0;
      final saved = await saveIslandOriginal(bytes, () async => ++checks <= 2 || current);
      expect(await staged.parent.exists(), isFalse);
      return saved;
    }

    expect(await attempt(), isFalse);
    expect(calls, [true]);
    granted = true;
    current = false;
    expect(await attempt(), isFalse);
    expect(calls, [true]);
    current = true;
    expect(await attempt(), isTrue);
    expect(calls, [true, false]);
  });

  test('R12.6 album browsing is lazy, isolated and does not store images', () async {
    const art = 'al_00000000000000ac';
    items = [
      {...entry, 'ts': 10},
      {...entry, 'kind': 'paint', 'item_id': art, 'ts': 20},
      {...entry, 'item_id': art},
      {...entry, 'item_id': 'al_1111111111111111', 'private': true},
      {...entry, 'item_id': 'al_2222222222222222', 'state': 'making'},
      {...entry, 'item_id': 'al_3333333333333333', 'fish_id': 'other'},
      {...entry, 'item_id': 'al_4444444444444444', 'kind': 'song'},
      {...entry, 'item_id': '../file'},
    ];
    final album = await service.browseIslandAlbum('n');
    expect(album.photos, hasLength(2));
    expect(album.photos.first.painting, isTrue);
    expect(thumbs, isEmpty);
    expect(files, isEmpty);
    expect(await album.photos.first.thumbnail(), orderedEquals(body));
    expect(thumbs, [art]);
    expect(files, isEmpty);
    expect(await album.photos.last.original(), orderedEquals(body));
    expect(files, [imageId]);
    expect(await local.query('island_album_inbox'), isEmpty);
    expect(await app.companionAlbumItems(), isEmpty);
    expect(await app.allMediaBlobs(), isEmpty);
    await service.store.setEnabled('f1', false);
    await service.store.setEnabled('f1', true);
    expect(await album.current(), isFalse);
    await expectLater(album.photos.first.original(), throwsA(isA<IslandError>()));
    expect(files, [imageId]);
  });

  group('R27 manual island history', () {
    String id(int n) => 'al_${n.toRadixString(16).padLeft(16, '0')}';
    Map song(int n) => {
      'item_id': id(n),
      'kind': 'song',
      'state': 'done',
      'what': '曲目$n',
      'url': '/town/api/album/${id(n)}/file',
    };
    List<Map> photos(int count) => [
      for (var i = 1; i <= count; i++) {...entry, 'item_id': id(i)},
    ];

    test('one wider mixed list on demand, no files until playback', () async {
      items = [song(90)];
      await service.queueIslandPhoto('n', '最近');
      expect(service.albumSongs('n').single.title, '曲目90');
      expect(albumLimits, [null]);
      items = photos(30);
      final first = await service.browseIslandAlbum('n');
      expect(albumLimits, [null, '30']);
      expect(first.photos, hasLength(30));
      expect(first.songs, isEmpty);
      expect(first.loadMore, isNotNull);
      items = [
        ...photos(31),
        song(32),
        song(32),
        {...song(33), 'private': true},
        {...song(34), 'fish_id': 'other'},
        {...song(35), 'state': 'finding'},
        {...song(36), 'url': 'https://external.invalid/song'},
        {...song(37), 'nsfw': true},
        {...entry, 'item_id': id(38), 'private': true},
        {...entry, 'item_id': id(39), 'fish_id': 'other'},
      ];
      final more = await first.loadMore!();
      expect(albumLimits, [null, '30', '60']);
      expect(more.photos, hasLength(31));
      expect(more.songs.single.title, '曲目32');
      expect(more.loadMore, isNull);
      expect(thumbs, isEmpty);
      expect(files, isEmpty);
      expect(await more.songs.single.load(), orderedEquals(mp3));
      expect(files, [id(32)]);
      expect(service.albumSongs('n').single.title, '曲目90');
      expect(await local.query('island_album_inbox'), isEmpty);
      expect(await app.companionAlbumItems(), isEmpty);
      expect(await app.allMediaBlobs(), isEmpty);
    });

    test('stop if the server clamps a wider request at 30', () async {
      items = [...photos(29), song(30)];
      final first = await service.browseIslandAlbum('n');
      final second = await first.loadMore!();
      expect(albumLimits, ['30', '60']);
      expect(second.photos, hasLength(29));
      expect(second.songs.single.title, '曲目30');
      expect(second.loadMore, isNull);
      expect(files, isEmpty);
      expect(thumbs, isEmpty);
    });

    test('stop on duplicate rows and drop items no longer public', () async {
      items = [...photos(29), song(30)];
      final first = await service.browseIslandAlbum('n');
      items = [
        ...photos(28),
        {...entry, 'item_id': id(29), 'private': true},
        {...song(30), 'private': true},
        ...photos(28),
        ...photos(2),
      ];
      final second = await first.loadMore!();
      expect(second.photos, hasLength(28));
      await expectLater(first.photos.last.original(), throwsA(isA<IslandError>()));
      await expectLater(first.songs.single.load(), throwsA(isA<IslandError>()));
      expect(files, isEmpty);
      expect(second.songs, isEmpty);
      expect(second.loadMore, isNull);
      expect(second.atLimit, isFalse);
      expect(thumbs, isEmpty);
      expect(files, isEmpty);
    });

    test('even an oversized response stays bounded at each manual step', () async {
      items = photos(201);
      var album = await service.browseIslandAlbum('n');
      expect(album.photos, hasLength(30));
      for (final size in [60, 100, 200]) {
        expect(album.atLimit, isFalse);
        album = await album.loadMore!();
        expect(album.photos, hasLength(size));
      }
      expect(albumLimits, ['30', '60', '100', '200']);
      expect(album.atLimit, isTrue);
      expect(album.loadMore, isNull);
      expect(files, isEmpty);
      expect(thumbs, isEmpty);
    });

    for (final wrongAccount in [false, true]) {
      test('reject ${wrongAccount ? 'foreign' : 'stale'} expanded metadata', () async {
        items = photos(30);
        final first = await service.browseIslandAlbum('n');
        items = [...items, song(31)];
        if (wrongAccount) {
          account = 'f2';
        } else {
          stale = true;
        }
        await expectLater(first.loadMore!(), throwsA(isA<IslandError>()));
        expect(first.songs, isEmpty);
        expect(service.albumSongs('n'), isEmpty);
        expect(files, isEmpty);
      });
    }

    test('a new sync epoch retires both playback and expansion', () async {
      items = [...photos(29), song(30)];
      final first = await service.browseIslandAlbum('n');
      await service.store.setEnabled('f1', false);
      await service.store.setEnabled('f1', true);
      expect(await first.current(), isFalse);
      await expectLater(first.songs.single.load(), throwsA(isA<IslandError>()));
      await expectLater(first.loadMore!(), throwsA(isA<IslandError>()));
      expect(albumLimits, ['30']);
      expect(files, isEmpty);
    });
  });

  test('R12.6 rejects stale or wrong account lists and broken images', () async {
    stale = true;
    await expectLater(service.browseIslandAlbum('n'), throwsA(isA<IslandError>()));
    stale = false;
    account = 'f2';
    await expectLater(service.browseIslandAlbum('n'), throwsA(isA<IslandError>()));
    account = 'f1';
    final album = await service.browseIslandAlbum('n');
    body = utf8.encode('<html>not a photo</html>');
    await expectLater(album.photos.single.thumbnail(), throwsA(isA<IslandError>()));
    expect(files, isEmpty);
  });

  test(
    'upgrading an existing device preserves shares and stale offers cannot exceed the cap',
    () async {
      await local.execute('DROP TABLE island_story_photos');
      await seedShares(14);
      await IslandStore.prepareDsh(local);
      await IslandStore.prepareDsh(local);
      events = [
        event(1, 'highlight', {'facts': '在桥边赢了象棋。'}),
      ];
      await service.syncEventsOnce();
      final candidate = (await stories.offer(now))!;
      expect(candidate.count, 14);
      await local.insert('island_stories', {
        'fish': 'f1',
        'rid': 'last',
        'kind': 'highlight',
        'at': now.millisecondsSinceEpoch,
        'shared': now.millisecondsSinceEpoch,
        'detail': '最后一件',
      });
      rich = true;
      final fence = (await app.captureBrainWorkFence())!;
      expect(await stories.share(candidate, now, fence), isNull);
      expect(await app.messageById(candidate.id), isNull);
    },
  );

  for (final (used, special, delivered) in const [
    (9, false, true),
    (10, false, false),
    (10, true, true),
    (14, true, true),
    (15, true, false),
  ]) {
    test(
      'island quota used=$used rich=$special delivered=$delivered',
      () async {
        rich = special;
        await seedShares(used);
        events = [
          event(1, 'highlight', {'facts': '在桥边赢了象棋。'}),
        ];
        await service.syncEventsOnce();
        final candidate = await stories.offer(now);
        if (used == 15) {
          expect(candidate, isNull);
          return;
        }
        expect(candidate?.count, used);
        final fence = (await app.captureBrainWorkFence())!;
        expect(
          await stories.share(candidate!, now, fence),
          delivered ? isNotNull : isNull,
        );
      },
    );
  }

  for (final mode in [
    'unique',
    'explicit visit',
    'explicit order',
    'names only',
    'wrong fish',
    'conflicting visit',
    'solo',
    'unavailable',
    'ambiguous visit',
    'ambiguous order',
    'only planned',
    'late',
    'other restore',
  ]) {
    test(
      'at 15 only a proven follow-up photo can be offered ($mode)',
      () async {
        const peer = {'fish_id': 'f_peer', 'name': '同伴'};
        final visit = {
          'state': 'done',
          'with': peer,
          'summary': switch (mode) {
            'only planned' => '约好下次拍合照。',
            'solo' => '同伴拍了自己的照片。',
            _ => '和同伴一起拍了合照。',
          },
          'dialogue': [
            {'fish_id': 'f1', 'text': '桥边吧。'},
          ],
          if (mode == 'explicit order') 'photo_order_id': 'sm_9',
        };
        final ago = Duration(minutes: mode == 'late' ? 16 : 4);
        events = [
          {
            ...event(1, 'visit', {...visit, 'visit_id': 'v1'}),
            'ts': now.subtract(ago).millisecondsSinceEpoch / 1000,
          },
          event(2, 'media', {
            ...photo,
            'paid_by': peer,
            if (mode == 'explicit visit') 'visit_id': 'v1',
            if (mode == 'conflicting visit') 'visit_id': 'v4',
          }),
          if (mode == 'ambiguous visit')
            {
              ...event(3, 'visit', {...visit, 'visit_id': 'v2'}),
              'ts':
                  now
                      .subtract(const Duration(minutes: 7))
                      .millisecondsSinceEpoch /
                  1000,
            },
          if (mode == 'ambiguous order')
            event(4, 'media', {
              ...photo,
              'order_id': 'sm_10',
              'with': [peer],
            }),
        ];
        if (!{
          'names only',
          'explicit visit',
          'explicit order',
        }.contains(mode)) {
          items = [
            {
              ...entry,
              'with': [
                mode == 'wrong fish' ? {...peer, 'fish_id': 'f_other'} : peer,
              ],
            },
          ];
        }
        await service.syncEventsOnce();
        final first = (await stories.offer(now))!;
        expect(first.row['rid'], 'event:visit:v1');
        final fence = (await app.captureBrainWorkFence())!;
        expect(await stories.share(first, now, fence), isNotNull);
        await seedShares(14);
        await service.syncIslandPhotos(library: library);
        if (mode == 'other restore') {
          await local.update('island_story_photos', {'scope': 'old'});
        }
        stories = IslandStories(app, service: service);
        // The photo may follow the visit without another daily island slot,
        // but it still interrupts the user with a separate message.
        expect(await stories.offer(now), isNull);
        now = now.add(const Duration(minutes: 30));
        final follow = await stories.offer(now);
        if (!{
          'unique',
          'explicit visit',
          'explicit order',
          'unavailable',
        }.contains(mode)) {
          expect(follow, isNull);
          return;
        }
        expect(follow?.count, 15);
        expect(await app.tryAcquireProactiveLease(), isTrue);
        final photoFence = (await app.captureBrainWorkFence(
          leaseKey: 'proactive_lease_until',
        ))!;
        if (mode == 'unavailable') {
          final broken = _UnavailablePhoto(app, service: service);
          expect(await broken.share(follow!, now, photoFence), isNull);
          expect(await app.messageById(follow.id), isNull);
          expect(
            await local.query('island_story_photos', where: "parent!=''"),
            isEmpty,
          );
          expect(
            await local.query(
              'island_report_attempts',
              where: "ref LIKE 'share:%'",
            ),
            hasLength(1),
          );
          await app.releaseProactiveLease();
          return;
        }
        final sent = await stories.share(follow!, now, photoFence);
        expect(sent?.attachments, hasLength(1));
        // Simulate a process death between app commit and device bookkeeping.
        await local.update('island_stories', {
          'shared': 0,
        }, where: "kind='media'");
        await local.update('island_story_photos', {'parent': ''});
        expect(await stories.share(follow, now, photoFence), isNull);
        final links = await local.query(
          'island_story_photos',
          where: "parent!=''",
        );
        expect(links.single['parent'], 'event:visit:v1');
        expect(links.single['rid'], 'event:media:sm_9');
        expect(jsonEncode(links), isNot(contains('f_peer')));
        expect(await stories.offer(now), isNull);
        await app.releaseProactiveLease();
        // Leave one regular slot, re-open conversation. Only the visit
        // should count, not the photo that followed it.
        await app.insertMessage(
          ChatMessage(
            id: 'ack',
            role: 'user',
            content: '收到。',
            createdAt: now.add(const Duration(seconds: 1)),
          ),
        );
        await local.delete('island_stories', where: "rid='seed:0'");
        await local.insert('island_stories', {
          'fish': 'f1',
          'rid': 'new',
          'kind': 'highlight',
          'at': now.millisecondsSinceEpoch,
          'detail': '全新的独立活动',
        });
        expect(await stories.offer(now), isNull);
        now = now.add(const Duration(minutes: 30));
        final next = await stories.offer(now);
        expect(next?.count, 14);
        expect(next?.row['rid'], 'new');
      },
    );
  }

  test(
    'sync indexes one receipt without downloading or saving, a chosen share owns only the original',
    () async {
      events = [event(1, 'media', photo), event(2, 'media', photo)];
      items.insert(0, {
        ...entry,
        'item_id': 'al_00000000000000b1',
        'order_id': 'sm_other',
      });
      await service.syncEventsOnce();
      expect(await stories.offer(now), isNull);
      await service.syncIslandPhotos(library: library);
      expect(files, isEmpty);
      expect(await local.query('island_stories'), hasLength(1));
      expect(await app.companionAlbumItems(), isEmpty);
      expect(await app.allMediaBlobs(), isEmpty);
      expect(companionAlbumTagKeys, isNot(contains('fishbowl')));
      expect(normalizeAlbumTags(['fishbowl', 'self_image', 'anime']), [
        'self_image',
        'anime',
      ]);
      expect(
        jsonEncode(await local.query('island_album_inbox')),
        isNot(contains(imageId)),
      );
      expect(await app.tryAcquireProactiveLease(), isTrue);
      final fence = (await app.captureBrainWorkFence(
        leaseKey: 'proactive_lease_until',
      ))!;
      final story = (await stories.offer(now))!;
      final message = await stories.share(story, now, fence);
      final image = message!.attachments.single;
      expect(files, [imageId]);
      expect(image.thumbnailPath, image.originalPath);
      expect(image.width, 24);
      expect(image.height, 32);
      expect(image.visionSummary, contains('同伴'));
      expect(image.source, isNot(contains(imageId)));
      expect(await app.companionAlbumItems(), isEmpty);
      final saved = await app.messageById(story.id);
      expect(saved?.attachments.single.blobId, image.blobId);
      final blob = (await app.mediaBlobById(image.blobId))!;
      expect(blob.albumRefCount, 0);
      expect(blob.messageRefCount, 1);
      expect(blob.thumbnailPath, blob.originalPath);
      expect(blob.thumbnailSha256, blob.originalSha256);
      expect(await stories.offer(now), isNull);
      await app.releaseProactiveLease();
    },
  );
  test(
    'inspect and resend pin the same chat original despite a different tool query',
    () async {
      events = [event(1, 'media', photo)];
      await service.syncEventsOnce();
      await service.syncIslandPhotos(library: library);
      expect(await app.tryAcquireProactiveLease(), isTrue);
      final fence = (await app.captureBrainWorkFence(
        leaseKey: 'proactive_lease_until',
      ))!;
      final message = (await stories.share(
        (await stories.offer(now))!,
        now,
        fence,
      ))!;
      final at = message.createdAt.add(const Duration(seconds: 1));
      final pending = PendingMediaOwner.proactive(
        messageId: 'repeat',
        fence: fence,
      );
      addTearDown(() async {
        await app.releasePendingMedia(pending);
        await app.releaseProactiveLease();
      });
      files.clear();
      items = [
        {...entry, 'item_id': 'al_00000000000000b1', 'what': '花园'},
      ];
      final owner = DshOwner.parse('刚才那张照片里有什么，再发给我');
      final pointer = IslandPhotoQuestion.detect(
        owner,
        recentPhotoId: message.id,
        hasNewImage: false,
        inIslandThread: true,
      )!;
      var count = 0;
      final tools = DshAppTools(
        service: service,
        owner: owner,
        nonce: 'n',
        messageId: 'ask',
        at: at,
        stopped: () async => false,
        recent: const [],
        photoLibrary: library,
        photoQuestion: pointer,
        readPhoto: (nonce, q, query, stopped) async {
          final source = await q.original(
            service,
            nonce,
            query,
            ownerRequest: owner.albumRequest,
            library: library,
            beforeAt: at,
            cancelled: stopped,
          );
          expect(source.bytes, body);
          return '海边';
        },
        attach: (id) async {
          final sent = await library.prepare(id, 'repeat', pending);
          expect(sent.source, message.attachments.single.source);
          expect(sent.blobId, message.attachments.single.blobId);
          count++;
        },
      );
      expect((await tools.inspectPhoto())['text'], contains('海边'));
      Future<Map> resend() =>
          tools.run('app_island_attach', {'query': '花园'}, false);
      expect((await resend())['attached'], isTrue);
      expect((await resend())['attached'], isTrue);
      expect(count, 1);
      expect(files, isEmpty);
      expect(await app.companionAlbumItems(), isEmpty);
      await app.setSetting(
        'conversation_context_reset_at',
        at.millisecondsSinceEpoch.toString(),
      );
      expect((await resend())['attached'], isFalse);
      expect(count, 1);
    },
  );
  test(
    'island readback uses the sent image instead of the newest album item',
    () async {
      events = [event(1, 'media', photo)];
      await service.syncEventsOnce();
      await service.syncIslandPhotos(library: library);
      expect(await app.tryAcquireProactiveLease(), isTrue);
      final fence = (await app.captureBrainWorkFence(
        leaseKey: 'proactive_lease_until',
      ))!;
      final message = (await stories.share(
        (await stories.offer(now))!,
        now,
        fence,
      ))!;
      await app.releaseProactiveLease();
      expect(files, [imageId]);
      files.clear();
      items = [
        {...entry, 'item_id': 'al_00000000000000b1', 'what': '另一张'},
      ];
      stale = true;
      final at = message.createdAt.add(const Duration(seconds: 1));
      read({String? id, DateTime? beforeAt}) => service.photoForVision(
        'n',
        '',
        library: library,
        beforeAt: beforeAt ?? at,
        messageId: id,
        ownerRequest: '刚才发的那张照片里穿的什么',
        fromChat: true,
      );
      final original = await read();
      expect(original.fish, 'f1');
      expect(original.bytes, body);
      expect(original.category, isEmpty);
      await completedOrder('sm_9', 'art');
      expect((await read(id: message.id)).category, 'art');
      expect((await read(id: message.id)).bytes, body);
      expect(await original.current(), isTrue);
      await expectLater(read(id: 'other'), throwsA(isA<IslandError>()));
      await expectLater(
        read(beforeAt: message.createdAt),
        throwsA(isA<IslandError>()),
      );
      expect(files, isEmpty);
      expect(await app.companionAlbumItems(), isEmpty);
      expect(await app.allMediaBlobs(), hasLength(1));
      await app.setSetting(
        'conversation_context_reset_at',
        at.millisecondsSinceEpoch.toString(),
      );
      expect(await original.current(), isFalse);
      await expectLater(read(), throwsA(isA<IslandError>()));
    },
  );

  test('a shared extra print keeps its parent and exact original across inbox expiry', () async {
    events = [event(1, 'media', photo)];
    await service.syncEventsOnce();
    await service.syncIslandPhotos(library: library);
    expect(await app.tryAcquireProactiveLease(), isTrue);
    final fence = (await app.captureBrainWorkFence(
      leaseKey: 'proactive_lease_until',
    ))!;
    final message = (await stories.share((await stories.offer(now))!, now, fence))!;
    await app.releaseProactiveLease();
    files.clear();
    Future<IslandPhotoOriginal> read() => service.photoForVision(
      'n',
      '',
      library: library,
      beforeAt: message.createdAt.add(const Duration(seconds: 1)),
      messageId: message.id,
      ownerRequest: '刚才发的那张照片',
      fromChat: true,
    );

    // Rebuild the inbox with the already shared item as the second print.
    await completedOrder('sm_9', 'art');
    await local.update('island_album_inbox', {
      'identity_hash': '',
      'album': '',
      'attempts': 0,
      'retry_at': 0,
    }, where: "fish='f1' AND oid='sm_9'");
    items = [
      {...entry, 'item_id': 'al_00000000000000b1', 'style': 'art'},
      {...entry, 'style': 'art'},
    ];
    final before = albumReads;
    await service.syncIslandPhotos(library: library);
    final part = (await local.query(
      'island_album_inbox',
      where: "rid GLOB 'part:*' AND oid='' AND album!=''",
    )).single;
    expect(part['identity_hash'], IslandPhotoLibrary.key('f1', imageId));
    expect((await read()).category, 'art');
    expect(albumReads, before + 1);

    await local.delete('island_album_inbox');
    await local.delete('island_media_requests');
    items[0] = {...items.first, 'style': 'plain', 'order_id': 'other'};
    expect((await read()).category, 'art');
    expect(albumReads, before + 2);
    items.removeLast();
    await expectLater(read(), throwsA(isA<IslandError>()));
    expect(files, isEmpty);
  });

  test('vision uses the exact item type or completed order, never a shared title', () async {
    const art = 'al_00000000000000a2';
    const paint = 'al_00000000000000a3';
    const unknown = 'al_00000000000000a4';
    const ordered = 'al_00000000000000a5';
    await completedOrder('local_art', 'art');
    items = [
      {...entry, 'style': 'plain'},
      {...entry, 'item_id': art, 'order_id': 'other', 'style': 'art'},
      {...entry, 'item_id': paint, 'order_id': 'picture', 'kind': 'paint'},
      {...entry, 'item_id': unknown, 'order_id': 'unknown'},
      {...entry, 'item_id': ordered, 'order_id': 'local_art'},
    ];
    Future<String> category(String id) async => (await service.photoForVision(
      'n',
      '',
      library: library,
      beforeAt: now,
      ownerRequest: '鱼缸岛 $id 里有什么',
      fromChat: false,
    )).category;
    expect(await category(imageId), 'photo');
    expect(await category(art), 'art');
    expect(await category(paint), 'paint');
    expect(await category(unknown), isEmpty);
    expect(await category(ordered), 'art');
    items.last = {...items.last, 'style': 'plain'};
    expect(await category(ordered), isEmpty);
    expect(files, [imageId, art, paint, unknown, ordered, ordered]);
    expect(albumReads, files.length);
    expect(await local.query('island_album_inbox'), isEmpty);
    expect(await app.companionAlbumItems(), isEmpty);
  });

  test(
    'requested vision only reads the selected authenticated original',
    () async {
      items.insert(0, {
        ...entry,
        'item_id': 'al_00000000000000b1',
        'order_id': 'sm_other',
      });
      read() => service.photoForVision(
        'n',
        '第二张照片',
        library: library,
        beforeAt: now,
        ownerRequest: '鱼缸岛你看看第二张照片里有什么',
        fromChat: false,
      );
      account = 'f2';
      await expectLater(read(), throwsA(isA<IslandError>()));
      account = 'f1';
      stale = true;
      await expectLater(read(), throwsA(isA<IslandError>()));
      stale = false;
      items[1] = {...entry, 'private': true};
      await expectLater(read(), throwsA(isA<IslandError>()));
      expect(files, isEmpty);
      items[1] = entry;
      final picked = await read();
      expect(picked.bytes, body);
      expect(await picked.current(), isTrue);
      expect(files, [imageId]);
      expect(await app.companionAlbumItems(), isEmpty);
      expect(await app.allMediaBlobs(), isEmpty);
      expect(await local.query('island_album_inbox'), isEmpty);
      await local.insert('island_album_veto', {
        'fish': 'f1',
        'identity_hash': IslandPhotoLibrary.key('f1', imageId),
      });
      expect(await picked.current(), isFalse);
      await expectLater(read(), throwsA(isA<IslandError>()));
      expect(files, [imageId]);
    },
  );

  test('declining a story never downloads or reserves an original', () async {
    choose = false;
    events = [event(1, 'media', photo)];
    await service.syncEventsOnce();
    await service.syncIslandPhotos(library: library);
    expect(await app.tryAcquireProactiveLease(), isTrue);
    final fence = (await app.captureBrainWorkFence(
      leaseKey: 'proactive_lease_until',
    ))!;
    final story = (await stories.offer(now))!;
    expect(await stories.share(story, now, fence), isNull);
    expect(files, isEmpty);
    expect(await app.messageById(story.id), isNull);
    expect(await app.allMediaBlobs(), isEmpty);
    expect(await app.companionAlbumItems(), isEmpty);
    await app.releaseProactiveLease();
  });

  test('turning sync off and back on cancels a prepared photo share', () async {
    events = [event(1, 'media', photo)];
    await service.syncEventsOnce();
    await service.syncIslandPhotos(library: library);
    final story = (await stories.offer(now))!;
    expect(await app.tryAcquireProactiveLease(), isTrue);
    final fence = (await app.captureBrainWorkFence(
      leaseKey: 'proactive_lease_until',
    ))!;
    await service.enable('n', false);
    await service.enable('n', true);
    expect(await stories.share(story, now, fence), isNull);
    expect(await app.messageById(story.id), isNull);
    await app.releaseProactiveLease();
  });
  test(
    'quoted album request attaches real bytes and grounds only the owner caption',
    () async {
      expect(await app.tryAcquireProactiveLease(), isTrue);
      final fence = (await app.captureBrainWorkFence(
        leaseKey: 'proactive_lease_until',
      ))!;
      final pending = PendingMediaOwner.proactive(
        messageId: 'reply',
        fence: fence,
      );
      addTearDown(() => app.releasePendingMedia(pending));
      const user = '鱼缸岛相册里跟「同伴」一起拍的合影给我看';
      final offline = IslandService(
        store: service.store,
        client: service.client,
        clock: service.clock,
        readCredential: service.readCredential,
        writeCredential: service.writeCredential,
        eraseCredential: service.eraseCredential,
        dshTransport: DshTestTransport(),
      );
      var attached = 0;
      final session = IslandPrivateAgent(
        service: offline,
        user: user,
        owner: DshOwner.parse(user),
        recent: const [],
        messageId: 'album_read',
        messageAt: now,
        cancelled: () async => false,
        allowWrites: false,
        restoreEpoch: 'epoch',
        photoLibrary: library,
        attach: (id) async {
          final image = await library.prepare(id, 'reply', pending);
          expect(image.byteSize, body.length);
          attached++;
        },
      );
      expect(session.ungrounded('照片已经发给你了。'), isTrue);
      final answer = await session.run(
        rounds: 1,
        calls: 1,
        plan: (messages, tools) async => (
          reasoning: '',
          calls: [
            DeepSeekToolCall(
              id: 'a',
              name: 'app_island_attach',
              arguments: '{"query":"最新"}',
            ),
          ],
        ),
        execute: (task, execute) async => [await execute(task.calls.single)],
      );
      expect(answer, contains('"attached":true'));
      expect(attached, 1, reason: answer);
      expect(files, [imageId]);
      expect(session.verifiedBody('照片已经发给你了。'), '照片已经发给你了。');
      expect(session.ungrounded('照片已经发给你了。已经给同伴发了私信。'), isTrue);
    },
  );

  test(
    'request selects a real image only; callback pins pending media, retry reuses it',
    () async {
      items.insert(0, {
        ...entry,
        'item_id': 'al_00000000000000bf',
        'kind': 'song',
      });
      items.insert(0, {
        ...entry,
        'item_id': 'al_000000000000001e',
        'state': 'making',
      });
      expect(await app.tryAcquireProactiveLease(), isTrue);
      final fence = (await app.captureBrainWorkFence(
        leaseKey: 'proactive_lease_until',
      ))!;
      final owner = PendingMediaOwner.proactive(
        messageId: 'reply',
        fence: fence,
      );
      String? localId;
      final answer = await service.queueIslandPhoto(
        'n',
        '合照',
        library: library,
        attach: (id) async {
          localId = id;
          final attachment = await stories.prepareIslandPhoto(
            id,
            'reply',
            owner,
          );
          expect(attachment.messageId, 'reply');
          expect(attachment.byteSize, body.length);
        },
      );
      expect(answer, contains('同伴'));
      expect(answer, isNot(contains(imageId)));
      expect(localId, isNotEmpty);
      expect(files, [imageId]);
      await app.releasePendingMedia(owner);
      await app.releaseProactiveLease();
      await service.queueIslandPhoto('n', '最新', library: library);
      expect(files, hasLength(1));
      expect(await app.companionAlbumItems(), isEmpty);
    },
  );

  test(
    'latest picture request does not substitute a painting, malformed IDs and cancellation send nothing',
    () async {
      const painting = 'al_00000000000000cd';
      items.insert(0, {
        ...entry,
        'item_id': painting,
        'kind': 'paint',
        'what': '定制绘画',
      });
      await expectLater(
        service.queueIslandPhoto(
          'n',
          '最新',
          library: library,
          cancelled: () async => true,
        ),
        throwsA(isA<IslandError>()),
      );
      expect(
        await service.queueIslandPhoto('n', '${imageId}2', library: library),
        contains('没找到'),
      );
      expect(files, isEmpty);
      await service.queueIslandPhoto('n', '最新', library: library);
      expect(files, isEmpty);
      await service.queueIslandPhoto('n', '最新的定制绘画', library: library);
      expect(files, [painting]);
      expect(await app.companionAlbumItems(), hasLength(1));
    },
  );
  test(
    'refuses wrong fish, stale and missing item, untrusted and corrupt bytes do not enter album',
    () async {
      account = 'f2';
      await expectLater(
        service.queueIslandPhoto('n', '最新', library: library),
        throwsA(isA<IslandError>()),
      );
      account = 'f1';
      stale = true;
      await expectLater(
        service.queueIslandPhoto('n', '最新', library: library),
        throwsA(isA<IslandError>()),
      );
      stale = false;
      expect(
        await service.queueIslandPhoto('n', '不存在的关键词', library: library),
        contains('没找到'),
      );
      expect(files, isEmpty);
      body = utf8.encode('<html>Sorry not an image</html>');
      expect(await app.tryAcquireProactiveLease(), isTrue);
      final fence = (await app.captureBrainWorkFence(
        leaseKey: 'proactive_lease_until',
      ))!;
      final owner = PendingMediaOwner.proactive(messageId: 'bad', fence: fence);
      expect(
        await service.queueIslandPhoto(
          'n',
          '最新',
          library: library,
          attach: (id) async {
            await library.prepare(id, 'bad', owner);
          },
        ),
        contains('没能'),
      );
      await app.releasePendingMedia(owner);
      await app.releaseProactiveLease();
      expect(await app.companionAlbumItems(), isEmpty);
      await service.enable('n', false);
      await expectLater(
        service.queueIslandPhoto('n', '最新', library: library),
        throwsA(isA<IslandError>()),
      );
      expect(files, hasLength(1));
    },
  );

  test(
    'only confirmed encounters, media and social experiences go to memory',
    () async {
      events = [
        event(1, 'service', {'what': 'gift_got', 'facts': '收到风铃。'}),
        event(2, 'media', {
          'what': 'photo_failed',
          'order_id': 'sm_0',
          'reason': '余额不足',
        }),
        event(3, 'friend_made', {
          'with': {'name': '邻居'},
        }),
        event(4, 'highlight', {'facts': '赢了象棋。'}),
        event(5, 'phone', {'text': 'private text'}),
        event(6, 'visit', {
          'visit_id': 'v1',
          'with_name': '路人',
          'state': 'knocking',
        }),
        event(7, 'social', {'what': 'refused', 'facts': '请客没办成'}),
        event(8, 'media', {'what': 'song_for_you', 'facts': '收到点歌。'}),
        event(9, 'service', {'tell_kind': 'promo', 'facts': '广告'}),
        event(10, 'service', {'tell_kind': 'money', 'facts': '系统结算'}),
        event(11, 'service', {'state': 'requested', 'facts': '等待服务确认'}),
      ];
      await service.syncEventsOnce();
      final rows = await local.query('island_stories');
      expect(rows, hasLength(3));
      expect(rows.where((r) => r['kind'] == 'friend_made'), isEmpty);
      expect(jsonEncode(rows), isNot(contains('private text')));
      expect(jsonEncode(rows), isNot(contains('余额不足')));
      expect(jsonEncode(rows), isNot(contains('系统结算')));
      expect(jsonEncode(rows), isNot(contains('等待服务确认')));
      final receipts = jsonEncode(await local.query('receipts'));
      expect(receipts, isNot(contains('广告')));
      expect(receipts, contains('系统结算'));
      expect(await local.query('island_album_inbox'), isEmpty);
      expect(
        (await service.day('n', 0)).where((e) => e['label'] == '没办成'),
        hasLength(2),
      );
    },
  );
}
