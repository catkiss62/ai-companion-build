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
  setUp(() async {
    calls.clear();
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
          final page = switch (path) {
            'status' => {
              'fish_id': 'me',
              'outside_state': 'ready',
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
}
