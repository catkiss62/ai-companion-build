import 'support/dsh_events.dart';
import 'package:ai_companion_localfirst/core/agent/dsh_owner.dart';
import 'dart:convert';

import 'package:ai_companion_localfirst/core/agent/island_private_agent.dart';
import 'package:ai_companion_localfirst/core/ai/chat_api_provider.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_client.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_config.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_identity.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_model.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_outbox.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_reports.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'support/legacy_island_stories.dart';
import 'package:ai_companion_localfirst/core/memory/memory_brain.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

http.Response _answer(String text) {
  final data = jsonEncode({
    'choices': [
      {
        'index': 0,
        'delta': {'content': text},
        'finish_reason': 'stop',
      },
    ],
    'usage': {'prompt_tokens': 10, 'completion_tokens': 5, 'total_tokens': 15},
  });
  return http.Response.bytes(
    utf8.encode('data: $data\n\ndata: [DONE]\n\n'),
    200,
    headers: {'content-type': 'text/event-stream; charset=utf-8'},
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const channel = MethodChannel('ai_companion/system');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late AppDatabase app;
  late Database local;
  late IslandService service;
  late IslandOutbox outbox;
  late SecureConfig secure;
  late DateTime now;
  late int epoch;
  late Map<String, dynamic> decision;
  late List<String> decisions;
  late List<Map<String, Object?>> initialMessages;
  late List<http.Request> external;
  late Future<http.Response> Function(http.Request) reply;

  setUp(() async {
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => call.method == 'runtimeProcessEpoch' ? 'outbox' : null,
    );
    FlutterSecureStorage.setMockInitialValues({});
    secure = SecureConfig.forTesting(const FlutterSecureStorage());
    await secure.writeApiKey('first-key');
    await secure.writeChatProvider(ChatApiProvider.aiWangYouGemini);
    await secure.writeAiWangYouApiKey('second-key');
    await secure.writeAiWangYouEndpoint(
      'http://second.invalid/v1/chat/completions',
    );
    await secure.writeAiWangYouModel('second-model');
    await secure.writeThirdChannel(
      const ThirdChannelConfig(
        enabled: true,
        baseUrl: 'http://third.invalid/v1',
        apiKey: 'third-key',
        modelName: 'third-model',
      ),
    );
    app = await AppDatabase.createForTesting(databaseFactoryFfi);
    await app.setSetting('deepseek_model', 'first-model');
    local = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 12,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    final store = IslandStore(open: () async => local);
    now = DateTime.now();
    await store.save('fish1', {'id': 'fish1', 'name': '丶薄荷'}, now);
    await store.setEnabled('fish1', true);
    await store.autonomy('fish1', true);
    epoch = (await store.profile('fish1'))['epoch'] as int;
    decisions = [];
    decision = {'text': '我到公园了。'};
    service = IslandService(
      dshTransport: DshTestTransport(),
      store: store,
      client: IslandClient(
        open: () => throw StateError('unexpected island operation'),
      ),
      clock: () => now,
      readCredential: () async =>
          jsonEncode({'id': 'fish1', 'nonce': 'n', 'token': 'fbo_demo'}),
      writeCredential: (_) async {},
      eraseCredential: () async {},
      decide:
          ({
            required messages,
            required lane,
            required cancelled,
            IslandModelWindow? window,
            bool fixedHigh = false,
          }) async {
            initialMessages = messages;
            decisions.add(lane);
            return decision;
          },
    );
    external = [];
    reply = (_) async => _answer('我到了公园。');
    http.Client transport() => MockClient((request) async {
      if (request.url.path == '/health') {
        return http.Response('{"status":"ok"}', 200);
      }
      external.add(request);
      return reply(request);
    });
    outbox = IslandOutbox(
      secure: secure,
      clientFactory: () => DeepSeekClient(
        secureConfig: secure,
        thirdClientFactory: () => ThirdChannelClient(clientFactory: transport),
        streamClientFactory: transport,
      ),
    );
  });
  tearDown(() async {
    await app.closeForTesting();
    await local.close();
    messenger.setMockMethodCallHandler(channel, null);
  });
  Future<IslandReports> report() async {
    await local.insert('island_wishes', {
      'fish': 'fish1',
      'ref': 'private_ref',
      'born': now.millisecondsSinceEpoch - 1000,
      'expires': now.millisecondsSinceEpoch + 50000,
      'binding': 'n',
      'epoch': epoch,
      'kind': 'go',
      'aim': '散步',
      'destination': '公园',
      'report': 'pending',
      'result_at': now.millisecondsSinceEpoch,
      'phase': 'closed',
      'result': '已到达公园。原始记录不外发',
    });
    return IslandReports(app, service: service, outbox: outbox);
  }

  Future<LegacyIslandStories> story() async {
    // Exercise identity checks inside the daytime sharing window.
    now = now.copyWith(hour: 12, minute: 0, second: 0);
    await local.insert('island_stories', {
      'fish': 'fish1',
      'rid': 'event:visit:1',
      'at': now.millisecondsSinceEpoch,
      'kind': 'visit',
      'detail': '梨子约了柚子和丶薄荷在岛上书店见面，梨子给丶薄荷打了招呼。',
    });
    return LegacyIslandStories(app, service: service, outbox: outbox);
  }

  const wrong = '梨子约了柚子和丶薄荷出来玩，几个人聊了会儿，跟丶薄荷打了招呼。';
  const good = '梨子约了我和柚子去书店，跟我打了招呼。';

  test('name clues never authorize a stranger or rewrite a quotation', () {
    final self = IslandIdentity.fromProfile({'id': 'fish1', 'name': '丶薄荷'});
    final short = IslandIdentity.fromProfile({'id': 'fish1', 'name': '丶茶'});
    expect(short.misattributes('跟茶打了招呼。'), isTrue);
    expect(short.mentions('天气凉了要喝杯茶'), isFalse);
    expect(self.misattributes(wrong), isTrue);
    expect(self.misattributes('「我跟薄荷打了个招呼。」'), isTrue);
    expect(self.misattributes('薄荷还跟我聊了一会儿。'), isTrue);
    for (final line in [
      good,
      '我在岛上叫丶薄荷。',
      '我和薄荷糖店的店主打了招呼。',
      '另一个同名的薄荷跟我见面了。',
      '梨子说：“我跟薄荷打了招呼。”',
      '「她问我是不是叫薄荷。」',
    ]) {
      expect(self.misattributes(line), isFalse, reason: line);
    }
    expect(
      IslandIdentity.fromProfile({
        'id': 'fish2',
        'name': '丶薄荷',
      }, fish: 'fish1').prompt,
      isEmpty,
    );
    for (final name in [
      'fish1',
      'f_1234',
      'fbo_bad',
      'https://example.invalid',
      'a\nb',
    ]) {
      expect(
        IslandIdentity.fromProfile({'id': 'fish1', 'name': name}).prompt,
        isEmpty,
      );
    }
    expect(IslandIdentity.recorded('bad', 'other'), IslandIdentity.empty);
    expect(self.prompt, isNot(contains('fish1')));
  });

  test(
    'the active nickname and short form appear only in relevant chat',
    () async {
      expect(await service.chatIdentity('外面天气怎样？'), isEmpty);
      for (final q in ['我想问问上岛的事', '薄荷约了谁', '岛里有谁呀']) {
        final identity = await service.chatIdentity(q);
        expect(identity, contains('你本人'));
        expect(identity, contains('丶薄荷'));
        expect(identity, contains('"简称":"薄荷"'));
      }
      expect(
        await service.chatIdentity(
          '那不是你吗',
          recentStoryIds: ['fishbowl:fish1:visit'],
        ),
        contains('丶薄荷'),
      );
      expect(
        await service.chatIdentity(
          '那不是你吗',
          recentStoryIds: ['fishbowl:fish2:visit'],
        ),
        isEmpty,
      );
      await service.store.save('fish1', {'id': 'fish1', 'name': '丶海盐'}, now);
      expect(await service.chatIdentity('薄荷约了谁'), isEmpty);
      expect(await service.chatIdentity('海盐约了谁'), contains('丶海盐'));
      await service.enable('n', false);
      expect(await service.chatIdentity('鱼缸岛上有谁'), isEmpty);
    },
  );

  test('third-channel self-as-peer is replaced by a grounded draft', () async {
    final stories = await story();
    final picked = (await stories.offer(now))!;
    final fence = (await app.captureBrainWorkFence())!;
    decision = {'share': true, 'rich': true, 'text': good};
    reply = (_) async => _answer(wrong);
    final m = await stories.share(picked, now, fence);
    expect(decisions, ['fishbowl_event_share']);
    final first = jsonDecode(initialMessages.last['content'] as String) as Map;
    expect(first['岛上事实'], contains('丶薄荷'));
    expect(first['你本人在鱼缸岛的网名'], '丶薄荷');
    expect(first['简称'], '薄荷');
    final body = utf8.decode(external.single.bodyBytes);
    expect(body, contains('丶薄荷'));
    for (final private in [
      'fish1',
      '岛上事实',
      '最近私聊',
      'event:visit',
      'fbo_demo',
      '梨子给丶薄荷',
    ]) {
      expect(body, isNot(contains(private)));
    }
    expect(m?.model, 'first-model');
    expect(m?.content, good);
  });

  test(
    'first draft that treats the speaker as a guest defers safely',
    () async {
      final stories = await story();
      final picked = (await stories.offer(now))!;
      decision = {'share': true, 'rich': true, 'text': wrong};
      final fence = (await app.captureBrainWorkFence())!;
      expect(await stories.share(picked, now, fence), isNull);
      expect(external, isEmpty);
      expect((await local.query('island_stories')).single['shared'], 0);
      expect(await stories.offer(now), isNull);
      expect((await local.query('island_report_attempts')).single['n'], 1);
    },
  );

  test(
    'both channel retries retain the nickname and no raw evidence',
    () async {
      final job = await report();
      var second = 0;
      reply = (request) async {
        if (request.url.host == 'third.invalid' || ++second == 1)
          return http.Response('{}', 503);
        return _answer('我跟薄荷打了招呼。');
      };
      final m = await job.deliverOne();
      expect(m?.content, '我到公园了。');
      expect(m?.model, 'first-model');
      expect(external, hasLength(3));
      expect(decisions, ['fishbowl_task_result']);
      expect(jsonEncode(initialMessages), contains('你本人在鱼缸岛的网名'));
      for (final req in external) {
        final body = utf8.decode(req.bodyBytes);
        expect(body, contains('丶薄荷'));
        expect(body, isNot(contains('原始记录不外发')));
        expect(body, isNot(contains('fish1')));
      }
    },
  );

  test(
    'new memory keeps intact wording and name evidence through rename',
    () async {
      final stories = await story();
      await stories.remember();
      final db = await app.database;
      final row = (await db.rawQuery(
        "SELECT source,content,source_context_json FROM memory_items WHERE source LIKE 'fishbowl:%'",
      )).single;
      expect(row['content'], contains('我的岛上网名是「丶薄荷」'));
      expect(row['content'], contains('梨子约了柚子和丶薄荷'));
      final ctx = row['source_context_json'];
      expect(IslandIdentity.recorded(ctx, row['source'] as String).name, '丶薄荷');
      expect(
        IslandIdentity.recorded(ctx, 'fishbowl:fish1:different').name,
        isEmpty,
      );
      await service.store.save('fish1', {'id': 'fish1', 'name': '丶海盐'}, now);
      final brain = MemoryBrain(app, island: service);
      final result = brain.formatForPrompt(
        await brain.buildContext('鱼缸岛的书店见面、梨子和柚子'),
      );
      expect(result, contains('我的岛上网名是「丶薄荷」'));
      expect(result, isNot(contains('海盐')));
    },
  );

  test(
    'legacy recall carries identity without changing stored words',
    () async {
      final stories = await story();
      await stories.remember();
      final db = await app.database;
      const old = '我在鱼缸岛的经历：梨子约了柚子和丶薄荷在岛上书店见面。';
      await db.update('memory_items', {
        'content': old,
        'source_context_json': '{}',
      }, where: "source LIKE 'fishbowl:%'");
      final brain = MemoryBrain(app, island: service);
      final ctx = await brain.buildContext('鱼缸岛的书店见面、梨子和柚子');
      final text = brain.formatForPrompt(ctx);
      expect(text, contains('你本人在鱼缸岛的网名'));
      expect(text, contains(old));
      expect(
        (await db.query(
          'memory_items',
          where: "source LIKE 'fishbowl:%'",
        )).single['content'],
        old,
      );
    },
  );

  test(
    'private planner and writer know the speaker without an extra action',
    () async {
      final session = IslandPrivateAgent(
        service: service,
        user: '鱼缸岛，看看鲸遇的朋友',
        recent: const [],
        messageId: 'test',
        messageAt: now,
        cancelled: () async => false,
        owner: DshOwner.parse('鱼缸岛，看看鲸遇的朋友'),
        allowWrites: false,
        restoreEpoch: '',
      );
      var planned = false;
      await session.run(
        rounds: 1,
        calls: 2,
        plan: (messages, tools) async {
          planned = true;
          expect(jsonEncode(messages), contains('丶薄荷'));
          expect(jsonEncode(messages), isNot(contains('fish1')));
          return (reasoning: '', calls: <DeepSeekToolCall>[]);
        },
        execute: (plan, execute) async => throw StateError('no tool requested'),
      );
      expect(planned, true);
      expect(await session.expressionForChat('已核实'), contains('丶薄荷'));
      expect(session.ungrounded(wrong), true);
      expect(session.ungrounded(good), false);
    },
  );
}
