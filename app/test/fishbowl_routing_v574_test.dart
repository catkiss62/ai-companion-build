import 'support/dsh_process.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/ai/chat_api_provider.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/durable_generation_runner.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_client.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_config.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

http.Response _event(String text, {bool lookup = false, bool walk = false}) {
  final chunk = {
    'usage': {'prompt_tokens': 10, 'completion_tokens': 5, 'total_tokens': 15},
    'choices': [
      {
        'delta': lookup
            ? {
                'tool_calls': [
                  {
                    'index': 0,
                    'type': 'function',
                    'id': 'funds',
                    'function': {
                      'name': walk ? 'fishbowl_isle_act' : 'fishbowl_isle_look',
                      'arguments': jsonEncode(
                        walk
                            ? {
                                'world': {'do': 'walk', 'to': '旧书铺'},
                              }
                            : {'topic': '我的'},
                      ),
                    },
                  },
                ],
              }
            : {'content': text},
        'finish_reason': lookup ? 'tool_calls' : 'stop',
      },
    ],
  };
  return http.Response.bytes(
    utf8.encode('data: ${jsonEncode(chunk)}\n\ndata: [DONE]\n\n'),
    200,
    headers: {'content-type': 'text/event-stream; charset=utf-8'},
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  for (final scenario in [
    'queued_walk',
    'third_channel',
    'second_channel',
    'api_failure_fallback',
    'manual_deepseek',
    'first_channel',
  ]) {
    final walking = scenario == 'queued_walk';
    final route = walking ? 'third_channel' : scenario;
    test(
      walking
          ? 'one queued official walk, wrong arrival corrected in owner chat without redispatch'
          : 'one island lookup, no tool reentry on $route',
      () async {
        final folder = await Directory.systemTemp.createTemp('island-reply-');
        final paths = PathProviderPlatform.instance;
        PathProviderPlatform.instance = _Paths(folder.path);
        const bridge = MethodChannel('ai_companion/system');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(
          bridge,
          (call) async =>
              call.method == 'runtimeProcessEpoch' ? 'fixture' : null,
        );
        FlutterSecureStorage.setMockInitialValues({});
        final app = await AppDatabase.createForTesting(databaseFactoryFfi);
        final db = await databaseFactoryFfi.openDatabase(
          inMemoryDatabasePath,
          options: OpenDatabaseOptions(
            singleInstance: false,
            version: 11,
            onCreate: (d, _) => IslandStore.create(d),
          ),
        );
        final secure = SecureConfig.forTesting(const FlutterSecureStorage());
        await secure.writeApiKey('one');
        await secure.writeEndpoint('http://first.invalid/chat');
        if (route != 'first_channel') {
          await secure.writeThirdChannel(
            const ThirdChannelConfig(
              enabled: true,
              modelName: 'three',
              baseUrl: 'http://gateway.invalid/v1',
              apiKey: 'fixture',
            ),
          );
          await secure.writeChatProvider(ChatApiProvider.aiWangYouGemini);
          await secure.writeAiWangYouApiKey('two');
          await secure.writeAiWangYouEndpoint(
            'http://second.invalid/v1/chat/completions',
          );
          await secure.writeAiWangYouModel('two');
        }
        String? binding;
        var lookups = 0, planned = false;
        final node = OfflineNode();
        await node.open();
        addTearDown(node.dispose);
        final island = IslandService(
          dshTransport: node,
          store: IslandStore(open: () async => db),
          readCredential: () async => binding,
          writeCredential: (s) async {
            binding = s;
          },
          eraseCredential: () async {
            binding = null;
          },
          client: IslandClient(
            open: () => MockClient((req) async {
              if (req.url.path.endsWith('/isle/act')) {
                expect(walking, isTrue);
                lookups++;
                final input = jsonDecode(utf8.decode(req.bodyBytes));
                expect(input['world']['to'], '旧书铺');
                return http.Response.bytes(
                  utf8.encode(
                    jsonEncode({
                      'ok': true,
                      'code': 'queued',
                      'text': '正在前往旧书铺。',
                      'ref': input['ref'],
                      'receipt': {
                        'receipt_id': 'rc1',
                        'state': 'queued',
                        'action': 'isle:walk',
                      },
                    }),
                  ),
                  200,
                  headers: {'content-type': 'application/json'},
                );
              }
              if (req.url.path.endsWith('/isle/look')) {
                lookups++;
                expect(jsonDecode(req.body)['read']['topic'], '我的');
                return http.Response(
                  jsonEncode({'ok': true, 'text': 'piggy 1.50'}),
                  200,
                );
              }
              return http.Response(
                jsonEncode({
                  'fish_id': 'f_fixture',
                  'outside_state': 'ready',
                  'piggy_yuan': '1.50',
                  'isle': {'open': true, 'here': true},
                }),
                200,
              );
            }),
          ),
        );
        await island.bind('fbo_offline_fixture');
        await island.enable(
          (await island.current())!['binding'] as String,
          true,
        );
        if (walking) await island.store.autonomy('f_fixture', true);
        lookups = 0;
        final requests = <String>[];
        final bodies = <Map>[];
        final plans = <String>[];
        Future<http.Response> reply(http.Request req) async {
          if (req.url.path.endsWith('health'))
            return http.Response('{"status":"ok"}', 200);
          final body = jsonDecode(req.body) as Map;
          final host = req.url.host.split('.').first;
          if (body['tools'] is List && (body['tools'] as List).isNotEmpty) {
            plans.add(host);
            if (!planned) {
              planned = true;
              return _event('', lookup: true, walk: walking);
            }
            return _event('internal plan');
          }
          if (host == 'first' &&
              !jsonEncode(body['messages']).contains('本轮私聊鱼缸岛核实结果')) {
            // Non-dialogue classifiers have separate first-channel lanes.
            return _event('{}');
          }
          requests.add(host);
          bodies.add(body);
          if (walking) {
            return _event(
              requests.length == 1 ? '「我已经到了旧书铺！」' : '「我在去旧书铺的路上呢。」',
            );
          }
          if (host == 'gateway' && route != 'third_channel')
            return http.Response('offline', 503);
          if (host == 'second' &&
              (route == 'api_failure_fallback' ||
                  requests.where((v) => v == 'second').length == 1))
            return http.Response('offline', 503);
          return _event('<emotion>正常</emotion>\n「还有一块五呢。」');
        }

        final client = DeepSeekClient(
          secureConfig: secure,
          thirdClientFactory: () =>
              ThirdChannelClient(clientFactory: () => MockClient(reply)),
          streamClientFactory: () => MockClient(reply),
          jsonClientFactory: () => MockClient(
            (_) async => http.Response(
              jsonEncode({
                'choices': [
                  {
                    'message': {'content': '{}'},
                    'finish_reason': 'stop',
                  },
                ],
              }),
              200,
            ),
          ),
        );
        try {
          await app.setSettingsAtomically({
            'tts_enabled': '0',
            'auto_tts': '0',
            'emotion_sound_enabled': '0',
            'cedar_toy_enabled': '0',
            'post_turn_queue_enabled': '0',
            'daily_continuity_enabled': '0',
            'memory_fading_enabled': '0',
            'memory_consolidation_enabled': '0',
            'relationship_continuity_enabled': '0',
            'personality_learning_enabled': '0',
          });
          final job = await app.createGenerationTurn(
            user: ChatMessage(
              id: 'u',
              role: 'user',
              content: walking ? '去鱼缸岛的旧书铺看看' : '查一下鱼缸岛余额',
              createdAt: DateTime.now(),
            ),
            assistantMessageId: 'a',
            model: 'deepseek-v4-flash',
            reasoningEffort: 'high',
            thinking: false,
          );
          if (route == 'manual_deepseek')
            await app.selectDeepSeekForGeneration(job.id);
          await app.tryAcquireLocalLease('chat_turn_lease');
          final result = await DurableGenerationRunner(
            db: app,
            client: client,
            secureConfig: secure,
            islandService: island,
          ).run(job);
          expect(
            result.status,
            'completed',
            reason: '${result.error} $requests $plans',
          );
          expect(plans, isNotEmpty);
          expect(plans, everyElement('first'));
          expect(lookups, 1);
          if (walking) {
            expect(requests, hasLength(2));
            expect(requests.first, 'gateway');
            final state = await db.query('island_decisions');
            expect(state.map((r) => r['state']), contains('在路上'));
            expect(state.map((r) => r['state']), isNot(contains('已完成')));
            expect(await db.query('island_wishes'), hasLength(1));
          } else {
            expect(requests, switch (route) {
              'third_channel' => ['gateway'],
              'second_channel' => ['gateway', 'second', 'second'],
              'api_failure_fallback' => [
                'gateway',
                'second',
                'second',
                'first',
              ],
              _ => ['first'],
            });
          }
          for (final body in bodies) {
            final rendered = jsonEncode(body['messages']);
            expect(rendered, contains('本轮私聊鱼缸岛核实结果'));
            expect(rendered, contains(walking ? '在路上' : 'piggy'));
            expect(rendered, isNot(contains('fbo_offline_fixture')));
            expect(rendered, isNot(contains('internal plan')));
            expect(body['tools'] ?? const [], isEmpty);
          }
          final stored = (await app.messageById('a'))!;
          if (walking) {
            expect(stored.content, contains('去旧书铺的路上'));
            expect(stored.content, isNot(contains('已经到了')));
            return;
          }
          expect(stored.content, contains('一块五'));
          expect(
            stored.model,
            route == 'third_channel'
                ? 'three'
                : route == 'second_channel'
                ? 'two'
                : 'deepseek-v4-flash',
          );
          final diagnostic =
              jsonDecode((await app.getSetting('generation_final_route_v1'))!)
                  as Map;
          expect(diagnostic['reason'], route);
        } finally {
          client.close();
          await app.releaseLocalLease('chat_turn_lease');
          await app.closeForTesting();
          await db.close();
          messenger.setMockMethodCallHandler(bridge, null);
          PathProviderPlatform.instance = paths;
          await folder.delete(recursive: true);
        }
      },
    );
  }
}
