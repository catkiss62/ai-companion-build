import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_turn_policy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Map<String, dynamic> _feed(Map scene) => {
  'kind': 'jingyu',
  'packet': {
    'isle': {'within_s': 120},
    'messages': [
      {'role': 'user', 'content': '【你的鲸遇】${jsonEncode(scene)}'},
    ],
    'reply': {'format': 'json', 'max_chars': 1200},
  },
};

Map<String, dynamic> _game({String game = 'rps', String purpose = 'play'}) => {
  'kind': 'game',
  'packet': {
    'game': game,
    'purpose': purpose,
    'messages': [
      {'role': 'user', 'content': '轮到你出拳。'},
    ],
    'reply': {'format': 'json', 'hint': '{"play":"石头 或 剪刀 或 布","say":"一句话"}'},
  },
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const hi = {'do': 'hi', 'to': '阿岚', 'text': '你也爱喝茶呀'};
  const guest = {'name': '阿岚', 'why': '都常去茶馆'};
  const phone = {'to': 'f2', 'text': '港口有海鸥'};
  const like = {'do': 'like', 'post': 'm1'};
  const candidate = {
    '可以认识的鱼': [guest],
  };
  final check = IslandTurnPolicy.bounded;

  test(
    'AstrBot can greet the named candidate without granting a DM or invitation',
    () {
      for (final field in ['可以认识', '可以认识的鱼']) {
        final feed = {
          field: [guest],
        };
        for (final scene in [
          feed,
          {'鲸遇': feed},
        ]) {
          final turn = _feed(scene);
          expect(
            check(turn, {
              'jy': [
                hi,
                {'do': 'no', 'to': '阿岚'},
                {'do': 'meet', 'to': '阿岚', 'why': '逛店'},
              ],
              'phone': [
                {'to': '阿岚', 'text': '这是一条私信'},
              ],
            }),
            {
              'jy': [hi],
            },
          );
        }
      }
      expect(
        check(
          _feed({
            '动态': [
              {'text': '阿岚'},
            ],
          }),
          {'jy': hi},
        ),
        isEmpty,
      );
    },
  );

  test(
    'a repeated ID is one candidate, but the same name on two fish is ambiguous',
    () {
      Map scene(String other) => {
        '招呼': [
          {
            'from': {...guest, 'fish_id': 'f3'},
          },
        ],
        '可以认识的鱼': [
          {...guest, 'fish_id': other},
        ],
      };
      expect(check(_feed(scene('f3')), {'jy': hi}), {
        'jy': [hi],
      });
      expect(check(_feed(scene('f4')), {'jy': hi}), isEmpty);
      final byId = {...hi, 'to': 'f4'};
      expect(check(_feed(scene('f4')), {'jy': byId}), {
        'jy': [byId],
      });
    },
  );

  test('only RPS play requires a real throw, with optional empty speech', () {
    for (final move in ['石头', '剪刀', '布']) {
      final a = {'play': move, 'say': ''};
      expect(check(_game(), a), a);
    }
    for (final invalid in [
      {'say': '再来'},
      {'play': '锤子'},
      {'play': 2},
      {'play': ' 石头'},
    ]) {
      expect(check(_game(), invalid), isNull);
    }
    expect(check(_game(game: 'chess'), {'play': 'A3'}), {'play': 'A3'});
    expect(check(_game(purpose: 'chat'), {'say': '再来'}), {'say': '再来'});
  });

  group('staged answers, real SQLite and an offline host', () {
    final now = DateTime.utc(2026, 12, 13, 3);
    const id = 'ot_replay';
    late Database db;
    late IslandStore store;
    late IslandService service;
    late String nonce;
    late Map<String, dynamic> turn;
    final drafts = <Map<String, dynamic>>[];
    final bodies = <String>[];
    int runs = 0;
    String failure = '';

    Future<void> poll() async {
      await service.pollOnce(
        awake: () async => true,
        suggestion: () async => '',
      );
    }

    Future<void> reserve(String peer, String name) async {
      final epoch = (await store.profile('f1'))['epoch'];
      final start = now.millisecondsSinceEpoch;
      await db.insert('island_errands', {
        'ref': 'task_1',
        'fish': 'f1',
        'binding': nonce,
        'epoch': epoch,
        'born': start,
        'due': start,
        'expires': start + 60000,
        'schedule': 'now',
        'task': 'hi',
      });
      await db.insert('island_errand_people', {
        'ref': 'task_1',
        'peer': peer,
        'name': name,
        'kind': 'hi',
        'incoming': 0,
      });
    }

    Future<void> cool(String peer) async {
      await db.insert('island_phone_limits', {
        'fish': 'f1',
        'peer': peer,
        'until_ms': now.millisecondsSinceEpoch + 30000,
      });
    }

    setUp(() async {
      runs = 0;
      failure = '';
      drafts.clear();
      bodies.clear();
      turn = _feed({
        ...candidate,
        '动态': [
          {'post': 'm1'},
        ],
        '消息': [
          {'fish_id': 'f2', 'from': '阿鲸', 'text': '你到哪了？'},
        ],
      });
      db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          singleInstance: false,
          version: 1,
          onCreate: (db, _) => IslandStore.create(db),
        ),
      );
      String? credential;
      store = IslandStore(open: () async => db);
      service = IslandService(
        store: store,
        clock: () => now,
        readCredential: () async => credential,
        writeCredential: (s) async {
          credential = s;
        },
        eraseCredential: () async {
          credential = null;
        },
        client: IslandClient(
          open: () => MockClient((r) async {
            final path = r.url.pathSegments.last;
            if (path == id) {
              bodies.add(utf8.decode(r.bodyBytes));
              if (bodies.length == 1) {
                if (failure == 'offline') throw http.ClientException('offline');
                if (failure == 'retry') {
                  await cool('f2');
                  return http.Response('{}', 503);
                }
              }
              return http.Response('{"ok":true}', 200);
            }
            final response = switch (path) {
              'status' => {'fish_id': 'f1', 'outside_state': 'ready'},
              'static' => {
                'version': 'abc123',
                'blocks': {
                  'rules': '正常开放',
                  'verbs': ['walk'],
                },
              },
              'turns' => {
                'turns': [
                  {
                    ...turn,
                    'turn_id': id,
                    'deadline': now.millisecondsSinceEpoch / 1000 + 110,
                  },
                ],
              },
              _ => throw StateError(path),
            };
            return http.Response.bytes(utf8.encode(jsonEncode(response)), 200);
          }),
        ),
        decide:
            ({
              required lane,
              required messages,
              required cancelled,
              window,
              fixedHigh = false,
            }) async {
              runs++;
              return drafts.removeAt(0);
            },
      );
      await service.bind('fbo_test');
      nonce = (await service.current())!['binding'] as String;
      await service.enable(nonce, true);
      await service.setAutonomous(nonce, true);
    });
    tearDown(() => db.close());

    test('unchanged pre-send recovery keeps the original key order', () async {
      const original = {
        'phone': [
          {'text': '港口有海鸥', 'to': 'f2'},
        ],
      };
      expect(
        await store.stageTurn(
          'f1',
          id,
          original,
          now.millisecondsSinceEpoch + 110000,
          now,
        ),
        isTrue,
      );
      await poll();
      await poll();
      expect(runs, 0);
      expect(bodies.single, jsonEncode({'answer': original}));
      expect((await store.savedTurn('f1', id))!['done'], 1);
    });

    test(
      'a pre-send greeting loses authority when the candidate disappears',
      () async {
        const original = {
          'jy': [hi],
        };
        expect(
          await store.stageTurn(
            'f1',
            id,
            original,
            now.millisecondsSinceEpoch + 110000,
            now,
          ),
          isTrue,
        );
        turn = _feed({
          '动态': [
            {'text': '在路上碰到了阿岚'},
          ],
        });
        await poll();
        expect(runs, 0);
        expect(bodies, isEmpty);
        final closed = (await store.savedTurn('f1', id))!;
        expect(closed['sent'], 0);
        expect(closed['done'], 2);
        expect(closed['answer'], jsonEncode(original));
      },
    );

    test(
      'invalid RPS speech alone gets one correction and never defaults to rock',
      () async {
        turn = _game();
        drafts.addAll([
          {'say': '这次我赢'},
          {'play': '布', 'say': ''},
        ]);
        await poll();
        expect(runs, 2);
        expect(jsonDecode(bodies.single)['answer'], {'play': '布', 'say': ''});
      },
    );

    for (final conflict in [
      'queued DM',
      'queued greeting',
      'cooldown',
      'removed candidate',
      'removed post',
      'other peer',
    ]) {
      test('redelivery after lost ACK: $conflict', () async {
        failure = 'offline';
        drafts.add({
          'phone': [phone],
          'jy': [hi, like],
        });
        await expectLater(poll(), throwsA(isA<IslandError>()));
        final first = (await store.savedTurn('f1', id))!;
        expect(first['sent'], 1);
        expect(jsonDecode(bodies.single)['answer'], {
          'phone': [phone],
          'jy': [hi, like],
        });
        switch (conflict) {
          case 'queued DM':
            await reserve('f2', '阿鲸');
          case 'queued greeting':
            await reserve('f3', '阿岚');
          case 'cooldown':
            await cool('f2');
          case 'removed candidate':
          case 'removed post':
            turn = _feed({
              if (conflict != 'removed candidate') ...candidate,
              if (conflict != 'removed post')
                '动态': [
                  {'post': 'm1'},
                ],
              '消息': [
                {'fish_id': 'f2', 'from': '阿鲸'},
              ],
            });
          case 'other peer':
            await reserve('f9', '小栗');
            await cool('f9');
        }
        await poll();
        await poll();
        final after = (await store.savedTurn('f1', id))!;
        expect(after['answer'], first['answer']);
        expect(runs, 1);
        if (conflict == 'other peer') {
          expect(bodies, [bodies.first, bodies.first]);
          expect(after['done'], 1);
        } else {
          expect(bodies, hasLength(1));
          expect(after['done'], 2);
        }
      });
    }

    test(
      'a cooldown added after HTTP 503 also stops the in-loop retry',
      () async {
        failure = 'retry';
        drafts.add({
          'phone': [phone],
        });
        await poll();
        expect(bodies, hasLength(1));
        expect((await store.savedTurn('f1', id))!['done'], 2);
        expect(runs, 1);
      },
    );
  });
}
