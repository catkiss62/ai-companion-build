// Integration coverage starts at the actual DSH tool and ends at the committed
// owner message. No order, report or inbox row is pre-populated by the test.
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
import 'package:ai_companion_localfirst/core/fishbowl/policy/island_policy.dart';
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

Future<List<int>> _photoBytes() async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(const ui.Color(0xff516ad7), ui.BlendMode.src);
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
  const source = 'f_demo', nonce = 'n', oid = 'sm_photo_1';
  const item = {
    'order_id': oid,
    'item_id': 'al_1234567890abcdef',
    'kind': 'photo',
    'style': 'plain',
    'state': 'done',
    'what': '普通照',
  };
  late AppDatabase app;
  late Database db;
  late IslandService service;
  late IslandStore store;
  late IslandPhotoLibrary photos;
  late IslandReports reports;
  var offlineImage = false;
  late IslandStories stories;
  late OfflineNode node;
  late DateTime now;
  late List<Map> events;
  late List<String> posts;
  late String draft;
  late int calls;
  late bool earlyEvent;
  Future<bool> live() async => false;
  Future<List<Map>> queue() async => db.query('island_media_reports');
  Future<String> displayed() async =>
      (await store.decisions(source)).single['state'] as String;
  Future<void> ownerPhoto() async {
    final ack = await service.dshInvoke(
      nonce,
      'fishbowl_town_friends',
      {'do': 'photo', 'style': 'plain'},
      messageId: 'owner_turn1',
      effectId: 'effect_photo',
      cancelled: live,
    );
    expect(posts, ['photo']);
    expect(ack['confirmed'], earlyEvent);
    expect(ack['stage'], earlyEvent ? '已完成' : '制作中');
    expect(await displayed(), earlyEvent ? '已完成' : '制作中');
    expect(
      (await db.query('island_media_requests')).single['phase'],
      earlyEvent ? 'done' : 'making',
    );
    expect((await queue()).single['report'], 'pending');
    expect(await reports.deliverOne(), isNull);
    expect(calls, 0);
  }

  Future<void> event({String what = 'photo_done'}) async {
    events.add({
      'id': 10,
      'kind': 'media',
      'ts': now.millisecondsSinceEpoch ~/ 1000,
      'data': {'order_id': oid, 'what': what, 'facts': '岛上作品已完成。'},
    });
    if (earlyEvent) {
      await service.syncEventsOnce(alsoReceipts: false);
      return;
    }
    await service.dshBackground(nonce, 'sync', cancelled: live);
    for (int i = 0; i < 150; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      if ((await db.query('island_stories')).isNotEmpty) return;
    }
    fail('no delivered media event: ${node.errors}');
  }

  group(
    'official DSH → device orders → owner notification (offline)',
    () {
      setUp(() async {
        final old = PathProviderPlatform.instance;
        final root = await Directory.systemTemp.createTemp('dsh-report-');
        PathProviderPlatform.instance = _Paths(root);
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(
          channel,
          (call) async => call.method == 'runtimeProcessEpoch' ? 'test' : null,
        );
        app = await AppDatabase.createForTesting(databaseFactoryFfi);
        db = await databaseFactoryFfi.openDatabase(
          inMemoryDatabasePath,
          options: OpenDatabaseOptions(
            singleInstance: false,
            version: 13,
            onCreate: (db, _) => IslandStore.create(db),
          ),
        );
        node = OfflineNode();
        await node.open();
        addTearDown(() async {
          await node.dispose();
          await db.close();
          await app.closeForTesting();
          messenger.setMockMethodCallHandler(channel, null);
          PathProviderPlatform.instance = old;
          await root.delete(recursive: true);
        });
        store = IslandStore(open: () async => db);
        now = DateTime.now();
        events = [];
        posts = [];
        calls = 0;
        offlineImage = false;
        earlyEvent = false;
        draft = '拍好了，给你看看。';
        await store.save(source, {
          'id': source,
          'name': '小蓝',
          'coinRate': '0.01',
        }, now);
        await store.setEnabled(source, true);
        await store.autonomy(source, true);
        await store.configure(source, 300, islandQuotas);
        service = IslandService(
          store: store,
          clock: () => now,
          dshTransport: node,
          readCredential: () async => jsonEncode({
            'id': source,
            'nonce': nonce,
            'token': 'fbo_offline',
          }),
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
                expect(jsonEncode(messages), isNot(contains(oid)));
                calls++;
                return {'text': draft};
              },
          client: IslandClient(
            open: () => MockClient((req) async {
              final p = req.url.pathSegments.last;
              if (p == 'file') {
                if (offlineImage) throw http.ClientException('offline');
                expect(req.headers.containsKey('Authorization'), isFalse);
                return http.Response.bytes(
                  await _photoBytes(),
                  200,
                  headers: {'content-type': 'image/png'},
                );
              }
              if (req.method == 'POST') posts.add(p);
              if (earlyEvent && p == 'photo') await event();
              final result = switch (p) {
                'status' => {
                  'fish_id': source,
                  'state': 'ready',
                  'town_name': '小蓝',
                },
                'photo' || 'paint_social' => {
                  'ok': true,
                  'order_id': oid,
                  'state': 'making',
                },
                'song' => {'order_id': oid, 'state': 'finding'},
                'bonds' => {
                  'friends': [
                    {'name': '小雨', 'fish_id': 'f_2'},
                  ],
                },
                'phone' || 'record' || 'lobby' => {'ok': true},
                'album' => {
                  'items': [item],
                  'fish_id': source,
                },
                'events' => {'items': events, 'next': 10},
                _ => throw StateError('unexpected $p'),
              };
              return http.Response.bytes(
                utf8.encode(jsonEncode(result)),
                200,
                headers: {'content-type': 'application/json'},
              );
            }),
          ),
        );
        photos = IslandPhotoLibrary(database: app);
        reports = IslandReports(app, service: service);
        stories = IslandStories(app, service: service);
      });

      test(
        'failed original retry sends one photo and does not order twice',
        () async {
          await ownerPhoto();
          await event();
          await service.syncIslandPhotos(library: photos);
          offlineImage = true;
          expect(await reports.deliverOne(), isNull);
          expect((await queue()).single['report'], 'pending');
          expect(calls, 0);
          offlineImage = false;
          now = now.add(const Duration(minutes: 2));
          final message = await reports.deliverOne();
          expect(message?.attachments, hasLength(1));
          expect((await queue()).single['report'], 'sent');
          expect(await reports.deliverOne(), isNull);
          expect(await app.companionAlbumItems(), isEmpty);
          expect(posts, ['photo']);
        },
      );
      for (final delivery in ['event', 'album', 'event before ACK']) {
        test(
          '$delivery completes the order with exactly one original, no second story or charge',
          () async {
            earlyEvent = delivery == 'event before ACK';
            await ownerPhoto();
            if (delivery == 'event') {
              await event();
            } else if (delivery == 'album') {
              await store.save(
                source,
                {'id': source},
                now,
                album: {
                  'items': [item],
                },
              );
            }
            expect(
              (await db.query('island_media_requests')).single['phase'],
              'done',
            );
            expect(await displayed(), '已完成');
            expect((await db.query('island_album_inbox')).single['oid'], oid);
            expect(await reports.deliverOne(), isNull);
            await service.syncIslandPhotos(library: photos);
            expect(await stories.offer(now), isNull);
            final message = await reports.deliverOne();
            expect(message?.content, draft);
            expect(
              message!.attachments.single.source,
              startsWith('assistant_album_image:'),
            );
            expect((await queue()).single['report'], 'sent');
            await store.save(
              source,
              {'id': source},
              now,
              album: {
                'items': [item],
              },
            );
            expect(await reports.deliverOne(), isNull);
            expect(await stories.offer(now), isNull);
            expect((await db.query('media_orders')).single['state'], 'done');
            expect(posts, ['photo']);
            expect(calls, 1);
          },
        );
      }

      for (final type in ['paint', 'song']) {
        test(
          'owner $type uses the order receipt and sends one completion message',
          () async {
            final result = await service.dshInvoke(
              nonce,
              'fishbowl_town_friends',
              type == 'song'
                  ? {'do': 'song', 'to': '小雨', 'song': '秋天'}
                  : {'do': 'paint', 'venue_id': 'P-0001', 'wish': '桥边的树'},
              messageId: 'owner_turn',
              effectId: 'effect',
              cancelled: live,
            );
            expect(posts, [
              type == 'paint' ? 'paint_social' : 'song',
            ], reason: '$result');
            expect(await displayed(), type == 'paint' ? '制作中' : '查找中');
            expect((await queue()).single['report'], 'pending');
            expect(await reports.deliverOne(), isNull);
            await event(what: '${type}_done');
            expect(await displayed(), '已完成');
            expect(
              (await db.query('island_media_requests')).single['phase'],
              'done',
            );
            if (type == 'paint') {
              expect(await reports.deliverOne(), isNull);
              now = now.add(const Duration(minutes: 16));
            }
            draft = type == 'paint' ? '画好了。' : '歌唱完了。';
            expect((await reports.deliverOne())?.content, draft);
            expect(await reports.deliverOne(), isNull);
            expect(await stories.offer(now), isNull);
            expect(posts, hasLength(1));
            expect(calls, 1);
          },
        );
      }

      test(
        'owner asks for an original before background indexing, then commits it',
        () async {
          await ownerPhoto();
          final attached = <String>[];
          await service.queueIslandPhoto(
            nonce,
            '最新',
            library: photos,
            attach: (id) async {
              attached.add(id);
            },
          );
          expect(attached, hasLength(1));
          expect((await queue()).single['report'], 'pending');
          await service.islandImagesDelivered(nonce, attached);
          await event();
          expect((await queue()).single['report'], 'sent');
          expect(await reports.deliverOne(), isNull);
          expect(await stories.offer(now), isNull);
          expect(calls, 0);
        },
      );

      test(
        'switching off autonomy keeps a pending refund but never reorders',
        () async {
          await ownerPhoto();
          await service.setAutonomous(nonce, false);
          expect(await reports.deliverOne(), isNull);
          await store.save(
            source,
            {'id': source},
            now,
            album: {
              'given_back': [
                {'order_id': oid, 'kind': 'photo', 'state': 'refunded'},
              ],
            },
          );
          draft = '这次拍照的钱退回来了。';
          expect((await reports.deliverOne())?.content, draft);
          await store.autonomy(source, true, binding: nonce);
          expect(await reports.deliverOne(), isNull);
          expect((await queue()).single['report'], 'sent');
          expect(posts, ['photo']);
          expect(calls, 1);
        },
      );

      test(
        'a refund supersedes delivery without reporting either stage twice',
        () async {
          await ownerPhoto();
          await event();
          await service.syncIslandPhotos(library: photos);
          expect((await reports.deliverOne())?.content, draft);
          draft = '这次拍照的钱退回来了。';
          Future<void> refund() => store.save(
            source,
            {'id': source},
            now,
            album: {
              'given_back': [
                {'order_id': oid, 'kind': 'photo', 'state': 'refunded'},
              ],
            },
          );
          await refund();
          expect((await queue()).single['report'], 'pending');
          expect(await displayed(), '已退款');
          final correction = await reports.deliverOne();
          expect(correction?.content, draft);
          expect(correction?.attachments, isEmpty);
          await refund();
          expect(await reports.deliverOne(), isNull);
          expect(await stories.offer(now), isNull);
          expect(posts, ['photo']);
          expect(calls, 2);
        },
      );

      test(
        'autonomous original recovers by order with no private notification',
        () async {
          final epoch = (await service.current())!['epoch'] as int;
          expect(
            await service.dshReserve(
              source,
              epoch,
              'auto',
              IslandVerdict(
                payload: const {},
                write: true,
                media: const ['photo'],
              ),
              path: 'photo',
              ref: 'q1',
              autonomous: true,
            ),
            isNull,
          );
          await service.dshSettle(
            source,
            epoch,
            'auto',
            outcome: 'confirmed',
            receipt: {'order_id': oid, 'ok': true, 'state': 'making'},
          );
          await store.save(
            source,
            {'id': source},
            now,
            album: {
              'items': [item],
            },
          );
          await service.syncIslandPhotos(library: photos);
          expect(await queue(), isEmpty);
          expect(await app.companionAlbumItems(), isEmpty);
          final id =
              (await db.query('island_album_inbox')).single['album'] as String;
          expect(IslandPhotoLibrary.remote(id), isTrue);
          expect(await reports.deliverOne(), isNull);
          await event();
          expect(await stories.offer(now), isNotNull);
          expect(calls, 0);
        },
      );
    },
    skip: OfflineNode.available()
        ? false
        : 'A desktop Node runtime with registerHooks is required.',
  );
}
