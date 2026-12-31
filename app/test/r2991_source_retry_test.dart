import 'dart:async';
import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_client.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_config.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _messages = <Map<String, Object?>>[
  {'role': 'user', 'content': 'valley-excerpt-fixture'},
];
const _success = 'data: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}],'
    '"usage":{"prompt_tokens":4,"completion_tokens":1,"total_tokens":5}}\n\n'
    'data: [DONE]\n\n';

http.Response _sse(String body) => http.Response(body, 200,
    headers: {'content-type': 'text/event-stream; charset=utf-8'});

// Pause after the first model POST reaches the transport. A health probe
// carries no excerpt and must not trigger the simulated change of consent.
class _DelayedModel {
  final posts = <http.Request>[];
  final _started = Completer<void>();
  final _release = Completer<http.Response>();
  bool _authorized = true;
  int _checks = 0;

  Future<bool> current() async {
    _checks++;
    return _authorized;
  }

  http.Client client() => MockClient((request) async {
        if (request.method == 'GET') {
          return http.Response('{"status":"ok"}', 200);
        }
        posts.add(request);
        if (posts.length == 1) {
          _started.complete();
          return _release.future;
        }
        return _sse(_success);
      });

  Future<void> verify(Future<String> reply, http.Response first,
      {required bool revoke}) async {
    final verified = expectLater(reply, revoke
        ? throwsA(isA<GenerationSuspendedByRuntimeGateException>())
        : completion('ok'));
    await _started.future.timeout(const Duration(seconds: 5));
    final initialChecks = _checks;
    if (revoke) _authorized = false;
    _release.complete(first);
    await verified;
    expect(initialChecks, greaterThan(0));
    expect(_checks, greaterThan(initialChecks));
    expect(posts, hasLength(revoke ? 1 : 2));
    for (final post in posts) {
      expect(post.method, 'POST');
      expect(post.body, contains('valley-excerpt-fixture'));
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  tearDown(() => FlutterSecureStorage.setMockInitialValues({}));

  for (final revoke in [true, false]) {
    final condition = revoke ? 'revoked in flight' : 'still authorized';
    test('third channel interrupted stream, $condition', () async {
      final wire = _DelayedModel();
      final client = ThirdChannelClient(
          clientFactory: wire.client, retryDelay: Duration.zero);
      addTearDown(client.close);
      final result = client.complete(
        config: const ThirdChannelConfig(enabled: true,
            baseUrl: 'https://third.invalid/v1', apiKey: 'fixture-third'),
        messages: _messages,
        sourceCurrent: wire.current,
      );
      // No [DONE] in the first response. The transport normally retries.
      await wire.verify(result.then((r) => r.content), _sse(''), revoke: revoke);
    });

    for (final plan in [true, false]) {
      final route = plan ? 'plan to official' : 'optional tool to plain chat';
      test('first channel $route, $condition', () async {
        final wire = _DelayedModel();
        final secure = SecureConfig.forTesting(const FlutterSecureStorage());
        if (plan) {
          await const FirstChannelPlan(enabled: true, apiKey: 'fixture-plan',
              model: 'PlanExact', workModel: 'WorkExact').save(secure);
        }
        final client = DeepSeekClient(secureConfig: secure, client: wire.client(),
            streamClientFactory: wire.client, jsonClientFactory: wire.client);
        addTearDown(client.close);
        final reply = client.streamChat(
          // Optional tool support is cached by credentials. Isolate both cases.
          apiKey: 'fixture-official-$plan-$revoke',
          model: DeepSeekModelProfile.flash,
          effort: ReasoningEffort.high,
          messages: _messages,
          firstChannelSession: FirstChannelSession(retryDelay: Duration.zero),
          sourceCurrent: wire.current,
          tools: [
            if (!plan)
              {'type': 'function', 'function': {
                'name': 'agent_request', 'parameters': {'type': 'object'},
              }},
          ],
        ).map((delta) => delta.content).join();
        final failure = plan
            ? _sse('data: {"error":{"code":"invalid_api_key"}}\n\ndata: [DONE]\n\n')
            : http.Response('{"error":{"message":"tools unsupported"}}', 400);
        await wire.verify(reply, failure, revoke: revoke);
        expect(wire.posts.first.url.host,
            plan ? 'api.minimax.cn' : 'api.deepseek.com');
        if (!plan) {
          expect((jsonDecode(wire.posts.first.body) as Map)['tools'], isNotEmpty);
        }
        if (!revoke) {
          expect(wire.posts.last.url.host, 'api.deepseek.com');
          expect((jsonDecode(wire.posts.last.body) as Map)['tools'], isNull);
        }
      });
    }
  }
}
