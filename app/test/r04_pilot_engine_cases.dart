import 'dart:async';
import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/chat_api_provider.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_config.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/features/intent_pilot/pilot_cases.dart';
import 'package:ai_companion_localfirst/features/intent_pilot/pilot_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _Profiles implements SecureConfig {
  bool subscription = false;
  bool enabled = true;
  int writes = 0;

  @override
  Future<bool> readJevEnabled() async => enabled;
  @override
  Future<String?> readOpenRouterApiKey() async => 'fake-jev-credential';
  @override
  Future<({String apiKey, String endpoint})> readFirstProfile() async =>
      (apiKey: 'fake-primary-credential', endpoint: SecureConfig.defaultEndpoint);
  @override
  Future<String?> readFirstPlanRaw() async => FirstChannelPlan(
    enabled: subscription, apiKey: 'fake-plan-credential',
  ).encode();
  @override
  Future<String?> readPlanBackoff(String slot) async => null;
  @override
  Future<void> writePlanBackoff(String slot, String? raw) async { writes++; }
  @override
  Future<ChatApiProvider> readChatProvider() async => ChatApiProvider.aiWangYouGemini;
  @override
  Future<({String apiKey, String endpoint, String model})> readSecondProfile(
          {bool configuredOnly = false}) async =>
      (apiKey: 'fake-secondary-credential', endpoint: 'https://secondary.invalid/chat', model: 'second');
  @override
  Future<ThirdChannelConfig> readThirdChannel() async => const ThirdChannelConfig(
    enabled: true, apiKey: 'fake-third-credential', baseUrl: 'https://third.invalid',
    modelName: 'third',
  );
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('unexpected profile method');
}

void registerPilotEngineCases() {
  final example = pilotCases.firstWhere((item) => !item.secondary);
  final semantic = pilotCases.firstWhere((item) => item.secondary);
  final calls = <http.Request>[];
  late _Profiles profiles;
  late Future<http.Response> Function(http.Request) reply;

  PilotEngine engine({Duration timeout = const Duration(seconds: 4)}) => PilotEngine(
    secure: profiles, firstModel: () async => 'fixture-primary',
    timeout: timeout,
    clientFactory: () => MockClient((request) {
      calls.add(request);
      return reply(request);
    }),
  );

  http.Response json(Object body, {int status = 200}) =>
      http.Response.bytes(utf8.encode(jsonEncode(body)), status);
  http.Response answer(Object prediction, {bool usage = true}) => json({
    'choices': [{
      'finish_reason': 'stop',
      'message': {'content': jsonEncode(prediction)},
    }],
    if (usage) 'usage': {'prompt_tokens': 82, 'completion_tokens': 18},
  });

  setUp(() {
    calls.clear();
    profiles = _Profiles();
    reply = (_) async => answer(example.expected.toJson());
  });

  test('R04 JEV receives synthetic questions only and validates its choice distribution', () async {
    final expected = example.expected.toJson();
    reply = (request) async {
      final body = jsonDecode(utf8.decode(request.bodyBytes)) as Map;
      final questions = body['questions'] as Map;
      final answers = <String, Object?>{};
      for (final name in expected.keys) {
        final criteria = questions[name]['criteria'] as Map;
        final choice = name == 'allow'
            ? (expected[name] == true ? 'yes' : 'no')
            : criteria.keys.firstWhere((key) => criteria[key] == expected[name]);
        answers[name] = {
          'type': 'choice', 'choice': choice, 'confidence': 0.99,
          'probabilities': {choice: 0.99},
        };
      }
      return json({
        'answers': answers,
        'usage': {'input_tokens': 61, 'output_tokens': 5, 'cost': 0.0001},
      });
    };
    final result = await engine().run(example, PilotRoute.jev);
    expect(result.status, 'ok');
    expect(result.prediction, example.expected);
    expect(result.attempts, 1);
    expect(result.inputTokens, 61);
    expect(result.outputTokens, 5);
    expect(result.costUsd, 0.0001);
    final wire = jsonDecode(utf8.decode(calls.single.bodyBytes)) as Map;
    expect(wire['state'], {'scenario': example.prompt});
    expect(wire['questions']['allow']['instructions'], PilotCase.allowRule);
    expect(wire['questions'].keys.toSet(), {'intent', 'target', 'version', 'allow'});
    expect(wire.containsKey('tools'), isFalse);
    expect(jsonEncode(result.toJson()), isNot(contains(example.dialogue)));
    expect(jsonEncode(result.toJson()), isNot(contains('credential')));
  });

  test('R04 JEV missing questions and invalid distributions are not accepted', () async {
    reply = (_) async => json({'answers': {}});
    expect((await engine().run(example, PilotRoute.jev)).status, 'missing');
    reply = (_) async => json({
      'answers': {
        'intent': {
          'type': 'choice', 'choice': 'v1', 'confidence': 0.95,
          'probabilities': {'v1': 1.25},
        },
      },
    });
    final invalid = await engine().run(example, PilotRoute.jev);
    expect(invalid.status, 'invalid');
    expect(invalid.prediction, isNull);
    expect(calls, hasLength(2));
  });

  test('R04 disabled JEV is not silently answered by another model', () async {
    profiles.enabled = false;
    final result = await engine().run(example, PilotRoute.jev);
    expect(result.status, 'disabled');
    expect(result.prediction, isNull);
    expect(calls, isEmpty);
  });

  test('R04 subscription refusal and direct answer remain distinct and isolated', () async {
    profiles.subscription = true;
    reply = (request) async => request.url.host == 'api.minimax.cn'
        ? json({'error': {'code': 429, 'message': 'private response'}}, status: 429)
        : answer(example.expected.toJson());
    final result = await engine().run(example, PilotRoute.first);
    expect(result.prediction, example.expected);
    expect(result.requested, PilotRoute.first);
    expect(result.actual, contains('fixture-primary'));
    expect(result.fallback, isTrue);
    expect(result.fallbackReason, 'http_429');
    expect(result.attempts, 2);
    expect(result.inputTokens, 82);
    expect(result.costUsd, isNull);
    expect(calls.map((r) => r.headers['Authorization']),
        ['Bearer fake-plan-credential', 'Bearer fake-primary-credential']);
    expect(profiles.writes, 0);
    expect(jsonEncode(result.toJson()), isNot(contains('private response')));
  });

  test('R04 missing, invalid and uncertain predictions never trigger paid retries', () async {
    profiles.subscription = true;
    final runner = engine();
    for (final condition in ['missing', 'invalid', 'unknown']) {
      final fields = <String, Object?>{...example.expected.toJson()};
      if (condition == 'missing') fields.remove('version');
      if (condition == 'invalid') fields['allow'] = 'true';
      if (condition == 'unknown') {
        fields.addAll({'intent': '不确定', 'target': '无', 'version': '无', 'allow': false});
      }
      reply = (_) async => answer(fields, usage: false);
      final result = await runner.run(example, PilotRoute.first);
      expect(result.status, condition);
      expect(result.actual, contains('M Plan'));
      expect(result.fallback, isFalse);
      expect(result.inputTokens, isNull);
      expect(result.outputTokens, isNull);
      if (condition == 'unknown') {
        expect(result.prediction?.allow, isFalse);
      } else {
        expect(result.prediction, isNull);
      }
    }
    expect(calls, hasLength(3));
  });

  test('R04 relays only get semantic fixtures and never receive tools', () async {
    reply = (request) async => request.method == 'GET'
        ? json({'status': 'ok'}) : answer(semantic.expected.toJson());
    final runner = engine();
    for (final route in [PilotRoute.second, PilotRoute.third]) {
      calls.clear();
      expect((await runner.run(example, route)).status, 'skipped');
      expect(calls, isEmpty);
      final result = await runner.run(semantic, route);
      expect(result.status, 'ok');
      expect(result.prediction, semantic.expected);
      expect(result.outputTokens, 18);
      expect(result.fallback, isFalse);
      final sent = calls.singleWhere((r) => r.method == 'POST');
      final wire = jsonDecode(utf8.decode(sent.bodyBytes));
      expect(wire['messages'].last['content'], semantic.prompt);
      expect(wire.containsKey('tools'), isFalse);
    }
  });

  test('R04 timeout is reported without storing gateway text', () async {
    final delayed = Completer<http.Response>();
    reply = (_) => delayed.future;
    final result = await engine(timeout: const Duration(milliseconds: 20))
        .run(example, PilotRoute.jev);
    expect(result.status, 'timeout');
    expect(result.prediction, isNull);
    delayed.complete(json({'error': 'late model reply'}));
    expect(jsonEncode(result.toJson()), isNot(contains('late model reply')));
  });

  test('R04 stop prevents a late fallback, and a fresh explicit run still works', () async {
    profiles.subscription = true;
    final start = Completer<void>();
    final delayed = Completer<http.Response>();
    reply = (_) { start.complete(); return delayed.future; };
    final runner = engine();
    final pending = runner.run(example, PilotRoute.first);
    await start.future.timeout(const Duration(seconds: 2));
    expect((await runner.run(example, PilotRoute.first)).status, 'busy');
    runner.cancel();
    expect((await pending).status, 'canceled');
    delayed.complete(json({'error': 'denied'}, status: 429));
    await Future<void>.delayed(Duration.zero);
    expect(calls, hasLength(1));
    reply = (_) async => answer(example.expected.toJson());
    expect((await runner.run(example, PilotRoute.first)).status, 'ok');
    expect(calls, hasLength(2));
  });
}
