import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/chat_api_provider.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_client.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_config.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_model.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_outbox.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_reports.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_stories.dart';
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
        version: 11,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    final store = IslandStore(open: () async => local);
    now = DateTime.now();
    await store.save('fish1', {'id': 'fish1'}, now);
    await store.setEnabled('fish1', true);
    await store.autonomy('fish1', true);
    epoch = (await store.profile('fish1'))['epoch'] as int;
    decisions = [];
    decision = {'text': '我到公园了。'};
    service = IslandService(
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

  Future<IslandStories> story() async {
    // Exercise writer fallback and commit during a daytime offer.
    now = now.copyWith(hour: 12, minute: 0, second: 0);
    await local.insert('island_stories', {
      'fish': 'fish1',
      'rid': 'event:visit:1',
      'at': now.millisecondsSinceEpoch,
      'kind': 'visit',
      'detail': '岛上书店，原始记录不外发',
    });
    return IslandStories(app, service: service, outbox: outbox);
  }

  test(
    'a report can go to third with second disabled and no tools or raw facts',
    () async {
      await secure.writeChatProvider(ChatApiProvider.deepSeek);
      final reports = await report();
      final message = await reports.deliverOne();
      expect(message?.content, '我到了公园。');
      expect(message?.model, 'third-model');
      expect(external.single.url.host, 'third.invalid');
      final body = utf8.decode(external.single.bodyBytes);
      expect(body, contains('我到公园了'));
      for (final private in [
        'private_ref',
        '原始记录不外发',
        'fbo_demo',
        '最近私聊',
        '"tools"',
      ]) {
        expect(body, isNot(contains(private)));
      }
      expect(await reports.deliverOne(), isNull);
      expect(decisions, ['fishbowl_task_result']);
    },
  );

  test(
    'failed third and once-failed second retry wording only; a story commits once',
    () async {
      decision = {'share': true, 'rich': true, 'text': '书店里有推理小说。'};
      var attempts = 0;
      reply = (r) async {
        if (r.url.host == 'third.invalid' || ++attempts == 1) {
          return http.Response('{}', 503);
        }
        return _answer('这家书店也有推理小说耶。');
      };
      final stories = await story();
      final picked = (await stories.offer(now))!;
      final fence = (await app.captureBrainWorkFence())!;
      final message = await stories.share(picked, now, fence);
      expect(message?.model, 'second-model');
      expect(message?.content, '这家书店也有推理小说耶。');
      expect(await stories.share(picked, now, fence), isNull);
      expect(decisions, ['fishbowl_event_share']);
      expect(external.map((r) => r.url.host), [
        'third.invalid',
        'second.invalid',
        'second.invalid',
      ]);
      expect(
        external.every((r) => !utf8.decode(r.bodyBytes).contains('原始记录不外发')),
        true,
      );
    },
  );

  test(
    'when both external channels fail use the first draft without repeating the decision',
    () async {
      reply = (_) async => http.Response('{}', 503);
      final message = await (await report()).deliverOne();
      expect(message?.model, 'first-model');
      expect(message?.content, '我到公园了。');
      expect(decisions, ['fishbowl_task_result']);
      expect(external.map((r) => r.url.host), [
        'third.invalid',
        'second.invalid',
        'second.invalid',
      ]);
    },
  );

  test('skip remains private; no extra writer or island action', () async {
    decision = {'share': false};
    final stories = await story();
    final picked = (await stories.offer(now))!;
    expect(
      await stories.share(picked, now, (await app.captureBrainWorkFence())!),
      isNull,
    );
    expect(decisions, ['fishbowl_event_share']);
    expect(external, isEmpty);
  });

  test(
    'changing the destination in a rewrite cannot replace the first receipt',
    () async {
      reply = (_) async => _answer('我到了码头。');
      final message = await (await report()).deliverOne();
      expect(message?.model, 'first-model');
      expect(message?.content, '我到公园了。');
      expect(external, hasLength(1));
      expect(decisions, hasLength(1));
    },
  );

  test(
    'lost binding during external reply stops delivery and fallback',
    () async {
      reply = (_) async {
        await service.store.setEnabled('fish1', false);
        return http.Response('{}', 503);
      };
      expect(await (await report()).deliverOne(), isNull);
      expect(external, hasLength(1));
      expect(decisions, hasLength(1));
      expect(await app.recentMessages(), isEmpty);
    },
  );

  test('no external channel uses the first writer once', () async {
    await secure.writeThirdChannel(const ThirdChannelConfig(enabled: false));
    await secure.writeChatProvider(ChatApiProvider.deepSeek);
    final message = await (await report()).deliverOne();
    expect(message?.content, '我到公园了。');
    expect(message?.model, 'first-model');
    expect(external, isEmpty);
    expect(decisions, ['fishbowl_task_result']);
  });

  test('story rewriting cannot invent a purchase or an attachment', () async {
    const first = '今天去书店逛了一圈。';
    decision = {'share': true, 'rich': true, 'text': first};
    reply = (_) async => _answer('今天花了2元买了书，发你照片。');
    final stories = await story();
    final picked = (await stories.offer(now))!;
    final result = await stories.share(
      picked,
      now,
      (await app.captureBrainWorkFence())!,
    );
    expect(result?.content, first);
    expect(result?.model, 'first-model');
    expect(external, hasLength(1));
  });
}
