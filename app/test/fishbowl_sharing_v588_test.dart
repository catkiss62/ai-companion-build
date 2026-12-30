import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/chat_api_provider.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_outbox.dart';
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

class _ObservedIsland extends IslandService {
  _ObservedIsland({
    required super.store,
    required super.clock,
    required super.decide,
  }) : super(
         client: IslandClient(open: () => throw StateError('offline fixture')),
         readCredential: () async =>
             jsonEncode({'id': 'fish1', 'nonce': 'n', 'token': 'fbo_demo'}),
         writeCredential: (_) async {},
         eraseCredential: () async {},
       );

  final counters = <String>[];
  bool failCounters = false;

  @override
  Future<void> islandMetric(String fish, String key, {int amount = 1}) async {
    counters.add(key);
    if (failCounters) throw StateError('diagnostics unavailable');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const channel = MethodChannel('ai_companion/system');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late DateTime now;
  late AppDatabase app;
  late Database local;
  late _ObservedIsland island;
  late IslandOutbox outbox;
  late IslandStories stories;
  late Map<String, dynamic> decision;
  final prompts = <String>[];

  setUp(() async {
    prompts.clear();
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => call.method == 'runtimeProcessEpoch' ? 'sharing' : null,
    );
    FlutterSecureStorage.setMockInitialValues({});
    final secure = SecureConfig.forTesting(const FlutterSecureStorage());
    await secure.writeChatProvider(ChatApiProvider.aiWangYouGemini);
    await secure.writeAiWangYouApiKey('test-key');
    await secure.writeAiWangYouEndpoint(
      'http://second.invalid/v1/chat/completions',
    );
    await secure.writeAiWangYouModel('second-model');
    app = await AppDatabase.createForTesting(databaseFactoryFfi);
    local = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 13,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    now = DateTime.now().copyWith(hour: 12);
    final store = IslandStore(open: () async => local);
    await store.save('fish1', {'id': 'fish1'}, now);
    await store.setEnabled('fish1', true);
    await store.autonomy('fish1', true);
    decision = {'share': true, 'rich': false, 'text': '和朋友一起逛了海边的书店。'};
    island = _ObservedIsland(
      store: store,
      clock: () => now,
      decide:
          ({
            required messages,
            required lane,
            required cancelled,
            window,
            fixedHigh = false,
          }) async {
            prompts.add(messages.first['content'] as String);
            if (decision.isEmpty) throw const IslandError('model unavailable');
            return decision;
          },
    );
    outbox = IslandOutbox(
      secure: secure,
      clientFactory: () => DeepSeekClient(
        secureConfig: secure,
        streamClientFactory: () => MockClient((request) async {
          final body = jsonDecode(utf8.decode(request.bodyBytes)) as Map;
          prompts.add(body['messages'][0]['content'] as String);
          final frame = jsonEncode({
            'choices': [
              {
                'index': 0,
                'delta': {'content': '我和朋友一起逛了家海边书店。'},
                'finish_reason': 'stop',
              },
            ],
          });
          return http.Response.bytes(
            utf8.encode('data: $frame\n\ndata: [DONE]\n\n'),
            200,
            headers: {'content-type': 'text/event-stream; charset=utf-8'},
          );
        }),
      ),
    );
    stories = IslandStories(app, service: island, outbox: outbox);
  });

  tearDown(() async {
    await app.closeForTesting();
    await local.close();
    messenger.setMockMethodCallHandler(channel, null);
  });

  Future<void> event(int index, {bool shared = false}) async {
    await local.insert('island_stories', {
      'fish': 'fish1',
      'rid': 'event:visit:$index',
      'at': now.millisecondsSinceEpoch,
      'kind': 'visit',
      'detail': '海边书店的见闻 $index',
      if (shared) 'shared': now.millisecondsSinceEpoch,
    });
  }

  test(
    'a candidate may lose; only committed shares count and both prompts keep island play independent',
    () async {
      expect(await stories.offer(now), isNull);
      await event(0);
      await stories.offer(now);
      expect(island.counters, ['shareCandidate']);
      expect(prompts, isEmpty);
      final next = (await stories.offer(now))!;
      island.failCounters = true;
      final fence = (await app.captureBrainWorkFence())!;
      final msg = await stories.share(next, now, fence);
      expect(msg?.content, contains('和朋友一起'));
      expect(prompts, hasLength(2));
      expect(prompts, everyElement(contains(IslandOutbox.shareVoice)));
      expect(island.counters, [
        'shareCandidate',
        'shareCandidate',
        'shareSelected',
        'shareSent',
      ]);
      expect(await stories.offer(now), isNull);
      await outbox.compose(
        db: app,
        lane: 'fishbowl_task_result',
        draft: '到了。',
        attached: false,
        cancelled: () async => false,
      );
      expect(prompts, hasLength(3));
      expect(prompts.last, isNot(contains(IslandOutbox.shareVoice)));
    },
  );

  test(
    'decline, eleventh ordinary item, and unavailable model have distinct outcomes',
    () async {
      for (var i = 0; i < 10; i++) {
        await event(i, shared: true);
      }
      final fence = (await app.captureBrainWorkFence())!;
      for (final (index, result, reason) in [
        (10, decision, 'shareNotRich'),
        (11, <String, dynamic>{'share': false}, 'shareSkipped'),
        (12, <String, dynamic>{}, 'shareInterrupted'),
      ]) {
        decision = result;
        island.counters.clear();
        await event(index);
        final next = (await stories.offer(now))!;
        expect(await stories.share(next, now, fence), isNull);
        expect(island.counters, ['shareCandidate', 'shareSelected', reason]);
      }
      expect(prompts, hasLength(3));
    },
  );
}
