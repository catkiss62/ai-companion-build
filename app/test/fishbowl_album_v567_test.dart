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
  late List<int> body;
  late bool stale;
  late bool rich;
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
    rich = false;
    choose = true;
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
  for (final user in [
    '鱼缸岛相册里跟「同伴」一起拍的合影给我看',
    '鱼缸岛相册里和同伴的合照，别发给我',
    '鱼缸岛那张照片发给我，算了，取消',
    '鱼缸岛相册里最新的照片，不要发给我',
    '鱼缸岛相册里最新的照片，先别给我发',
    '鱼缸岛相册里的那张照片，你看看就行，别给我发',
    '看看鱼缸岛照片，不用分享给我',
    '鱼缸岛相册里最新的照片，上次你给我看过了',
    '鱼缸岛相册里最新的照片，先不要看，也别发',
    '鱼缸岛先不要发相册里最新的照片',
    '鱼缸岛相册里最新的照片里是什么',
  ]) {
  test('AUD6 recall forwarding $user',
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
      final q=IslandPhotoQuestion.detect(DshOwner.parse(user),recentPhotoId:null,hasNewImage:false,inIslandThread:true);
      var reads=0;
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
        photoQuestion:q,
        readPhoto:(_,q,query,stopped)async{reads++;return '模拟图中的灯';},
        attach: (id) async {
          final image = await library.prepare(id, 'reply', pending);
          expect(image.byteSize, body.length);
          attached++;
        },
      );
      expect(session.ungrounded('照片已经发给你了。'), isTrue);
      var err='';try{await session.run(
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

      }catch(e){err=e.runtimeType.toString();}
      print('AUD6 recall forwarding=$user inspect=${q?.inspect} send=${q?.send} reads=$reads pending=$attached files=${files.length} guard=${session.ungrounded("照片已经发给你了。")} err=$err');
    },
  );
  }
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
