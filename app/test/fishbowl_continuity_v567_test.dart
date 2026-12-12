import 'dart:convert';
import 'package:ai_companion_localfirst/core/fishbowl/island_chat.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  late Database db;
  late String nonce;
  late IslandService service;
  late DateTime now;
  late List<http.Request> calls;
  late List<Map<String, dynamic>> responses;
  late List<Map<String, dynamic>> receipts;
  late List<String> prompts;
  int count(String key) =>
      calls.where((r) => r.url.pathSegments.last == key).length;
  Future<String?> chat(
    String text, {
    String id = 'm1',
    List<String> recent = const ['小鲸鱼：我在鱼缸岛的小镇民宿'],
    bool allow = true,
    DateTime? at,
  }) => IslandChat.answer(
    text,
    recent,
    routed: false,
    cancelled: () async => false,
    service: service,
    userMessageId: id,
    userAt: at ?? now,
    allowWrites: allow,
  );
  bool onIsland = true;
  setUp(() async {
    onIsland = true;
    calls = [];
    responses = [];
    now = DateTime.utc(2026, 12, 12, 10);
    receipts = [];
    prompts = [];
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 6,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    String? token;
    service = IslandService(
      clock: () => now,
      store: IslandStore(open: () async => db),
      readCredential: () async => token,
      writeCredential: (s) async {
        token = s;
      },
      eraseCredential: () async {
        token = null;
      },
      decide:
          ({
            required messages,
            required lane,
            required cancelled,
            window,
            fixedHigh = false,
          }) async {
            expect(jsonEncode(messages), isNot(contains('fbo_example')));
            prompts.add(jsonEncode(messages));
            return responses.removeAt(0);
          },
      client: IslandClient(
        open: () => MockClient((r) async {
          calls.add(r);
          final path = r.url.pathSegments.last;
          final body = switch (path) {
            'status' => {
              'fish_id': 'f1',
              'outside_state': 'ready',
              'piggy_known': true,
              'town_name': '丶浅浅',
              'now_at': now.millisecondsSinceEpoch / 1000,

              'isle': {'open': true, 'here': onIsland},
            },
            'static' => {
              'version': 'abc123',
              'blocks': {
                'rules': ['规矩'],
                'verbs': '散步',
              },
            },
            'agency' => {'ok': true},
            'turns' => {
              'turns': [
                {
                  'turn_id': 'ot_abc',
                  'kind': 'agency',
                  'deadline': now.millisecondsSinceEpoch / 1000 + 118,
                  'packet': {
                    'isle': {
                      'within_s': 120,
                      'static': 'abc123',
                      'ask': {'type': 'plan', 'stops': 5},
                    },
                    'messages': [
                      {'role': 'user', 'content': '可去 B-0421 看书。'},
                    ],
                    'reply': {'format': 'json', 'max_chars': 1600},
                  },
                },
              ],
            },
            'ot_abc' => {
              'ok': true,
              'receipt': {
                'receipt_id': 'rc',
                'turn_id': 'ot_abc',
                'state': 'queued',
                'code': 'queued',
                'action': 'isle:plan',
              },
            },
            'receipts' => {'receipts': receipts},
            'settings' => {
              'settings': {'paused': false, 'day_cap_cents': 100},
            },
            'phone' => {'meets': []},
            'album' => {'items': [], 'making': [], 'given_back': []},
            _ => <String, dynamic>{},
          };
          return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
        }),
      ),
    );
    await service.bind('fbo_example');
    nonce = (await service.current())!['binding'] as String;
    await service.enable(nonce, true);
    await service.setAutonomous(nonce, true);
  });
  tearDown(() async => db.close());

  test(
    'private departure, real agency turn, duplicate poll and late receipt across a restore',
    () async {
      await service.synchronizeLineage('old');
      responses.add({'action': 'go', 'plan': '去 B-0421 看书'});
      expect(await chat('鱼缸岛，出门去 B-0421 看书吧'), contains('申请'));
      expect(count('agency'), 1);
      expect(count('act'), 0);
      expect(
        jsonDecode(
          calls.firstWhere((r) => r.url.pathSegments.last == 'agency').body,
        ),
        isEmpty,
      );
      responses.add({
        "action": "none",
        "plan": {
          "doing": "现在去 B-0421 逛逛",
          "meet_new": false,
          "stops": [
            {"go": "B-0421", "do": "look", "stay": 20},
          ],
          "then": "again",
        },
      });
      Future<void> poll() async {
        await service.pollOnce(
          awake: () async => true,
          suggestion: () async => '',
        );
      }

      await poll();
      expect(count('ot_abc'), 1, reason: '${await service.decisions(nonce)}');
      expect(prompts.last, contains('去 B-0421 看书'));
      final payload = jsonDecode(
        calls.firstWhere((r) => r.url.pathSegments.last == 'ot_abc').body,
      )['answer'];
      final answer = payload is String ? jsonDecode(payload) : payload;
      expect(answer['plan']['stops'].first, {
        'go': 'B-0421',
        'do': 'look',
        'stay': 20,
      });
      await poll();
      expect(count('ot_abc'), 1);
      expect(
        await service.decisions(nonce),
        contains(containsPair('state', '在路上')),
      );
      expect(
        (await service.day(nonce, 0)).where((e) => e['label'] == '已完成'),
        isEmpty,
      );
      await service.synchronizeLineage('new');
      expect(await service.islandIntention(nonce), isEmpty);
      await service.retryIslandWish();
      expect(count('agency'), 1);
      receipts.add({
        'receipt_id': 'rc',
        'turn_id': 'ot_abc',
        'state': 'done',
        'ok': true,
        'action': 'isle:plan',
        'ts': now.millisecondsSinceEpoch / 1000,
        'facts': '已到达岛上书店',
        'reason': '已到达岛上书店',
      });
      await service.refresh(nonce);
      await service.refresh(nonce);
      expect(
        (await service.day(nonce, 0)).where((r) => r['label'] == '已完成'),
        hasLength(1),
      );
      expect(
        await service.decisions(nonce),
        contains(containsPair('state', '已完成')),
      );
      expect(await service.chatIdentity('岛上怎么样了'), contains('已到达岛上书店'));
      expect(await service.chatIdentity('今天天气如何'), isEmpty);
      expect(count('agency'), 1);
    },
  );
  test(
    'v5 to v6 upgrade preserves enabled account, historic receipt and active limits',
    () async {
      await service.configure(nonce, 150, {...islandQuotas, 'photo': 4});
      await db.insert('receipts', {
        'fish': 'f1',
        'rid': 'past',
        'at': now.millisecondsSinceEpoch,
        'label': '已完成',
        'action': 'look',
        'detail': '原始记录',
        'spent': '0.01',
      });
      for (final table in [
        'island_decisions',
        'island_runtime',
        'island_album_inbox',
        'island_wishes',
        'island_media_requests',
        'island_social_sends',
      ]) {
        await db.execute('DROP TABLE $table');
      }
      await IslandStore.upgrade(db, 5, 6);
      final profile = await service.store.profile('f1');
      expect(profile['enabled'], true);
      expect(profile['cents'], 150);
      expect((await service.day(nonce, 0)).single['detail'], '原始记录');
      expect(await service.decisions(nonce), isEmpty);
    },
  );
  test(
    'decision retention and diagnostics keep private wording out of reports',
    () async {
      for (int i = 0; i < 34; i++) {
        await service.store.decision(
          'f1',
          'item$i',
          now,
          '行程$i',
          '不导出详情 fbo_example https://testing.invalid/a',
          state: '已完成',
        );
      }
      await service.store.decision('other', 'item31', now, '别的账号', '其他记录');
      final rows = await service.decisions(nonce);
      expect(rows, hasLength(30));
      expect(rows.first['title'], '行程33');
      expect(rows.last['title'], '行程4');
      expect(jsonEncode(rows), isNot(contains('fbo_example')));
      expect(jsonEncode(rows), isNot(contains('testing.invalid')));
      final report = jsonEncode(await service.diagnostics());
      for (final s in ['行程33', '不导出详情', 'fbo_example', '丶浅浅', '其他记录']) {
        expect(report, isNot(contains(s)));
      }
      await service.enable(nonce, false);
      expect(await service.decisions(nonce), hasLength(30));
      expect(await service.chatIdentity('岛上'), isEmpty);
      await service.unbind(nonce);
      await expectLater(service.decisions(nonce), throwsA(isA<IslandError>()));
    },
  );
  test(
    'binding, autonomy switch, budget changes and restored memories stay separate',
    () async {
      expect(
        islandStatus({'fish_id': 'f1', 'state': 'ready'})['state'],
        'ready',
      );
      expect(
        islandStatus({
          'fish_id': 'f1',
          'state': 'ready',
          'outside_state': 'paused',
        })['state'],
        'paused',
      );
      expect(await service.synchronizeLineage('here'), isTrue);
      await db.insert('island_stories', {
        'fish': 'f1',
        'rid': 'old',
        'at': 1,
        'kind': 'photo',
        'detail': '已存的经历',
      });
      Future<int> shared() async =>
          (await db.query('island_stories')).single['shared'] as int;
      await service.configure(nonce, 150, islandQuotas);
      expect(await shared(), 0);
      await service.setAutonomous(nonce, false);
      expect(await service.synchronizeLineage('here'), isFalse);
      expect(await shared(), 0);
      await service.synchronizeLineage('restored');
      expect(await shared(), -1);
      expect((await db.query('island_stories')).single['detail'], '已存的经历');
    },
  );
  test(
    'external art photo finding / done / refunded cannot be charged twice or revived',
    () async {
      Future<void> feed(String state) async {
        await db.transaction(
          (tx) => IslandStore.mergeMediaOrders(tx, 'f1', {
            'items': [
              {
                'paid_by': {'fish_id': 'f1'},
                'kind': 'photo',
                'style': 'art',
                'order_id': 'outside',
                'state': state,
                'created': now.millisecondsSinceEpoch / 1000,
              },
            ],
          }),
        );
      }

      await feed('finding');
      final active = (await service.store.orderCounts('f1', now)).single;
      expect(active['state'], 'making');
      expect(active['category'], 'art');
      await feed('done');
      await feed('making');
      expect(
        (await service.store.orderCounts('f1', now)).single['state'],
        'done',
      );
      await feed('refunded');
      await feed('done');
      expect(await service.store.orderCounts('f1', now), isEmpty);
    },
  );
}
