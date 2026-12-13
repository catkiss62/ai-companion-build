import 'dart:convert';

import 'package:ai_companion_localfirst/core/agent/island_private_agent.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_chat.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final now = DateTime.utc(2026, 12, 13, 2);
  late Database db;
  late IslandService island;
  final sent = <Map>[];
  int turn = 0;
  Future<bool> live() async => false;

  setUp(() async {
    sent.clear();
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 11,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    addTearDown(db.close);
    final store = IslandStore(open: () async => db);
    await store.save('me', {'id': 'me', 'name': '本鲸'}, now);
    await store.setEnabled('me', true);
    await store.autonomy('me', true);
    island = IslandService(
      store: store,
      clock: () => now,
      readCredential: () async => '{"id":"me","nonce":"n","token":"offline"}',
      writeCredential: (_) async {},
      eraseCredential: () async {},
      client: IslandClient(
        open: () => MockClient((request) async {
          final path = request.url.pathSegments.last;
          final data = switch (path) {
            'status' => {
              'fish_id': 'me',
              'town_name': '本鲸',
              'outside_state': 'in_town',
            },
            'settings' => {
              'settings': {'paused': false, 'phone': true},
            },
            'bonds' => {
              'friends': [
                {'fish_id': 'f1', 'name': '阿鲸'},
              ],
            },
            'phone' => {'ok': true, 'outcome': 'sent'},
            _ => throw StateError('unexpected request $path'),
          };
          if (path == 'phone' && request.method == 'POST') {
            sent.add(jsonDecode(utf8.decode(request.bodyBytes)) as Map);
          }
          return http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
        }),
      ),
    );
  });

  Future<String?> chat(String user, String op, {String? body}) async {
    final agent = IslandPrivateAgent(
      service: island,
      user: user,
      recent: const [],
      messageId: 'u${++turn}',
      messageAt: now,
      cancelled: live,
      routed: false,
      allowWrites: true,
      restoreEpoch: 'test',
    );
    var proposed = false;
    return agent.run(
      rounds: 3,
      calls: 4,
      plan: (messages, tools) async {
        if (proposed) return (reasoning: '', calls: <DeepSeekToolCall>[]);
        proposed = true;
        return (
          reasoning: '',
          calls: [
            DeepSeekToolCall(
              id: 'c$turn',
              name: const {'stop', 'extend'}.contains(op)
                  ? 'fishbowl_outing'
                  : 'fishbowl_friends',
              arguments: jsonEncode({
                'op': op,
                if (body != null) ...{'to': '阿鲸', 'text': body},
              }),
            ),
          ],
        );
      },
      execute: (task, execute) async => [
        for (final call in task.calls) await execute(call),
      ],
    );
  }

  Future<void> seedErrand() async {
    final ms = now.millisecondsSinceEpoch;
    await db.insert('island_errands', {
      'ref': 'e',
      'fish': 'me',
      'binding': 'n',
      'epoch': (await island.store.profile('me'))['epoch'],
      'born': ms,
      'due': ms,
      'expires': ms + 86400000,
      'schedule': 'date',
      'task': 'reply',
    });
    for (final name in ['阿鲸', '小白']) {
      await db.insert('island_errand_people', {
        'ref': 'e',
        'peer': name == '阿鲸' ? 'f1' : 'f2',
        'name': name,
        'kind': 'phone',
        'incoming': 0,
      });
    }
  }

  Future<List<Object?>> stages() async => [
    for (final row in await db.query('island_errand_people', orderBy: 'peer'))
      row['stage'],
  ];

  for (final phrase in [
    '先别发给阿鲸的回复了',
    '先不发给阿鲸的回复了',
    '给阿鲸的回复先别发了',
    '给阿鲸的回复，先别发了，等我通知',
    '取消给阿鲸的回复',
  ]) {
    test(
      'withdraw only the explicitly stopped pending reply: $phrase',
      () async {
        await seedErrand();
        final user = '鱼缸岛，$phrase。';
        expect(IslandChat.errandOperation(user, const []), 'withdraw');
        // The user does not need the planner to agree to withdraw.
        expect(await chat(user, 'phone', body: '你好呀'), contains('已撤回'));
        expect(await stages(), ['cancelled', 'waiting']);
        expect(sent, isEmpty);
      },
    );
  }
  test('negated cancellation never withdraws a pending reply', () async {
    await seedErrand();
    for (final phrase in [
      '别把给阿鲸的回复取消了',
      '不要将给阿鲸的回复撤回',
      '不要取消给阿鲸的回复',
      '给阿鲸发条私信，先别发了。',
      '假如先别发给阿鲸的回复呢？',
    ]) {
      final user = '鱼缸岛，$phrase';
      expect(IslandChat.errandOperation(user, const []), isNot('withdraw'));
      await chat(user, 'withdraw');
      expect(await stages(), ['waiting', 'waiting'], reason: user);
    }
  });
  test('a day selector cannot cancel a different pending day', () async {
    await seedErrand();
    await chat('鱼缸岛，明天先别发给阿鲸的回复了。', 'withdraw');
    expect(await stages(), ['waiting', 'waiting']);
    await chat('鱼缸岛，今天先别发给阿鲸的回复了。', 'withdraw');
    expect(await stages(), ['cancelled', 'waiting']);
  });
  test(
    'a review request and unparsed suffix cannot be treated as permission',
    () async {
      for (final suffix in [
        '写完给我看看再决定',
        '发之前让我把把关',
        '写好拿来我瞧瞧',
        '先给我看看',
        '先问我',
        '说下午好，写完给我看看再决定',
      ]) {
        final user = '鱼缸岛，给阿鲸发条私信，$suffix。';
        await chat(user, 'phone', body: '下午好');
        expect(sent, isEmpty, reason: suffix);
      }
      await chat('鱼缸岛，给阿鲸发条私信。', 'phone', body: '下午好');
      expect(sent.single['text'], '下午好');
    },
  );
  for (final relay in ['转告她', '帮我转达给她', '告诉她']) {
    test('preserve the requested relay body: $relay', () async {
      final user = '鱼缸岛，给阿鲸发条私信，$relay我在码头等她。';
      await chat(user, 'phone', body: '我在广场等你');
      expect(sent, isEmpty);
      await chat(user, 'phone', body: '我在码头等她。');
      expect(sent.single['text'], '我在码头等她。');
    });
  }
  Future<void> book(int day) async {
    final result = await island.changeIslandSession(
      'n',
      'start',
      messageId: 's$day',
      cancelled: live,
      startAt: DateTime.utc(2026, 12, day, 12),
      minutes: 30,
      aim: '去广场散步',
    );
    expect(result, startsWith('已预约'));
  }

  Future<List<IslandSession>> open() async =>
      (await island.scheduledSessions('n')).where((s) => !s.finished).toList();
  test(
    'mismatched and negated changes leave the only reservation intact',
    () async {
      await book(13);
      final before = (await open()).single;
      for (final (phrase, op) in [
        ('取消明晚八点的上岛预约', 'stop'),
        ('取消明天上午十点的预约', 'stop'),
        ('别把今天的上岛预约取消了', 'stop'),
        ('取消今晚九点的预约', 'stop'),
        ('取消周末的上岛预约', 'stop'),
        ('半小时后结束上岛', 'stop'),
        ('把明晚八点的上岛预约延长半小时', 'extend'),
        ('别把今天的上岛预约延长半小时', 'extend'),
      ]) {
        await chat('鱼缸岛，$phrase。', op);
        final after = (await open()).single;
        expect(after.ref, before.ref, reason: phrase);
        expect(after.end, before.end, reason: phrase);
      }
    },
  );
  test(
    'the original start time identifies the reservation under transaction',
    () async {
      await book(13);
      await book(14);
      final before = await open();
      await chat('鱼缸岛，取消预约。', 'stop');
      expect(await open(), hasLength(2));
      expect(await chat('鱼缸岛，把明晚八点的上岛预约延长半小时。', 'extend'), contains('已延长'));
      final after = await open();
      expect(after.first.end, before.first.end);
      expect(after.last.end, before.last.end + 1800000);
      expect(await chat('鱼缸岛，取消明晚八点的上岛预约。', 'stop'), contains('已结束'));
      expect((await open()).single.ref, before.first.ref);
      expect(await chat('鱼缸岛，取消今天的预约。', 'stop'), contains('已结束'));
      expect(await open(), isEmpty);
    },
  );
}
