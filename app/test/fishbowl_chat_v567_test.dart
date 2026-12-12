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
  late String state;
  late bool cooldown, noWalkReply;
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
    state = 'ready';
    cooldown = noWalkReply = false;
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
            return responses.removeAt(0);
          },
      client: IslandClient(
        open: () => MockClient((r) async {
          calls.add(r);
          final path = r.url.pathSegments.last;
          if (path == 'agency' && cooldown) {
            return http.Response(
              '{"error":"TOWN_RATE_LIMITED","retry_after":31}',
              429,
            );
          }
          if (path == 'act' && noWalkReply) {
            noWalkReply = false;
            throw http.ClientException('disconnected');
          }
          final body = switch (path) {
            'status' => {
              'fish_id': 'f1',
              'outside_state': state,
              'town_name': '小鲸鱼',
              'isle': {'open': true, 'here': onIsland},
            },
            'static' => {
              'version': 'abc123',
              'blocks': {
                'rules': ['规矩'],
                'verbs': '散步',
              },
            },
            'settings' => {
              'settings': {'paused': false},
            },
            'agency' => {'ok': true},
            'act' => {
              'ok': true,
              'do': 'walk',
              'code': 'queued',
              'ref': jsonDecode(r.body)['ref'],
              'receipt': {'receipt_id': 'r123', 'state': 'queued'},
            },
            'look' => {'ok': true, 'text': '地点：民宿'},
            'receipts' => {'receipts': []},
            _ => throw StateError(path),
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
  test('contextual routing separates real island actions from other tasks', () {
    for (final s in [
      '你现在还在小镇民宿里，出门逛逛吧',
      '好，你操作一下，出门随便找个地方看看',
      '你并没有出门',
      '你在鲸鱼岛里根本没有动，一直在家里没出门',
    ]) {
      expect(IslandChat.direct(s, ['鱼缸岛'], false), isTrue, reason: s);
    }
    for (final s in [
      '帮我搜索网页',
      '去游戏厅下棋',
      '上网搜鱼缸岛的插件',
      '我出门买菜了',
      '给我唱首歌',
      '相册里上次拍的照片',
      '我到了',
      '我的位置在哪个省',
    ]) {
      expect(IslandChat.direct(s, ['鱼缸岛'], false), isFalse, reason: s);
    }
  });
  test(
    'preserves first-channel intentions but never invents a successful arrival',
    () async {
      responses.add({
        'action': 'go',
        'plan': '找家店看看',
        'voice': '我想挑家有意思的小店逛逛！',
      });
      final text = await chat('好，你操作一下，出门随便找个地方看看');
      expect(text, contains('小店逛逛'));
      expect(text, contains('申请'));
      responses.add({'action': 'go', 'plan': '去看书', 'voice': '我想去书店，我已经到了酒馆！'});
      final wrong = await chat('去书店逛逛', id: 'new');
      expect(wrong, isNot(contains('酒馆')));
    },
  );
  test('a forced interrupt leaves the original outing available', () async {
    responses.add({'action': 'go', 'plan': '去书店'});
    await chat('去书店逛逛');
    final hint = await service.islandIntention(nonce);
    for (final answer in [
      {
        'wake': {'choice': 'answer'},
      },
      {
        'world': {'do': 'go', 'town': 'isle'},
      },
      {
        'world': {'do': 'door_step'},
      },
      {
        'phone': [
          {'to': 'f2'},
        ],
      },
    ]) {
      await service.islandDecision(nonce, answer, {'ok': true}, hint: hint);
      expect(await service.islandIntention(nonce), hint);
    }
  });
  test(
    'leave the inn asks for one autonomous decision; submitting a plan is not arriving',
    () async {
      responses.add({'action': 'go', 'plan': '出门随便走走'});
      expect(await chat('你现在还在小镇民宿里，出门逛逛吧', recent: []), contains('申请'));
      expect(count('agency'), 1);
      expect(count('act'), 0);
      expect(jsonDecode(calls.last.body), isEmpty);
      final hint = await service.islandIntention(nonce);
      expect(jsonDecode(hint)['自己决定'], '出门随便走走');
      await service.islandDecision(
        nonce,
        {
          'plan': {
            'stops': [
              {'go': '镜湖', 'do': 'look', 'stay': 20},
            ],
          },
        },
        {'ok': true},
        hint: hint,
      );
      expect(jsonDecode(await service.islandIntention(nonce))['待执行'], false);
      expect(await service.islandPrivateStatus(nonce), contains('是否到达需核对'));
      responses.add({'action': 'go', 'plan': '其他安排'});
      expect(await chat('好，你操作一下，出门随便找个地方看看'), contains('没有重复'));
      expect(count('agency'), 1);
    },
  );
  test(
    'correction verifies real location without resubmitting even if model says go',
    () async {
      responses.addAll([
        {'action': 'walk', 'to': '酒馆'},
        {'reply': '我刚才说错了，我还在民宿。'},
      ]);
      expect(await chat('你并没有出门'), contains('民宿'));
      expect(count('look'), 1);
      expect(count('receipts'), 1);
      expect(count('act') + count('agency'), 0);
      responses.addAll([
        {'action': 'go', 'plan': '出门'},
        {'reply': '出门成功！我到了酒馆。'},
      ]);
      expect(await chat('不是，你在鲸鱼岛里根本没有动，一直在家里没出门'), isNot(contains('酒馆')));
      expect(count('act') + count('agency'), 0);
    },
  );
  test(
    'location correction followed by an explicit departure requests one turn',
    () async {
      responses.add({'action': 'go', 'plan': '出门逛一圈'});
      expect(await chat('鱼缸岛你怎么还在家？快出门吧！'), contains('申请'));
      expect(count('agency'), 1);
      expect(count('act'), 0);
    },
  );
  test(
    'a final cancellation after a status question retires pending retries',
    () async {
      cooldown = true;
      responses.add({'action': 'go', 'plan': '出门逛一圈'});
      await chat('鱼缸岛出门逛逛吧');
      expect(await service.islandIntention(nonce), isNotEmpty);
      responses.add({'action': 'cancel'});
      expect(await chat('鱼缸岛还没出门，别去了。', id: 'stop'), contains('收回'));
      now = now.add(const Duration(minutes: 2));
      await service.retryIslandWish();
      expect(await service.islandIntention(nonce), isEmpty);
      expect(count('agency'), 1);
    },
  );
  test(
    'questions and ambiguous negations cannot cancel or launch a new trip',
    () async {
      responses.add({'action': 'go', 'plan': '在镜湖散步'});
      await chat('鱼缸岛去镜湖');
      final original = await service.islandIntention(nonce);
      expect(original, contains('镜湖'));
      for (final (text, action) in [
        ('鱼缸岛你还没出门，出门了吗？', 'go'),
        ('鱼缸岛你还没出门，快出门吧？', 'go'),
        ('你还没出门，别去了', 'walk'),
        ('鱼缸岛你还没出门，别去了吗？', 'cancel'),
        ('你还没出门，我没让你别去', 'cancel'),
        ('你还没出门，不是让你取消行程', 'cancel'),
      ]) {
        responses.addAll([
          {'action': action, 'to': '书店', 'plan': '去书店'},
          {'reply': '岛上显示我还在民宿。'},
        ]);
        expect(await chat(text, id: text), contains('民宿'), reason: text);
        expect(await service.islandIntention(nonce), original, reason: text);
        expect(count('agency') + count('act'), 1, reason: text);
      }
    },
  );
  test(
    'direct island destination accepts names and IDs, never location questions',
    () async {
      for (final (text, to) in [('鱼缸岛去B-1234', 'B-1234'), ('在岛上去书店', '书店')]) {
        expect(IslandChat.direct(text, [], false), isTrue);
        responses.add({'action': 'walk', 'to': to});
        await chat(text, id: text, recent: []);
        expect(calls.last.url.pathSegments.last, 'act');
        expect(jsonDecode(calls.last.body)['world']['to'], to);
      }
      for (final text in ['鱼缸岛去哪里？', '在岛上去书店吗', '别在岛上去书店', '鱼缸岛去书店？']) {
        responses.add({'action': 'walk', 'to': '书店'});
        await chat(text, id: text, recent: []);
        expect(count('act'), 2, reason: text);
        expect(count('agency'), 0, reason: text);
      }
    },
  );
  test(
    'a suggestion is retained without calling agency, expires after six hours',
    () async {
      responses.add({'action': 'suggest', 'wish': '下次去书店'});
      expect(await chat('下次可以去鱼缸岛看看书店'), contains('记下来'));
      final h = jsonDecode(await service.islandIntention(nonce));
      expect(h['他提议'], '下次去书店');
      expect(h['自己决定'], isNull);
      expect(count('agency') + count('act'), 0);
      now = now.add(const Duration(hours: 6));
      expect(await service.islandIntention(nonce), '');
    },
  );
  test('first connection retries after initial heartbeat lag', () async {
    state = 'not_connected';
    responses.add({'action': 'go', 'plan': '去书店看看'});
    expect(await chat('去书店逛逛'), contains('30 秒'));
    expect(count('agency'), 0);
    now = now.add(const Duration(seconds: 30));
    state = 'ready';
    await service.retryIslandWish();
    expect(count('agency'), 1);
  });
  test('a seat in old town must enter the island before walking', () async {
    onIsland = false;
    await service.moveIsland(
      nonce,
      'walk',
      '步行去书店',
      '书店',
      messageId: 'oldseat',
      cancelled: () async => false,
    );
    expect(count('agency'), 1);
    expect(count('act'), 0);
    expect(await service.islandIntention(nonce), contains('书店'));
  });
  test(
    'retry-after is durable and is claimed only once by concurrent workers',
    () async {
      cooldown = true;
      responses.add({'action': 'go', 'plan': '在广场附近走走'});
      expect(await chat('好，你操作一下，出门随便找个地方看看'), contains('31 秒'));
      expect(count('agency'), 1);
      cooldown = false;
      now = now.add(const Duration(seconds: 30));
      await service.retryIslandWish();
      expect(count('agency'), 1);
      now = now.add(const Duration(seconds: 1));
      await service.retryIslandWish();
      expect(count('agency'), 1, reason:'DSH waits an extra two seconds after retry_after');
      now = now.add(const Duration(seconds: 2));
      await Future.wait([service.retryIslandWish(), service.retryIslandWish()]);
      expect(count('agency'), 2);
      await service.retryIslandWish();
      expect(count('agency'), 2);
    },
  );
  test(
    'single walk retries with one unchanged reference; matching terminal receipt releases pin',
    () async {
      noWalkReply = true;
      responses.add({'action': 'walk', 'to': '镜湖'});
      expect(await chat('现在直接走去镜湖'), contains('还没确认到达'));
      final posts = calls
          .where((r) => r.url.pathSegments.last == 'act')
          .toList();
      expect(posts, hasLength(2));
      expect(posts.first.body, posts.last.body);
      expect(count('agency'), 0);
      final ref = jsonDecode(posts.first.body)['ref'];
      final receipt = {
        'action': 'isle:walk',
        'ref': ref,
        'receipt_id': 'r123',
        'state': 'done',
        'ok': true,
        'ts': now.millisecondsSinceEpoch / 1000,
      };
      await db.transaction(
        (txn) => reconcileIslandWish(txn, 'f1', {...receipt, 'fish_id': 'f2'}),
      );
      expect(await service.islandIntention(nonce), isNotEmpty);
      await db.transaction(
        (txn) => reconcileIslandWish(txn, 'f1', {...receipt, 'fish_id': 'f1'}),
      );
      expect(await service.islandIntention(nonce), isEmpty);
      expect((await service.store.decisions('f1')).first['state'], '已完成');
    },
  );
  test(
    'cancelled, disabled, expired and restored wishes never initiate delayed action',
    () async {
      cooldown = true;
      for (final action in ['cancel', 'disabled', 'expired', 'restored']) {
        responses.add({'action': 'go', 'plan': '去散步'});
        await chat('出门逛逛吧', id: 'req-$action');
        final before = count('agency');
        expect(await service.islandIntention(nonce), isNotEmpty);
        switch (action) {
          case 'cancel':
            responses.add({'action': 'cancel'});
            await chat('先别出门了', id: 'cancel');
          case 'disabled':
            await service.setAutonomous(nonce, false);
            await service.setAutonomous(nonce, true);
          case 'expired':
            now = now.add(const Duration(hours: 7));
          case 'restored':
            await service.dropIslandWishes();
        }
        now = now.add(const Duration(minutes: 2));
        await service.retryIslandWish();
        expect(count('agency'), before);
        expect(await service.islandIntention(nonce), isEmpty);
      }
    },
  );
  test('late acknowledgement cannot consume a replacement decision', () async {
    responses.addAll([
      {'action': 'go', 'plan': '去书店'},
      {'action': 'go', 'plan': '去咖啡馆'},
    ]);
    await chat('去书店逛逛', id: 'one');
    final h = await service.islandIntention(nonce);
    await chat('改一下，去咖啡馆逛逛', id: 'two');
    expect(await service.islandIntentionCurrent(nonce, h), false);
    await service.islandDecision(
      nonce,
      {'action': 'none'},
      {'ok': true},
      hint: h,
    );
    expect(await service.islandIntention(nonce), contains('咖啡馆'));
  });
  test(
    'negative, hypothetical, quoted and replayed instructions make no change',
    () async {
      for (final s in [
        '我没让你去鱼缸岛',
        '如果我说去鱼缸岛看看',
        '不要去镜湖',
        '别再去镜湖',
        '她说出门逛逛吧',
        '去鱼缸岛看看，多少钱？',
        '帮我去鱼缸岛买地',
        '我出门去书店看看',
      ]) {
        responses.add({'action': 'go', 'plan': '去书店'});
        await chat(s, id: s);
        expect(count('agency') + count('act'), 0, reason: s);
      }
      responses.add({'action': 'go', 'plan': '出门'});
      await chat('出门逛逛', allow: false);
      expect(count('agency') + count('act'), 0);
      state = 'paused';
      responses.add({'action': 'go', 'plan': '出门'});
      expect(await chat('出门逛逛吧', id: 'paused'), contains('暂停'));
      expect(count('agency') + count('act'), 0);
    },
  );
  test(
    'ground explicit building IDs only for committed work, no new action for a refusal',
    () {
      final m = {
        'plan': {
          'stops': [
            {'go': '民宿', 'do': 'rest'},
          ],
        },
      };
      final t = {
        'packet': {
          'isle': {
            'ask': {'type': 'plan'},
          },
        },
      };
      const h = '{"自己决定":"去 B-0421 逛逛","待执行":true}';
      final out = groundIslandPlan(m, h, t);
      expect(out['plan']['stops'][0]['go'], 'B-0421');
      expect(groundIslandPlan(m, '{"他提议":"去 B-0421 逛逛"}', t), same(m));
      expect(
        groundIslandPlan({...m, 'wish': 'blocked'}, h, t)['plan'],
        m['plan'],
      );
    },
  );
}
