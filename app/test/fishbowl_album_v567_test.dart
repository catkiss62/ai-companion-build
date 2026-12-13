import 'support/dsh_events.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:ai_companion_localfirst/core/agent/dsh_owner.dart';
import 'package:ai_companion_localfirst/core/agent/island_private_agent.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_model.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_photo_library.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_stories.dart';
import 'package:ai_companion_localfirst/core/phone/companion_album_search_policy.dart';
import 'package:ai_companion_localfirst/core/storage/pending_media_owner.dart';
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
  late bool stale;
  late String account;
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
    now = DateTime.now();
    events = [];
    items = [entry];
    files = [];
    body = await _photoBytes();
    stale = false;
    account = 'f1';
    await store.save('f1', {'id': 'f1'}, now);
    await store.setEnabled('f1', true);
    service = IslandService(
      client: IslandClient(
        open: () => MockClient((req) async {
          final action = req.url.pathSegments.last;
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
            return {'share': true, 'text': '桥边这张好喜欢。'};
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

  test(
    'confirmed event joins on order id, real bytes go to three tags and share a single blob with proactive message',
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
      expect(files, [imageId]);
      expect(await local.query('island_stories'), hasLength(1));
      final albums = await app.companionAlbumItems();
      expect(
        albums.single.tags,
        containsAll(['fishbowl', 'self_image', 'anime']),
      );
      expect(
        CompanionAlbumSearchPolicy.rank(query: '鱼缸岛', items: albums),
        hasLength(1),
      );
      expect(albums.single.hasOriginal, isTrue);
      expect(albums.single.width, 24);
      expect(albums.single.height, 32);
      expect(albums.single.summary, contains('同伴'));
      expect(
        jsonEncode(
          await (await app.database).query('companion_album_candidates'),
        ),
        isNot(contains(imageId)),
      );
      expect(await app.tryAcquireProactiveLease(), isTrue);
      final fence = (await app.captureBrainWorkFence(
        leaseKey: 'proactive_lease_until',
      ))!;
      final story = (await stories.offer(now))!;
      final message = await stories.share(story, now, fence);
      expect(message?.attachments.single.blobId, albums.single.blobId);
      final saved = await app.messageById(story.id);
      expect(saved?.attachments.single.blobId, albums.single.blobId);
      expect((await app.mediaBlobById(albums.single.blobId))?.albumRefCount, 1);
      expect(
        (await app.mediaBlobById(albums.single.blobId))?.messageRefCount,
        1,
      );
      expect(await stories.offer(now), isNull);
      await app.releaseProactiveLease();
    },
  );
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
      expect(await app.companionAlbumItems(), hasLength(1));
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
      expect(files, [imageId]);
      await service.queueIslandPhoto('n', '最新的定制绘画', library: library);
      expect(files, [imageId, painting]);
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
      expect(
        await service.queueIslandPhoto('n', '最新', library: library),
        contains('没能'),
      );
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
