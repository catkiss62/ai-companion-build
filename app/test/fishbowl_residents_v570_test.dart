import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_residents.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late IslandClient client;
  late IslandResidents roster;
  late DateTime now;
  late Map album;
  late int reads;
  late bool fail;
  late List<Map> posts;
  const resident = {'id': 'r_isle07', 'name': '同名'};
  const other = {'fish_id': 'p', 'name': '同名', 'kind': 'fish', 'mentor': true};
  const friend = {'fish_id': 'r_isle07', 'name': '星星'};
  const bonds = {
    'friends': [friend, other],
  };
  const scene = {
    '社交': {
      '朋友那边': [friend, other],
    },
  };
  setUp(() {
    reads = 0;
    fail = false;
    posts = [];
    now = DateTime.utc(2026, 12, 12, 8);
    album = {
      'items': [
        {
          'kind': 'photo',
          'state': 'done',
          'order_id': 'sm_old',
          'created': now.millisecondsSinceEpoch ~/ 1000 - 3600,
          'paid_by': {'fish_id': 'me'},
          'with': [friend],
        },
      ],
    };
    client = IslandClient(
      clock: () => now,
      open: () => MockClient((req) async {
        final path = req.url.pathSegments.last;
        if (path == 'residents') {
          expect(req.method, 'GET');
          expect(req.url.path, endsWith('/outside/look/residents'));
          reads++;
          if (fail) return http.Response('{}', 503);
        }
        if (path == 'photo') {
          posts.add(jsonDecode(utf8.decode(req.bodyBytes)) as Map);
        }
        final data = switch (path) {
          'residents' => {
            'ok': true,
            'residents': [
              resident,
              {'id': 'f:another'},
              {'id': 'x', 'kind': 'fish'},
            ],
          },
          'spending' => {'today': '0.00', 'currency': 'CNY'},
          'status' => {
            'fish_id': 'me',
            'outside_state': 'ready',
            'piggy_yuan': '3.15',
            'today_town_spend_yuan': '0.00',
          },
          'settings' => {
            'settings': {'paused': false, 'day_cap_cents': null},
          },
          'social' => {'今天还能花': '2.45', '普通照': '0.25', '艺术照': '0.40'},
          'album' => album,
          'bonds' => bonds,
          'photo' => {
            'order_id': 'sm_${posts.length}',
            'state': 'making',
            'price_yuan': '0.25',
          },
          _ => throw StateError(path),
        };
        return http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
      }),
    );
    roster = IslandResidents.of(client, 'me', 'n');
  });
  test(
    'town ids only, never name, job or mentor; no social I/O for typed or unrelated subjects',
    () async {
      roster.prime({
        '鲸遇': {
          '可以认识': [
            other,
            {'id': 'r:r_isle07'},
          ],
        },
        '店': {
          '朋友那边': [friend],
        },
      }, 'test');
      expect(roster.classify({'id': 'r:r_isle07'}), IslandPeerKind.resident);
      expect(roster.classify({'id': 'f:123'}), IslandPeerKind.fish);
      expect(
        roster.classify({'fish_id': 'f_1', 'mentor': true, 'name': '奶蛙'}),
        IslandPeerKind.unknown,
      );
      expect(roster.classify(friend), IslandPeerKind.unknown);
      expect(reads, 0);
      roster.prime(scene, 'test');
      await Future.wait([roster.refresh('test'), roster.refresh('test')]);
      expect(reads, 1);
      expect(roster.classify(friend), IslandPeerKind.resident);
      expect(roster.classify(other), IslandPeerKind.fish);
      expect(roster.classify({'name': '同名'}), IslandPeerKind.unknown);
      expect(roster.classify({'id': 'x'}), IslandPeerKind.unknown);
      expect(roster.classify({'id': 'another'}), IslandPeerKind.unknown);
      final hints = roster.hints(scene);
      expect(hints, contains('镇民编号：r_isle07'));
      expect(hints, contains('小鱼编号：p'));
      expect(hints, isNot(contains('同名')));
      expect(
        roster.hints({
          '可以认识': [
            {'id': 'r:unsafe 隐私'},
          ],
        }),
        isEmpty,
      );
      expect(
        IslandResidents.of(client, 'me', 'other').classify(friend),
        IslandPeerKind.unknown,
      );
    },
  );
  test(
    'expired directory becomes neutral; failure is throttled independently',
    () async {
      await roster.refresh('test');
      now = now.add(const Duration(hours: 23));
      await roster.refresh('test');
      expect(reads, 1);
      now = now.add(const Duration(hours: 2));
      fail = true;
      await roster.refresh('test');
      await roster.refresh('test');
      expect(reads, 2);
      expect(roster.classify(friend), IslandPeerKind.unknown);
      now = now.add(const Duration(minutes: 16));
      fail = false;
      await roster.refresh('test');
      expect(reads, 3);
      expect(roster.classify(friend), IslandPeerKind.resident);
    },
  );
  test(
    'only previous self-paid, completed, same confirmed residents during 24 hours count',
    () async {
      await roster.refresh('test');
      bool repeats([List people = const ['r_isle07']]) =>
          roster.repeatsPhoto(people, scene, bonds, album, now);
      expect(repeats(), isTrue);
      expect(repeats(['r_isle07', 'p']), isFalse);
      expect(repeats(['unknown']), isFalse);
      final photo = album['items'].single as Map;
      for (final change in [
        {
          'with': [
            {'name': '星星'},
          ],
        },
        {
          'paid_by': {'fish_id': 'other'},
        },
        {'state': 'refunded'},
        {'created': now.millisecondsSinceEpoch ~/ 1000 - 86401},
      ]) {
        album = {
          'items': [
            {...photo, ...change},
          ],
        };
        expect(repeats(), isFalse);
      }
      album = {
        'items': [
          photo,
          {
            ...photo,
            'created': now.millisecondsSinceEpoch ~/ 1000,
            'with': [other],
          },
        ],
      };
      expect(repeats(), isFalse);
    },
  );
  for (final owner in [false, true]) {
    test(
      'paid photo retains owner choice or skips recent autonomous repeat, mixed group unchanged (owner: $owner)',
      () async {
        final db = await databaseFactoryFfi.openDatabase(
          inMemoryDatabasePath,
          options: OpenDatabaseOptions(
            singleInstance: false,
            version: 6,
            onCreate: (db, _) => IslandStore.create(db),
          ),
        );
        addTearDown(db.close);
        final store = IslandStore(open: () async => db);
        await store.save('me', {'id': 'me'}, now);
        await store.setEnabled('me', true);
        await store.autonomy('me', true);
        final island = IslandService(
          client: client,
          store: store,
          clock: () => now,
          readCredential: () async =>
              jsonEncode({'id': 'me', 'token': 'local', 'nonce': 'n'}),
          writeCredential: (_) async {},
          eraseCredential: () async {},
        );
        Future<String> photo(bool explicit, List companions) =>
            island.requestIslandMedia(
              'n',
              'photo',
              explicit ? 'm1' : 'turn:ot${companions.length}',
              {'kind': 'photo', 'with': companions},
              ownerRequest: explicit ? '现在去鱼缸岛请星星一起拍张普通照' : '',
              packet: explicit ? null : {},
              cancelled: () async => false,
            );
        final result = await photo(owner, ['星星']);
        if (owner) {
          expect(result, contains('已接收'));
          expect(posts.single['with'], ['r_isle07']);
          expect(reads, 0);
        } else {
          expect(result, contains('没有下单'));
          expect(posts, isEmpty);
          expect(await store.heldMicros('me'), 0);
          expect(await photo(false, ['星星', 'p']), contains('已接收'));
          expect(posts.single['with'], ['r_isle07', 'p']);
          expect(reads, 1);
        }
      },
    );
  }
}
