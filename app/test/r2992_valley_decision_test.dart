import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/agent/agent_native_tool_accumulator.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

typedef _Json = Map<String, Object?>;

// Produce independent model responses from the game history, never from the
// expected replies. Split each JSON argument across two SSE frames.
http.Response _model(http.Request post) {
  final body = jsonDecode(utf8.decode(post.bodyBytes)) as Map;
  expect(post.method, 'POST');
  expect(post.url.toString(), DeepSeekClient.defaultEndpoint);
  expect(body['model'], DeepSeekModelProfile.flash.apiName);
  expect(body['stream'], isTrue);
  expect(body.containsKey('key'), isFalse);
  final messages = (body['messages'] as List).cast<_Json>();
  final receipts = messages.where((m) => m['role'] == 'tool');
  final first = receipts.isEmpty;
  if (!first) {
    final receipt = receipts.single;
    expect(receipt['tool_call_id'], 'step-1');
    final result = jsonDecode(receipt['content'] as String) as Map;
    expect(result['ok'], isTrue);
    expect(result['scheduled'], isTrue);
    final assistant = messages.singleWhere((m) => m['tool_calls'] != null);
    final previous = (assistant['tool_calls'] as List).single as Map;
    expect(previous['id'], receipt['tool_call_id']);
    final function = previous['function'] as Map;
    expect(function['name'], 'go');
    expect(jsonDecode(function['arguments'] as String), {'place': 'farm'});
  }
  final name = first ? 'go' : 'done';
  final tools = (body['tools'] as List).cast<_Json>();
  expect(tools.map((t) => (t['function'] as Map)['name']), unorderedEquals(['go', 'done']));
  final args = first ? '{"place":"farm"}' : '{"summary":"去农场","next_wake_in":20}';
  String frame(bool start) {
    final data = jsonEncode({
      'choices': [{
        'delta': {
          'tool_calls': [{
            'index': 0,
            if (start) 'id': first ? 'step-1' : 'step-2',
            'function': {
              if (start) 'name': name,
              'arguments': start ? args.substring(0, 7) : args.substring(7),
            },
          }],
        },
        if (!start) 'finish_reason': 'tool_calls',
      }],
      if (!start) 'usage': {'prompt_tokens': 31, 'completion_tokens': 7},
    });
    return 'data: $data\n\n';
  }
  return http.Response('${frame(true)}${frame(false)}data: [DONE]\n\n', 200,
      headers: {'content-type': 'text/event-stream; charset=utf-8'});
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  tearDown(() => FlutterSecureStorage.setMockInitialValues({}));

  test('manual and autonomous game turns use only the first channel', () async {
    final fixture = jsonDecode(await File('test/support/r2992_exchange.json').readAsString()) as Map;
    final turns = (fixture['turns'] as List).cast<_Json>();
    expect(turns, hasLength(4));
    final posts = <String>[];
    final usage = <DeepSeekUsageEvent>[];
    final executions = <String>[];
    final steps = <String, int>{};
    http.Client wire() => MockClient((request) async {
      posts.add(request.url.host);
      return _model(request);
    });
    final client = DeepSeekClient(
      secureConfig: SecureConfig.forTesting(const FlutterSecureStorage()),
      client: wire(), streamClientFactory: wire, jsonClientFactory: wire,
      thirdClientFactory: () => throw StateError('unexpected third channel'),
      onUsage: (event) async { usage.add(event); },
    );
    addTearDown(client.close);
    for (final turn in turns) {
      final request = turn['request'] as _Json;
      final key = request['key'] as _Json;
      final origin = key['origin'] as String;
      final seq = key['seq'] as int;
      expect(request['v'], 1);
      expect(seq, (steps[origin] ?? 0) + 1);
      steps[origin] = seq;
      final execution = '${key['task']}/$seq';
      executions.add(execution);
      final calls = AgentNativeToolCallAccumulator();
      final session = FirstChannelSession(retryDelay: Duration.zero);
      var done = false;
      String? finish;
      await for (final delta in client.streamChat(
        apiKey: 'fixture-only',
        model: DeepSeekModelProfile.flash,
        effort: ReasoningEffort.high,
        messages: (request['messages'] as List).cast<_Json>(),
        tools: (request['tools'] as List).cast<_Json>(),
        firstChannelSession: session,
        sourceCurrent: () async => steps[origin] == seq,
        usageLane: 'valley_decision',
        usageExecutionId: execution,
      )) {
        expect(delta.content, isEmpty);
        calls.addAll(delta.toolCallDeltas);
        finish = delta.finishReason ?? finish;
        done = delta.done;
      }
      expect(done, isTrue);
      expect(finish, 'tool_calls');
      expect(session.officialAttempts, 1);
      expect(session.planAttempts, 0);
      final call = calls.build(limit: calls.length).single;
      expect({
        'v': 1, 'key': key, 'content': null,
        'toolCalls': [{'id': call.id, 'name': call.name, 'arguments': jsonDecode(call.arguments)}],
      }, turn['reply']);
    }
    expect(steps, {'manual': 2, 'auto': 2});
    expect(executions.toSet(), hasLength(4));
    expect(posts, List.filled(4, 'api.deepseek.com'));
    expect(usage.map((event) => event.executionId), orderedEquals(executions));
    expect(usage.map((event) => event.attemptId).toSet(), hasLength(4));
    for (final event in usage) {
      expect(event.provider, 'deepseek');
      expect(event.lane, 'valley_decision');
      expect(event.inputTokens, 31);
      expect(event.outputTokens, 7);
    }

    // An invalidated request must not issue a fifth POST or generate usage.
    await expectLater(client.streamChat(
      apiKey: 'fixture-only', model: DeepSeekModelProfile.flash,
      effort: ReasoningEffort.high,
      messages: const [{'role': 'user', 'content': 'stale'}],
      sourceCurrent: () async => false,
      usageLane: 'valley_decision', usageExecutionId: 'stale',
    ).drain<void>(), throwsA(isA<GenerationSourceChangedException>()));
    expect(posts, hasLength(4));
    expect(usage, hasLength(4));
  });
}
