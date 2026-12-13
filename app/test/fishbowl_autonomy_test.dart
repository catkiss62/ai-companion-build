import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_stories.dart';
import 'dart:async';
import 'dart:convert';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_chat.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_turn_policy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Database db;
  late IslandService service;
  late IslandStore store;
  var now = DateTime.utc(2026, 12, 12, 7);
  var giftBill = '0.10';
  bool giftMidnight = false;
  final calls = <http.Request>[], lanes = <String>[];
  final responses = <Map<String, dynamic>>[];
  String? secret;
  String nonce = '', version = 'abc123';
  bool failAnswer = false;
  Completer<void>? paused, entered;
  Map<String, dynamic> packet = {};
  Future<Duration> poll() =>
      service.pollOnce(awake: () async => true, suggestion: () async => '');
  setUp(() async {
    now = DateTime.utc(2026, 12, 12, 7);
    giftBill = '0.10';
    giftMidnight = false;
    calls.clear();
    lanes.clear();
    responses.clear();
    secret = null;
    paused = null;
    entered = null;
    failAnswer = false;
    version = 'abc123';
    packet = {
      'turn_id': 'ot_abc',
      'kind': 'agency',
      'deadline': now.millisecondsSinceEpoch / 1000 + 118,
      'packet': {
        'isle': {
          'within_s': 120,
          'static': version,
          'ask': {'type': 'plan', 'stops': 5},
        },
        'messages': [
          {'role': 'user', 'content': '可去镜湖。'},
        ],
        'reply': {'format': 'json', 'max_chars': 1600},
      },
    };
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 1,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    store = IslandStore(open: () async => db);
    service = IslandService(
      store: store,
      clock: () => now,
      client: IslandClient(
        open: () => MockClient((r) async {
          calls.add(r);
          final path = r.url.pathSegments.last;
          if (giftMidnight && path == 'spending') {
            now = now.add(const Duration(seconds: 2));
          }
          final body = switch (path) {
            'spending' => {
              'fish_id': 'f1',
              'currency': 'CNY',
              'today': giftBill,
            },
            'social' => {'fish_id': 'f1', '今天还能花': '0.60'},
            'status' => {
              'fish_id': 'f1',
              'outside_state': 'ready',
              'town_name': '丶浅浅',
              'piggy_known': true,
              'piggy_yuan': '1.00',
              'today_town_spend_yuan': '0.0040',
            },
            'static' =>
              r.url.queryParameters['v'] == version
                  ? {'same': true, 'version': version}
                  : {
                      'version': version,
                      'blocks': {
                        'rules': ['当前规矩'],
                        'verbs': '散步',
                      },
                    },
            'turns' => {
              'turns': [packet],
            },
            'look' => {'ok': true, 'text': '镜湖有一家书店'},
            'ot_abc' => {'ok': true},
            'settings' => {
              'settings': {'paused': false, 'day_cap_cents': 100},
            },
            _ => throw StateError(path),
          };
          if (path == 'ot_abc' && failAnswer) {
            failAnswer = false;
            throw http.ClientException('offline');
          }
          return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
        }),
      ),
      readCredential: () async => secret,
      writeCredential: (s) async {
        secret = s;
      },
      eraseCredential: () async {
        secret = null;
      },
      decide:
          ({
            required messages,
            required lane,
            required cancelled,
            window,
            fixedHigh = false,
          }) async {
            lanes.add(lane);
            if (lane == 'fishbowl_event_share') {
              expect(messages.first['content'], contains('JSON'));
              if (responses.isEmpty)
                throw const IslandError('model unavailable');
            }
            expect(jsonEncode(messages), isNot(contains('fbo_test')));
            if (entered != null) {
              entered!.complete();
              await paused!.future;
            }
            return responses.removeAt(0);
          },
    );
    await service.bind('fbo_test');
    nonce = (await service.current())!['binding'] as String;
  });
  tearDown(() => db.close());
  for (final mode in [
    'proposal', 'private', 'friend', 'suffix', 'single', 'duplicate',
    'different', 'conflict',
  ]) {
    test('automatic Jingyu sends only verified speech and decisions: $mode', () async {
      await service.enable(nonce, true);
      await service.setAutonomous(nonce, true);
      final scene = {
        '动态': [{'post': 'm123', '名字': '小栗', 'text': '海边有海鸥'}],
        '小手机': {
          '约你见面': [
            {'from': {'fish_id': 'f2'}, 'meet_id': 'm_one', 'what': '去书店'},
          ],
        },
      };
      packet['kind'] = 'jingyu';
      packet['packet'] = {
        'isle': {'within_s': 120},
        'messages': [
          {'role': 'system', 'content': '根据本轮材料写一条动态或回复。'},
          {'role': 'user', 'content': '【情况】${jsonEncode(scene)}\n你想做什么？'},
        ],
        'reply': {'format': 'json', 'max_chars': 1200},
      };
      const message = {'to': 'f2', 'text': '我看到海鸥啦'};
      Map decision(bool yes) => {
        'to': 'f2',
        'answer': {'meet_id': 'm_one', 'yes': yes},
      };
      final text = switch (mode) {
        'proposal' => '我爱你，做我的男朋友吧',
        'private' => '我的主人在私聊里告诉我小名叫虚构云朵',
        _ => '我不谈恋爱，只做朋友吧',
      };
      final draft = <String, dynamic>{
        if (mode == 'single') 'phone': message
        else if (mode == 'duplicate') 'phone': [message, {'text': message['text'], 'to': 'f2'}]
        else if (mode == 'different') 'phone': [message, decision(true)]
        else if (mode == 'conflict') 'phone': [decision(true), decision(false)]
        else if (mode == 'suffix') 'jy': [{'do': 'like', 'post': 'm123'}]
        else 'jy': [{'do': 'post', 'text': text}],
      };
      responses.addAll([draft, draft]);
      await poll();
      final sent = calls.where((r) => r.url.path.endsWith('/ot_abc'));
      if (const {'proposal','private','conflict'}.contains(mode)) {
        expect(sent, isEmpty);
        expect(lanes, hasLength(2)); // One correction, then withhold.
      } else {
        final actual = jsonDecode(utf8.decode(sent.single.bodyBytes))['answer'];
        expect(actual, mode == 'single' || mode == 'duplicate'
            ? {'phone': [message]} : draft);
        expect(lanes, ['fishbowl_jingyu']);
      }
    });
  }
  for (final mode in ['permitted', 'over budget', 'midnight']) {
    test(
      'a gift checks the individual bill and day before dispatch: $mode',
      () async {
        await service.enable(nonce, true);
        await service.setAutonomous(nonce, true);
        if (mode == 'over budget') giftBill = '0.90';
        if (mode == 'midnight') {
          giftMidnight = true;
          now = DateTime.utc(2026, 12, 31, 15, 59, 59);
          packet['deadline'] = now.millisecondsSinceEpoch / 1000 + 118;
        }
        (packet['packet']['isle'] as Map).remove('ask');
        packet['packet']['messages'] = [
          {
            'role': 'user',
            'content': jsonEncode({
              '社交': {
                '朋友那边': [
                  {'fish_id': 'f2', '名字': '蓝蓝'},
                ],
                '送礼': {'小蛋糕': '0.12'},
              },
            }),
          },
        ];
        responses.add({
          'action': 'none',
          'gift': {'item': '小蛋糕', 'to': 'f2'},
        });
        await poll();
        expect(
          calls.where((r) => r.url.path.endsWith('/spending')),
          hasLength(1),
        );
        final sent = calls.where((r) => r.url.path.endsWith('/ot_abc'));
        if (mode == 'permitted') {
          expect(jsonDecode(sent.single.body)['answer']['gift']['to'], 'f2');
          expect(await store.heldMicros('f1'), 120000);
        } else {
          expect(sent, isEmpty);
          expect(await store.heldMicros('f1'), 0);
        }
      },
    );
  }

  test(
    'one failing story cannot block another, spin or lose the original event',
    () async {
      await service.enable(nonce, true);
      final main = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(main.closeForTesting);
      final stories = IslandStories(main, service: service);
      for (var n = 1; n <= 2; n++) {
        await db.insert('island_stories', {
          'fish': 'f1',
          'rid': 'event:visit:$n',
          'at': now.millisecondsSinceEpoch - n,
          'kind': 'visit',
          'detail': '书店见闻$n',
        });
      }
      final fence = (await main.captureBrainWorkFence())!;
      final first = (await stories.offer(now))!;
      expect(await stories.share(first, now, fence), isNull);
      expect(await stories.share(first, now, fence), isNull);
      expect(lanes.where((l) => l == 'fishbowl_event_share'), hasLength(1));
      final second = (await stories.offer(now))!;
      expect(first.id, isNot(second.id));
      responses.add({'share': false});
      expect(await stories.share(second, now, fence), isNull);
      for (final mins in [2, 10, 30]) {
        expect(await stories.offer(now), isNull);
        now = now.add(Duration(minutes: mins));
        final retry = (await stories.offer(now))!;
        expect(retry.id, first.id);
        if (mins == 2) responses.add({'bad': true});
        expect(await stories.share(retry, now, fence), isNull);
      }
      now = now.add(const Duration(hours: 1));
      expect(await stories.offer(now), isNull);
      expect(
        await db.query('island_stories', where: 'shared=-1 AND memory=0'),
        hasLength(2),
      );
      expect(await db.query('island_report_attempts'), isEmpty);
    },
  );
  test(
    'a confirmed island event is recalled and shared once across a restart, independent of ordinary contact quota',
    () async {
      await service.enable(nonce, true);
      final main = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(main.closeForTesting);
      final stories = IslandStories(main, service: service);
      await db.insert('island_stories', {
        'fish': 'f1',
        'rid': 'event:visit:1',
        'at': now.millisecondsSinceEpoch,
        'kind': 'visit',
        'detail': '在岛上的书店讨论了推理小说',
      });
      await stories.remember();
      await stories.remember();
      final sql = await main.database;
      expect(
        await sql.query(
          'memory_items',
          where: 'source=?',
          whereArgs: ['fishbowl:f1:event:visit:1'],
        ),
        hasLength(1),
      );
      final story = (await stories.offer(now))!;
      final fence = (await main.captureBrainWorkFence())!;
      responses.add({'share': true, 'rich': true, 'text': '岛上那家书店居然也有推理小说。'});
      expect(await stories.share(story, now, fence), isNotNull);
      await db.update('island_stories', {'shared': 0});
      expect(await stories.share(story, now, fence), isNull);
      expect(
        await sql.query('messages', where: 'id=?', whereArgs: [story.id]),
        hasLength(1),
      );
      expect(
        await sql.query(
          'proactive_history',
          where: 'decision=?',
          whereArgs: ['sent'],
        ),
        isEmpty,
      );
      expect(await stories.offer(now), isNull);
    },
  );
  test(
    'incoming phone appointment in a decision or wake uses the real sender and invitation',
    () {
      final packet = {
        'isle': {
          'ask': {'type': 'business'},
        },
        'messages': [
          {
            'role': 'user',
            'content': jsonEncode({
              '小手机': {
                '约你见面': [
                  {
                    'from': {'fish_id': 'f1'},
                    'meet_id': 'm_one',
                    'due': 1797130800,
                    'what': '去书店',
                  },
                ],
              },
            }),
          },
        ],
      };
      final cmd = {
        'phone': [
          {
            'to': 'f1',
            'answer': {'meet_id': 'm_one', 'yes': true},
          },
        ],
      };
      expect(
        IslandTurnPolicy.bounded({
          'kind': 'agency',
          'packet': packet,
        }, cmd)?['phone'],
        cmd['phone'],
      );
      packet['isle'] = {
        'ask': {'type': 'wake'},
      };
      expect(
        IslandTurnPolicy.bounded({
          'kind': 'agency',
          'packet': packet,
        }, cmd)?['phone'],
        cmd['phone'],
      );
      final bad = {
        'phone': [
          {
            'to': 'f2',
            'answer': {'meet_id': 'm_one', 'yes': true},
          },
        ],
      };
      expect(
        IslandTurnPolicy.bounded({
          'kind': 'agency',
          'packet': packet,
        }, bad)?.containsKey('phone'),
        false,
      );
    },
  );
  test(
    'unknown actions are displayed once per ruleset without approving the operation',
    () async {
      await service.enable(nonce, true);
      final epoch = (await store.profile('f1'))['epoch'] as int;
      for (var n = 0; n < 2; n++)
        await store.notice(
          'f1',
          'abcdef',
          'new_feature',
          now,
          blocked: false,
          epoch: epoch,
        );
      expect(
        await db.query('receipts', where: 'label=?', whereArgs: ['当前版本未支持']),
        hasLength(1),
      );
      expect(await db.query('island_spend_holds'), isEmpty);
    },
  );
  test(
    'existing binding remains offline even with guide open; explicit autonomy starts and uses a versioned guide',
    () async {
      await poll();
      expect(calls.map((c) => c.url.pathSegments.last), ['status']);
      await service.enable(nonce, true);
      expect(await service.guide(nonce), contains('当前规矩'));
      await poll();
      expect(calls.where((r) => r.url.path.endsWith('/turns')), isEmpty);
      await service.setAutonomous(nonce, true);
      responses.add({
        'action': 'none',
        'plan': {
          'stops': [
            {'go': '镜湖', 'do': 'look'},
          ],
        },
        'want': '买照片',
      });
      await poll();
      await poll();
      expect(lanes, ['fishbowl_agency']);
      final posts = calls.where((r) => r.url.path.endsWith('/ot_abc')).toList();
      expect(posts.length, 1);
      expect(
        jsonDecode(posts.single.body)['answer'].containsKey('want'),
        false,
      );
      expect((await service.day(nonce, 0)).single['label'], '已交回合');
      version = 'abc124';
      expect(await service.guide(nonce, wanted: version), contains('当前规矩'));
      expect(calls.last.url.queryParameters['v'], 'abc123');
    },
  );
  test(
    'disconnect after submit retries same turn and identical answer without another model call',
    () async {
      await service.enable(nonce, true);
      await service.setAutonomous(nonce, true);
      responses.add({
        'plan': {
          'stops': [
            {'go': '镜湖', 'do': 'look'},
          ],
        },
      });
      failAnswer = true;
      await expectLater(poll(), throwsA(isA<IslandError>()));
      await poll();
      final writes = calls
          .where((r) => r.url.path.endsWith('/ot_abc'))
          .map((r) => r.body)
          .toList();
      expect(writes.length, 2);
      expect(writes[0], writes[1]);
      expect(lanes.length, 1);
    },
  );
  test(
    'switch off then on during inference discards late choice; two engines cannot poll concurrently',
    () async {
      await service.enable(nonce, true);
      await service.setAutonomous(nonce, true);
      paused = Completer();
      entered = Completer();
      responses.add({
        'plan': {
          'stops': [
            {'go': '家', 'do': 'rest'},
          ],
        },
      });
      final pending = poll();
      await entered!.future;
      await poll();
      await service.setAutonomous(nonce, false);
      await service.setAutonomous(nonce, true);
      paused!.complete();
      await pending;
      expect(calls.where((r) => r.url.path.endsWith('/ot_abc')), isEmpty);
      expect(calls.where((r) => r.url.path.endsWith('/turns')).length, 1);
    },
  );
  test(
    'private lookup can decline a suggestion and resolve a shop follow-up without taking a turn',
    () async {
      await service.enable(nonce, true);
      responses.add({'topics': []});
      expect(
        await IslandChat.answer(
          '下次可以去鱼缸岛看看书店',
          [],
          routed: false,
          cancelled: () async => false,
          service: service,
        ),
        isNull,
      );
      responses.addAll([
        {
          'topics': ['店'],
          'near': '镜湖',
        },
        {'reply': '镜湖有一家书店。'},
      ]);
      expect(
        await IslandChat.answer(
          '那家店还开吗？',
          ['鱼缸岛的镜湖'],
          routed: true,
          cancelled: () async => false,
          service: service,
        ),
        contains('书店'),
      );
      expect(jsonDecode(calls.last.body)['read'], {'topic': '店', 'near': '镜湖'});
      expect(calls.where((r) => r.url.path.contains('/turns')), isEmpty);
      expect(lanes, [
        'fishbowl_chat_plan',
        'fishbowl_chat_plan',
        'fishbowl_chat_answer',
      ]);
    },
  );
  test(
    'nested purchase blocked; server deadline and missing rules never create a turn answer',
    () async {
      expect(
        IslandTurnPolicy.bounded(packet, {
          'plan': {
            'stops': [
              {
                'do': 'look',
                'go': '家',
                'media': {'kind': 'art'},
              },
            ],
          },
        }),
        isNull,
      );
      await service.enable(nonce, true);
      await service.setAutonomous(nonce, true);
      packet['deadline'] = now.millisecondsSinceEpoch / 1000 - 1;
      await poll();
      expect(lanes, isEmpty);
      expect(
        await service.pollOnce(
          awake: () async => false,
          suggestion: () async => '',
        ),
        const Duration(seconds: 30),
      );
    },
  );
  test(
    'fractional server charges, concurrent reservations and unresolved midnight holds are respected',
    () async {
      final expires = now.millisecondsSinceEpoch + 120000;
      final results = await Future.wait([
        for (final id in ['a', 'b'])
          store.stageTurn(
            'f1',
            id,
            {},
            expires,
            now,
            reserveCents: 50,
            // This fractional amount is in the server's account ledger.
            // Only a configured website cap applies to that aggregate.
            serverCapCents: 100,
            spentMicros: 4000,
          ),
      ]);
      expect(results.where((v) => v).length, 1);
      expect(
        await store.stageTurn(
          'f1',
          'next',
          {},
          expires,
          now.add(const Duration(days: 1)),
          reserveCents: 51,
          spentMicros: 0,
        ),
        false,
      );
      expect(
        await store.stageTurn(
          'f1',
          'cap',
          {},
          expires,
          now,
          reserveCents: 1,
          spentMicros: 0,
          serverCapCents: 0,
        ),
        false,
      );
    },
  );
  test(
    'official gift quote and friend identity must both be present; other actions are discarded',
    () {
      final data = {
        'kind': 'agency',
        'packet': {
          'messages': [
            {
              'role': 'user',
              'content': jsonEncode({
                '社交': {
                  '朋友那边': [
                    {'fish_id': 'f1', '名字': '阿鲸'},
                  ],
                  '送礼': {'一束小花': '0.12'},
                },
              }),
            },
          ],
        },
      };
      final gift = {'to': 'f1', 'item': '一束小花'};
      expect(
        IslandTurnPolicy.prepare(data, {
          'gift': gift,
          'want': '艺术照',
          'media': {'kind': 'photo'},
        }),
        {'action': 'none', 'gift': gift},
      );
      expect(IslandTurnPolicy.giftPrice(data['packet'] as Map, '一束小花'), 120000);
      expect(
        IslandTurnPolicy.prepare(data, {
          'gift': {'to': '同名陌生鱼', 'item': '一束小花'},
        }),
        {'action': 'none'},
      );
      expect(
        IslandTurnPolicy.prepare(data, {
          'world': {'do': 'fx_buy', 'yuan': 1},
        }),
        {'action': 'none'},
      );
    },
  );
  test(
    'social packet permits friend-only outings and likes; a hidden new photo cannot trigger a purchase',
    () {
      final data = {
        'kind': 'jingyu',
        'packet': {
          'messages': [
            {
              'role': 'user',
              'content':
                  '【情况】' +
                  jsonEncode({
                    '鲸遇': {
                      '动态': [
                        {'动态号': 'p1'},
                      ],
                      '可以约': [
                        {'名字': '阿鲸'},
                      ],
                    },
                    '私信': [
                      {'鱼号': 'f2', 'meet_id': 'm_8', '地点': '镜湖'},
                    ],
                  }),
            },
          ],
        },
      };
      final a = IslandTurnPolicy.prepare(data, {
        'jy': [
          {'do': 'like', 'post': 'p1'},
          {'do': 'meet', 'to': '阿鲸', 'why': '逛店'},
          {'do': 'post', 'text': '一起散步', 'photo': 'new'},
        ],
        'phone': [
          {
            'to': 'f2',
            'answer': {'meet_id': 'm_8', 'yes': true},
          },
          {
            'to': 'f2',
            'answer': {'meet_id': 'm_unknown', 'yes': true},
          },
        ],
      });
      expect((a!['jy'] as List).length, 2);
      expect((a['phone'] as List).length, 1);
      expect(jsonEncode(a), isNot(contains('photo')));
    },
  );

  test(
    'upgrade from +562 preserves a bound fish, decimal budget and disabled sync without going online',
    () async {
      final former = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      try {
        await former.execute(
          'CREATE TABLE fish(id TEXT PRIMARY KEY,status TEXT NOT NULL,synced INTEGER NOT NULL,enabled INTEGER NOT NULL,cents INTEGER NOT NULL,quotas TEXT NOT NULL)',
        );
        await former.insert('fish', {
          'id': 'f_existing',
          'status': '{"id":"f_existing","name":"丶浅浅"}',
          'synced': 17,
          'enabled': 0,
          'cents': 150,
          'quotas': '{}',
        });
        await IslandStore.upgrade(former, 2, 3);
        // This fixture deliberately stops at v3, before the v12 coin ledger.
        final existing = await IslandStore(
          open: () async => former,
        ).profile('f_existing', withBudget: false);
        expect(existing['name'], '丶浅浅');
        expect(existing['cents'], 150);
        expect(existing['enabled'], false);
        expect(existing['autonomous'], false);
      } finally {
        await former.close();
      }
    },
  );
  test(
    'stop releases unsubmitted holds, keeps ambiguous dispatched payments, rejects old budget epoch',
    () async {
      await service.enable(nonce, true);
      await service.setAutonomous(nonce, true);
      final before = (await service.current())!['epoch'] as int;
      final until = now
          .add(const Duration(seconds: 120))
          .millisecondsSinceEpoch;
      for (final id in ['maybe', 'never']) {
        expect(
          await store.stageTurn(
            'f1',
            id,
            {},
            until,
            now,
            reserveCents: 5,
            spentMicros: 0,
          ),
          true,
        );
      }
      expect(await store.dispatch('f1', 'maybe', before), true);
      await service.configure(nonce, 30, islandQuotas);
      expect(await store.dispatch('f1', 'never', before), false);
      await service.setAutonomous(nonce, false);
      expect(await store.heldMicros('f1'), 50000);
      await store.settleHold('f1', 'maybe', {
        'fish_id': 'other',
        'action': 'gift',
        'ok': false,
        'spent_yuan': '0.00',
      });
      expect(await store.heldMicros('f1'), 50000);
      await store.settleHold('f1', 'maybe', {
        'fish_id': 'f1',
        'action': 'gift',
        'ok': false,
        'spent_yuan': '0.00',
      });
      expect(await store.heldMicros('f1'), 0);
    },
  );
}
