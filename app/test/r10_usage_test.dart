import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/ai/chat_api_provider.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/final_reply_route.dart';
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_config.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/diagnostics/model_usage_telemetry.dart';
import 'package:ai_companion_localfirst/core/immersive/immersive_room_controller.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _LoopbackHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)..findProxy = (_) => 'DIRECT';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const key = ModelUsageTelemetry.settingKey;
  late AppDatabase db;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
  });
  tearDown(() async {
    await db.closeForTesting();
    FlutterSecureStorage.setMockInitialValues({});
  });

  Future<List<Map>> events() async =>
      (jsonDecode((await db.getSetting(key))!) as List).cast<Map>();

  DeepSeekUsageEvent sample(String id, int input) => DeepSeekUsageEvent(
      attemptId: id, lane: 'agent_tool_planning', executionId: 'one-task',
      provider: 'deepseek', inputTokens: input, outputTokens: 2,
      cacheHitTokens: 0, cacheMissTokens: 0, streaming: true,
      promptShape: const DeepSeekPromptShape(
          messages: [], toolCount: 0, toolCharacters: 0, toolHash: ''));

  test('R10 concurrent attempts survive, repeated reports update one request only', () async {
    await Future.wait([
      for (var i = 1; i <= 8; i++)
        ModelUsageTelemetry.record(db, sample('attempt-$i', i)),
    ]);
    expect((await events()).map((e) => e['input_tokens']), unorderedEquals([1,2,3,4,5,6,7,8]));
    await Future.wait([
      for (var i = 0; i < 3; i++)
        ModelUsageTelemetry.record(db, sample('attempt-3', 30)),
    ]);
    final rows = await events();
    expect(rows.map((e) => e['input_tokens']), unorderedEquals([1,2,30,4,5,6,7,8]));
    expect(rows.every((e) => e['execution_id'] == 'one-task' && e.containsKey('prompt_shape')), isTrue);
    expect(jsonEncode(rows), isNot(contains('attempt-')));
    // Old callers without a request identity must not collapse distinct calls.
    await ModelUsageTelemetry.record(db, sample('', 30));
    await ModelUsageTelemetry.record(db, sample('', 30));
    expect(await events(), hasLength(10));
  });

  test('R10 bounded update preserves old large samples and separate plan receipts', () async {
    final large = List.filled(70000, 'a').join();
    await db.setSetting(key, jsonEncode([
      for (var i = 0; i < ModelUsageTelemetry.maxEvents; i++)
        {'ordinal': i, if (i == 100) 'shape': large},
    ]));
    final at = DateTime.now();
    await Future.wait([
      for (final n in [10, 20]) ...[
        ModelUsageTelemetry.record(db, sample('plan-$n', n)),
        for (var i = 0; i < 2; i++)
          ModelUsageTelemetry.recordPlanAttempt(db, {
            'id': 'plan-$n', 'at': at.millisecondsSinceEpoch, 'lane': 'immersive_reply',
            'usage': {'prompt_tokens': n, 'completion_tokens': 2},
          }),
      ],
    ]);
    final rows = await events();
    expect(rows, hasLength(ModelUsageTelemetry.maxEvents));
    expect(rows.first['ordinal'], 2);
    expect(rows[98]['shape'], large);
    expect(rows.skip(rows.length - 2).map((e) => e['input_tokens']), unorderedEquals([10, 20]));
    expect((await ModelUsageTelemetry.planDaily(db, now: at))['total'],
        {'attempts': 2, 'reported': 2, 'inputTokens': 30, 'outputTokens': 4});
  });

  test('R10 default room client records relay and third-channel counts only', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final base = 'http://127.0.0.1:${server.port}';
    var posts = 0;
    server.listen((r) async {
      await r.drain<void>();
      if (r.uri.path == '/health') {
        r.response.headers.contentType = ContentType.json;
        r.response.write('{"status":"ok"}');
      } else {
        posts++;
        final third = r.uri.path == '/v1/chat/completions';
        r.response.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
        void frame(Map data) => r.response.write('data: ${jsonEncode(data)}\n\n');
        frame({
          'choices': [{'delta': {'content': 'private-answer'}, 'finish_reason': 'stop'}],
          'usage': {'prompt_tokens': 10, 'completion_tokens': 2,
            if (third) 'completion_tokens_details': {'reasoning_tokens': 3}},
        });
        if (!third) frame({'choices': [], 'usage': {'prompt_tokens': 10, 'completion_tokens': 5}});
        r.response.write('data: [DONE]\n\n');
      }
      await r.response.close();
    });
    try {
      await HttpOverrides.runWithHttpOverrides(() async {
        final secure = SecureConfig.instance;
        await secure.writeThirdChannel(ThirdChannelConfig(enabled: true, modelName: 'private-model',
            baseUrl: '$base/v1', apiKey: 'private-key'));
        final room = ImmersiveRoomController(roomId: 'private-room', db: db);
        const messages = [{'role': 'user', 'content': 'private-prompt'}];
        try {
          await room.client.streamChat(
            apiKey: 'private-key', endpoint: '$base/relay', model: DeepSeekModelProfile.flash,
            requestProvider: ChatApiProvider.aiWangYouGemini, modelName: 'private-model',
            effort: ReasoningEffort.high, messages: messages,
            usageLane: 'immersive_reply', usageExecutionId: 'private-room',
          ).drain<void>();
          final third = await room.client.tryThirdChannel(
            messages: messages, route: FinalReplyRoute(secondChannelEnabled: false),
            usageLane: 'immersive_reply', usageExecutionId: 'private-room',
          );
          expect(third?.content, 'private-answer');
        } finally {
          room.dispose();
        }
      }, _LoopbackHttp());
    } finally {
      await server.close(force: true);
    }
    expect(posts, 2);
    final rows = await events();
    expect(rows, hasLength(2));
    expect(rows.first['provider'], ChatApiProvider.aiWangYouGemini.storageValue);
    expect(rows.first['output_tokens'], 5);
    expect(rows.last['provider'], 'third_channel');
    expect(rows.last['total_tokens'], 15);
    for (final row in rows) {
      expect(row['lane'], 'immersive_reply');
      expect(row['usage_latency_ms'], greaterThanOrEqualTo(0));
      for (final field in ['execution_id', 'prompt_shape', 'model_hash', 'endpoint_hash']) {
        expect(row.containsKey(field), isFalse);
      }
    }
    expect(jsonEncode(rows), isNot(contains('private-')));
    expect(jsonEncode(rows), isNot(contains(base)));
    expect(((await ModelUsageTelemetry.planDaily(db))['total'] as Map)['attempts'], 0);
  });
}
