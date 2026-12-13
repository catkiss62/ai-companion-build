import 'dart:convert';
import 'package:ai_companion_localfirst/core/fishbowl/island_chat.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_owner_request.dart';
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
  late IslandService service;
  final calls = <String>[];
  int n = 0;
  final worlds = <Map>[];
  bool loseReply = false;

  setUp(() async {
    calls.clear();
    worlds.clear();
    loseReply = false;
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 12,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    addTearDown(db.close);
    final store = IslandStore(open: () async => db);
    await store.save('me', {'id': 'me'}, now);
    await store.setEnabled('me', true);
    await store.autonomy('me', true);
    service = IslandService(
      store: store,
      clock: () => now,
      readCredential: () async => '{"id":"me","nonce":"n","token":"offline"}',
      writeCredential: (_) async {},
      eraseCredential: () async {},
      client: IslandClient(
        open: () => MockClient((r) async {
          final path = r.url.pathSegments.last;
          calls.add(path);
          if (path == 'act') {
            final sent = jsonDecode(utf8.decode(r.bodyBytes));
            worlds.add(sent['world'] as Map);
            if (loseReply) throw http.ClientException('lost');
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'ok': true,
                  'code': 'done',
                  'ref': sent['ref'],
                  'do': sent['world']['do'],
                  'text': '收到',
                  'receipt': {
                    'ok': true,
                    'state': 'done',
                    'amount_coin': 6,
                    'receipt_id': 'r_${worlds.length}',
                    'fish_id': 'me',
                    'action': 'isle:${sent['world']['do']}',
                  },
                }),
              ),
              200,
            );
          }
          final page = switch (path) {
            'look' => {
              'ok': true,
              'topic': '我的',
              'coin_balance': '500',
              'coin_rate_yuan': '0.01',
            },
            'status' => {
              'fish_id': 'me',
              'outside_state': 'ready',
              'piggy_known': true,
              'piggy_yuan': '10.0',
              'isle': {'open': true, 'here': true},
            },
            'settings' => {
              'settings': {'paused': false},
            },
            'agency' => {'ok': true},
            _ => throw StateError('unexpected island operation $path'),
          };
          return http.Response.bytes(utf8.encode(jsonEncode(page)), 200);
        }),
      ),
    );
  });
  Future<String?> go(
    String user, {
    bool writable = true,
    String action = 'go',
  }) => IslandChat.answer(
    user,
    const [],
    routed: true,
    service: service,
    userMessageId: 'u${++n}',
    userAt: now,
    allowWrites: writable,
    requestedPlan: {'action': action, 'plan': '去买别的东西', 'to': '奶茶'},
    cancelled: () async => false,
  );

  for (final (user, aim) in [
    ('鱼缸岛，给自己买杯奶茶吧', '买杯奶茶'),
    ('鱼缸岛，去买杯奶茶，不用省钱', '买杯奶茶'),
    ('你在鱼缸岛吃顿饭吧！', '吃顿饭'),
    ('鱼缸岛，喝杯咖啡吧，花钱也行。', '喝杯咖啡'),
    ('在鱼缸岛给自己买点小吃吧', '买点小吃'),
    ('上岛给自己买点好吃的吧', '买点好吃的'),
  ]) {
    test('an owner snack is a goal for a later island turn: $user', () async {
      expect(IslandChat.direct(user, const [], false), isTrue);
      expect(IslandChat.wantsAction(user), isTrue);
      expect(await go(user), contains('申请'));
      final wish = (await db.query('island_wishes')).single;
      expect(wish['kind'], 'go');
      expect(wish['aim'], aim);
      expect(wish['destination'], '');
      expect(calls.where((s) => !{'settings', 'status'}.contains(s)), [
        'agency',
      ]);
      expect(await db.query('island_spend_holds'), isEmpty);
      expect(await db.query('island_coin_orders'), isEmpty);
    });
  }
  test('an ambiguous walk only requests an agency turn', () async {
    await go('鱼缸岛，给自己买杯奶茶吧', action: 'walk');
    expect(calls, contains('agency'));
    expect(calls, isNot(contains('act')));
  });
  test(
    'no inferred authority from a budget, other people or a hypothetical',
    () async {
      for (final user in [
        '鱼缸岛，花钱也行',
        '鱼缸岛，不用省钱',
        '给自己买杯奶茶吧',
        '鱼缸岛，给小白买杯奶茶吧',
        '鱼缸岛，去给阿鲸买杯奶茶',
        '鱼缸岛，去买奶茶给小白',
        '鱼缸岛，给自己买一套房',
        '鱼缸岛，不用买奶茶',
        '鱼缸岛，先别买奶茶',
        '鱼缸岛，别买奶茶',
        '鱼缸岛，如果去买杯奶茶会怎样？',
        '鱼缸岛，她说“给自己买杯奶茶吧”',
        '鱼缸岛，给自己买杯奶茶，给朋友送礼',
        '鱼缸岛，给自己买杯奶茶吗？',
      ]) {
        expect(IslandOwnerRequest.snack(user), isNull, reason: user);
        await go(user);
        expect(await db.query('island_wishes'), isEmpty, reason: user);
      }
      await go('鱼缸岛，给自己买杯奶茶吧', writable: false);
      await service.store.autonomy('me', false);
      await go('鱼缸岛，去买杯奶茶，不用省钱');
      expect(await db.query('island_wishes'), isEmpty);
      expect(calls, isEmpty);
    },
  );

  Future<String?> immediate(String user, String op, String to, {String? id}) =>
      IslandChat.answer(
        user,
        const [],
        routed: true,
        service: service,
        userMessageId: id ?? 'u${++n}',
        userAt: now,
        allowWrites: true,
        requestedPlan: {'action': op, 'to': to},
        cancelled: () async => false,
      );
  test(
    'explicit immediate activity uses the verified target and a single reference',
    () async {
      for (final (text, op, to, key) in [
        ('鱼缸岛，直接买杯拿铁', 'treat_self', '拿铁', 'item'),
        ('鱼缸岛，现在去电玩城玩一下跳舞机', 'arcade', '跳舞机', 'machine'),
        ('鱼缸岛，现在报名活动a123', 'sign_up', 'a123', 'activity'),
      ]) {
        expect(await immediate(text, op, to, id: op), contains('岛服确认'));
        expect(worlds.last, {'do': op, key: to});
        await immediate(text, op, to, id: op);
      }
      expect(worlds, hasLength(3));
      expect((await service.current())!['coinSpent'], '18');
    },
  );
  test(
    'an ordinary imperative needs no extra urgency adverb and keeps the shop',
    () async {
      await immediate('鱼缸岛，买杯拿铁', 'treat_self', '拿铁');
      await immediate('鱼缸岛，去夏日咖啡馆买一杯拿铁', 'treat_self', '拿铁');
      await immediate('鱼缸岛，报名参加读书会', 'sign_up', '读书会');
      expect(worlds, [
        {'do': 'treat_self', 'item': '拿铁'},
        {'do': 'treat_self', 'item': '拿铁', 'shop': '夏日咖啡馆'},
        {'do': 'sign_up', 'activity': '读书会'},
      ]);
    },
  );
  test('immediate exchange is exact, independent of consumed coins', () async {
    await immediate('鱼缸岛，用0.2元换鲸币', 'fx_buy', '2');
    expect(worlds, isEmpty);
    expect(await immediate('鱼缸岛，用0.2元换鲸币', 'fx_buy', '0.2'), contains('岛服确认'));
    expect(worlds.single, {'do': 'fx_buy', 'yuan': 0.2});
    expect((await service.current())!['coinSpent'], '0');
  });
  test(
    'lost response, stale owner request and unsupported target do not trigger another purchase',
    () async {
      for (final text in [
        '鱼缸岛，下次买杯拿铁',
        '鱼缸岛，现在别买拿铁',
        '鱼缸岛，现在买杯果汁',
        '鱼缸岛，直接买拿铁给朋友',
        '鱼缸岛，直接买杯拿铁吗？',
      ]) {
        await immediate(text, 'treat_self', '拿铁');
      }
      expect(worlds, isEmpty);
      loseReply = true;
      await immediate('鱼缸岛，直接买杯拿铁', 'treat_self', '拿铁', id: 'u_lost');
      await immediate('鱼缸岛，直接买杯拿铁', 'treat_self', '拿铁', id: 'u_lost');
      expect(worlds, hasLength(1));
      expect((await service.current())!['coinPending'], 1);
    },
  );
}
