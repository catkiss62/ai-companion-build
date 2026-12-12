import 'dart:convert';

import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_runner.dart';
import 'package:ai_companion_localfirst/core/agent/fishbowl_tools.dart';
import 'package:ai_companion_localfirst/core/agent/island_private_agent.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_chat.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/platform/android_bridge.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_time_request.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final now = DateTime.utc(2026, 12, 13, 2);
  const newYear = '12月31日23:30去鱼缸岛广场跨年到1月1日01:00';
  IslandTimeRequest? parse(String user) => IslandTimeRequest.parse(user, now);
  test('Beijing anchored clocks, midnight and New Year', () {
    final evening = parse('鱼缸岛23时去广场看看，次日1时回来')!;
    expect(evening.start, DateTime.utc(2026, 12, 13, 15));
    expect(evening.end, DateTime.utc(2026, 12, 13, 17));
    final event = parse(newYear)!;
    expect(event.start, DateTime.utc(2026, 12, 31, 15, 30));
    expect(event.end, DateTime.utc(2026, 12, 31, 17));
    expect(event.minutes, isNull);
    expect(parse('今晚23:50去鱼缸岛参加跨年')!.start, DateTime.utc(2026, 12, 13, 15, 50));
    expect(parse('明晚八点半去岛上玩一个半小时')!.start, DateTime.utc(2026, 12, 14, 12, 30));
    expect(parse('明晚八点半去岛上玩一个半小时')!.minutes, 90);
    expect(parse('明天22:00去岛上玩到凌晨一点')!.end, DateTime.utc(2026, 12, 14, 17));
    expect(parse('半小时后上岛')!.start, now.add(const Duration(minutes: 30)));
    expect(parse('去岛上玩两小时后回来')!.minutes, 120);
    expect(parse('去岛上玩一小时三十分钟')!.minutes, 90);
    expect(parse('去岛上玩1.5小时')!.minutes, 90);
    expect(parse('延期半小时')!.minutes, 30);
    expect(parse('提前结束')!.action, 'stop');
    expect(parse('上岛还剩多久')!.action, 'status');
    expect(parse('鱼缸岛还剩多少饭票'), isNull);
    expect(parse('预约去鱼缸岛玩半小时')!.minutes, 30);
  });
  test('no fallback to immediate departure or unrelated activity', () {
    for (final text in [
      '如果去鱼缸岛玩两小时会怎么样？',
      '假如你去岛上玩两小时',
      '她说“去鱼缸岛玩三小时”',
      '我明天去鱼缸岛玩半小时',
      '先别去鱼缸岛玩两小时',
      '不要取消鱼缸岛预约',
      '不想去上岛玩两小时',
      '去鱼缸岛玩七小时',
      '去鱼缸岛玩0分钟',
      '今天8:30去岛上跨年',
      '今晚去鱼缸岛玩',
      '明天去鱼缸岛玩三小时',
      '12月32日23:50去鱼缸岛',
      '明晚26:00去岛上玩',
      '今晚23:20或23:30去鱼缸岛',
      '晚上八点左右去岛上',
      '明天去鱼缸岛回复阿鲸',
      '下次去鱼缸岛书店看看',
      '约阿鲸明晚八点去鱼缸岛散步',
      '去鱼缸岛玩到今晚23点',
      '明晚8:30去鱼缸岛玩到第二天凌晨5:00',
      '再加400分钟',
    ]) {
      expect(
        const {'start', 'extend', 'stop'}.contains(parse(text)?.action),
        isFalse,
        reason: text,
      );
    }
    expect(IslandChat.direct('再加半小时', ['我们在鱼缸岛逛街'], false), isTrue);
    expect(IslandChat.direct('延长半小时', ['我们在游戏厅'], false), isFalse);
    expect(
      IslandChat.direct('提前结束', ['之前去过鱼缸岛', '说说别的', '今天在看电影'], false),
      isFalse,
    );
  });

  group('actual private tool execution', () {
    late Database db;
    late AppDatabase app;
    late IslandService service;
    late IslandPrivateAgent agent;
    final results = <AgentToolResult>[];
    bool rest = false;
    setUp(() async {
      FlutterSecureStorage.setMockInitialValues({});
      app = await AppDatabase.createForTesting(databaseFactoryFfi);
      db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          singleInstance: false,
          version: 9,
          onCreate: (db, _) => IslandStore.create(db),
        ),
      );
      final store = IslandStore(open: () async => db);
      await store.save('me', {'id': 'me'}, now);
      await store.setEnabled('me', true);
      await store.autonomy('me', true);
      rest = false;
      service = IslandService(
        store: store,
        clock: () => now,
        resting: () async => rest,
        client: IslandClient(
          open: () => MockClient(
            (r) async => throw StateError('no live calls for timers'),
          ),
        ),
        readCredential: () async =>
            jsonEncode({'nonce': 'n', 'id': 'me', 'token': 'offline'}),
        writeCredential: (_) async {},
        eraseCredential: () async {},
      );
      results.clear();
    });
    tearDown(() async {
      await app.closeForTesting();
      await db.close();
    });
    Future<String?> chat(
      String user,
      String op,
      String id, {
      DateTime? sent,
      bool allow = true,
      String tool = 'outing',
      List<String> recent = const [],
    }) async {
      agent = IslandPrivateAgent(
        service: service,
        user: user,
        recent: recent,
        messageId: id,
        messageAt: sent ?? now,
        cancelled: () async => false,
        routed: false,
        allowWrites: allow,
        restoreEpoch: 'x',
      );
      final runner = AgentToolRunner(db: app, android: AndroidBridge.instance);
      var called = false;
      return agent.run(
        rounds: 3,
        calls: 4,
        plan: (messages, tools) async {
          final first = !called;
          called = true;
          return (
            reasoning: '',
            calls: [
              if (first)
                DeepSeekToolCall(
                  id: 'call_$id',
                  name: 'fishbowl_$tool',
                  arguments: jsonEncode({
                    'op': op,
                    if (op == 'go') 'plan': '在广场跨年',
                  }),
                ),
            ],
          );
        },
        execute: (task, executor) async {
          final rows = await runner.runPlan(
            task,
            userMessageId: id,
            eventScopeId: 'job_$id',
            latestUserText: user,
            privateIslandExecutor: executor,
            callIndexOffset: results.length,
          );
          results.addAll(rows);
          return rows;
        },
      );
    }

    const context = ['上次提到了鱼缸岛'];
    test(
      'agent picks outing, facts and stored deadline are independent of model text',
      () async {
        expect(await chat(newYear, 'go', 'a'), contains('已预约'));
        final session = (await service.islandSession('n'))!;
        expect(session.fixed, isTrue);
        expect(
          session.start,
          DateTime.utc(2026, 12, 31, 15, 30).millisecondsSinceEpoch,
        );
        expect(
          session.end,
          DateTime.utc(2026, 12, 31, 17).millisecondsSinceEpoch,
        );
        expect(agent.ungrounded('我已经到了'), isTrue);
        expect(await db.query('island_wishes'), isEmpty);
        expect(
          await chat('活动还剩多久？', 'go', 'b', recent: context),
          contains('待出发'),
        );
        expect(results.last.toolId, FishbowlTools.status);
        expect(
          await chat('延长半小时', 'extend', 'c', recent: context),
          contains('已延长'),
        );
        expect((await service.islandSession('n'))!.end, session.end + 1800000);
        expect(
          await chat('提前结束', 'stop', 'd', recent: context),
          contains('已结束'),
        );
        expect((await db.query('island_sessions')).single['state'], 'ended');
        expect(await service.islandSession('n', activeOnly: true), isNull);
      },
    );
    test('timer cannot turn into a trip or a suggestion', () async {
      await chat('如果去鱼缸岛玩两小时会怎样', 'go', 'a');
      await chat('我问你，能不能去鱼缸岛玩两小时？', 'go', 'b');
      await chat('你去鱼缸岛玩两小时', 'suggest', 'c');
      await chat('明晚去鱼缸岛玩两小时', 'go', 'd');
      await chat('明天22:00去鱼缸岛', 'go', 'e', allow: false);
      await chat(
        '去鱼缸岛玩两小时',
        'go',
        'f',
        sent: now.subtract(const Duration(minutes: 16)),
      );
      await chat('鱼缸岛查一下余额', 'extend', 'g');
      expect(await db.query('island_sessions'), isEmpty);
      expect(await db.query('island_wishes'), isEmpty);
      expect(await chat('明天晚上10点去鱼缸岛玩两小时', 'go', 'h'), contains('已预约'));
      final session = (await service.islandSession('n'))!;
      expect(session.duration, 7200000);
      expect(
        session.start,
        DateTime.utc(2026, 12, 14, 14).millisecondsSinceEpoch,
      );
      expect(await db.query('island_wishes'), isEmpty);
    });
    test(
      'plain nighttime outing uses default 15 minutes and never reports arrival',
      () async {
        rest = true;
        expect(await chat('去鱼缸岛出门逛逛', 'go', 'a'), contains('已开启限时上岛'));
        expect(results.last.status, AgentToolStatus.succeeded);
        expect(agent.ungrounded('我已经到达了'), isTrue);
        expect((await service.islandSession('n'))!.duration, 900000);
        expect(await chat('去鱼缸岛逛逛', 'go', 'b'), contains('限时活动还在进行'));
        expect(results.last.status, AgentToolStatus.succeeded);
      },
    );
  });
}
