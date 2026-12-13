import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/features/fishbowl/island_songs.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const id = 'al_00000000000000a2';
  const url = '/town/api/album/$id/file';
  const song = {
    'item_id': id,
    'kind': 'song',
    'what': '相册歌曲《晴天》',
    'state': 'done',
    'url': url,
  };
  const mp3 = [0x49, 0x44, 0x33, 0x03, 0, 0, 0, 0, 0, 0];
  late Database db;
  late IslandStore store;
  late IslandService service;
  late DateTime now;
  late String nonce;
  late List<Map> items, making, transactions;
  late Map<String, dynamic> social;
  late String spent;
  late int serial;
  late List<String> purchases;
  late List<http.Request> files;
  late http.Response Function() response;

  setUp(() async {
    now = DateTime.utc(2026, 12, 13, 15, 50);
    nonce = 'n';
    serial = 0;
    spent = '0';
    items = [];
    making = [];
    transactions = [];
    purchases = [];
    files = [];
    response = () =>
        http.Response.bytes(mp3, 200, headers: {'content-type': 'audio/mpeg'});
    social = {'今天还能花': '3.00'};
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 1,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    store = IslandStore(open: () async => db);
    await store.save('me', {'id': 'me'}, now);
    await store.setEnabled('me', true);
    await store.autonomy('me', true);
    service = IslandService(
      client: IslandClient(
        open: () => MockClient((request) async {
          if (request.url.path == url) {
            files.add(request);
            return response();
          }
          final route = request.url.pathSegments.last;
          if (['photo', 'song', 'paint_social'].contains(route)) {
            purchases.add(route);
          }
          final data = switch (route) {
            'status' => {
              'fish_id': 'me',
              'outside_state': 'ready',
              'piggy_yuan': '10.00',
              'today_town_spend_yuan': spent,
            },
            'settings' => {
              'settings': {'paused': false, 'day_cap_cents': null},
            },
            'social' => social,
            'album' => {
              'fish_id': 'me',
              'items': items,
              'making': making,
              'given_back': [],
            },
            'bonds' => {
              'friends': [
                {'fish_id': 'f1', 'name': '蓝蓝'},
              ],
            },
            'spending' => {
              'today': spent,
              'currency': 'CNY',
              'fish_id': 'me',
              'items': transactions,
            },
            'song' || 'photo' || 'paint_social' => {
              'order_id': 'sm_${purchases.length}',
              'state': 'making',
            },
            _ => <String, dynamic>{},
          };
          return http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
        }),
      ),
      store: store,
      clock: () => now,
      readCredential: () async =>
          jsonEncode({'id': 'me', 'token': 'fake', 'nonce': nonce}),
      writeCredential: (_) async {},
      eraseCredential: () async {},
    );
  });
  tearDown(() => db.close());

  Future<String> order({String kind = 'photo', Map scene = const {}}) =>
      service.requestIslandMedia(
        'n',
        kind,
        'turn:a${serial++}',
        {
          'kind': kind,
          if (kind == 'song') ...{'to': 'f1', 'title': '晴天'},
          if (kind == 'paint') 'venue_id': 'v1',
        },
        packet: {
          'messages': [
            {'role': 'user', 'content': '【情况】${jsonEncode(scene)}'},
          ],
        },
        cancelled: () async => false,
      );

  test(
    'official media quote works outside the social block after a manual exchange',
    () async {
      spent = '20.00';
      transactions.add({
        'kind': 'isle',
        'amount_yuan': '20.00',
        'ts': now.millisecondsSinceEpoch ~/ 1000,
        'label': '换到 2000 鲸币，付了 ¥20.00 饭票',
      });
      expect(
        await order(
          scene: {
            '拍照点歌': {
              '拍照': {'普通照': '0.26'},
            },
          },
        ),
        contains('已接收'),
      );
      expect(purchases, ['photo']);
      expect(await store.heldMicros('me'), 260000);
    },
  );

  test('matching paint shop quote, no quote from a friend message', () async {
    await order(
      kind: 'paint',
      scene: {
        '小手机': {
          '拍照点歌': {
            '画铺': [
              {'venue_id': 'v1', 'price_yuan': '0.3'},
            ],
          },
        },
      },
    );
    expect(purchases, isEmpty);
    await order(
      kind: 'paint',
      scene: {
        '社交': {
          '拍照点歌': {
            '画铺': [
              {'venue_id': 'v1', 'price_yuan': '0.39'},
            ],
          },
        },
      },
    );
    expect(purchases, ['paint_social']);
    expect(await store.heldMicros('me'), 390000);
  });

  test(
    'unquoted photo must fit the full enforceable social remainder',
    () async {
      await order();
      expect(purchases, isEmpty);
      social['今天还能花'] = '0.32';
      await order();
      expect(purchases, ['photo']);
      expect(await store.heldMicros('me'), 320000);
    },
  );

  test(
    'unclassified photos do not block songs and song deposit is charged once',
    () async {
      await store.configure('me', 100, {...islandQuotas, 'song': 1});
      items.add({
        'order_id': 'old',
        'kind': 'photo',
        'state': 'done',
        'paid_by': {'fish_id': 'me'},
      });
      making.add({'order_id': 'pending', 'kind': 'photo', 'state': 'making'});
      await order(kind: 'song');
      expect(purchases, ['song']);
      expect(await store.heldMicros('me'), 1000000);
    },
  );

  test(
    'a completed undated order blocks one week, including after a rejected attempt',
    () async {
      await store.configure('me', 100, {...islandQuotas, 'photo': 1});
      social['普通照'] = '0.25';
      items.add({
        'order_id': 'old',
        'kind': 'photo',
        'state': 'done',
        'paid_by': {'fish_id': 'me'},
      });
      expect(await order(), contains('没有剩余次数'));
      expect(purchases, isEmpty);
      now = now.add(const Duration(minutes: 20));
      expect(await order(), contains('已接收'));
      expect(purchases, ['photo']);
    },
  );

  Future<void> discover() async {
    await service.queueIslandPhoto('n', '最近');
    expect(files, isEmpty);
  }

  test(
    'only the authenticated official song can be opened, no credential or redirects',
    () async {
      items.addAll([
        {...song, 'url': 'https://external.invalid$url'},
        {...song, 'state': 'finding'},
        {...song, 'private': true},
        {...song, 'fish_id': 'other'},
        {...song, 'kind': 'unknown'},
      ]);
      await discover();
      expect(service.albumSongs('n'), isEmpty);
      items.addAll([song, song]);
      await discover();
      expect(service.albumSongs('other'), isEmpty);
      final choice = service.albumSongs('n').single;
      expect(await service.readAlbumSong('n', choice), mp3);
      final req = files.single;
      expect(req.url, Uri.https('fishbowltown.com', url));
      expect(req.headers['authorization'], isNull);
      expect(req.headers['accept'], 'audio/mpeg');
      expect(req.followRedirects, isFalse);
      response = () {
        nonce = 'new';
        return http.Response.bytes(
          mp3,
          200,
          headers: {'content-type': 'audio/mpeg'},
        );
      };
      await expectLater(
        service.readAlbumSong('n', choice),
        throwsA(isA<IslandError>()),
      );
      expect(service.albumSongs('new'), isEmpty);
    },
  );

  test(
    'a redirect, a JSON error and a disguised non-MP3 response are rejected',
    () async {
      items.add(song);
      await discover();
      final choice = service.albumSongs('n').single;
      for (final res in [
        http.Response(
          '',
          302,
          headers: {'location': 'https://external.invalid'},
        ),
        http.Response('{}', 200, headers: {'content-type': 'application/json'}),
        http.Response(
          '<html>no</html>',
          200,
          headers: {'content-type': 'audio/mpeg'},
        ),
      ]) {
        response = () => res;
        await expectLater(
          service.readAlbumSong('n', choice),
          throwsA(isA<IslandError>()),
        );
      }
      expect(files, hasLength(3));
    },
  );

  testWidgets(
    'no empty player, no autoplay and no song URL passed to Android',
    (tester) async {
      Widget page() => MaterialApp(
        home: Scaffold(
          body: IslandSongTile(service: service, nonce: 'n'),
        ),
      );
      await tester.pumpWidget(page());
      expect(find.text('相册里的歌'), findsNothing);
      items.add(song);
      await tester.runAsync(discover);
      await tester.pumpWidget(page());
      await tester.tap(find.text('相册里的歌'));
      await tester.pumpAndSettle();
      expect(files, isEmpty);
      const channel = MethodChannel('ai_companion/singing_playback');
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return {'duration': 2000, 'position': 0, 'playing': true};
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tester.tap(find.text('相册歌曲《晴天》'));
      await tester.pump();
      // The FFI database replies on the real isolate, while the widget
      // resumes inside the tester's fake clock.
      for (var n = 0; n < 100 && calls.isEmpty; n++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 10));
      }
      await tester.pump(const Duration(milliseconds: 400));
      expect(calls.first.method, 'openIslandSong');
      expect(calls.first.arguments.keys, unorderedEquals(['session', 'bytes']));
      expect(calls.first.arguments['bytes'], mp3);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(calls.last.method, 'close');
      expect(files, hasLength(1));
    },
  );
}
