import 'dart:async';
import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final secure = SecureConfig.forTesting(const FlutterSecureStorage());
  const plan = FirstChannelPlan(enabled: true, apiKey: 'private-plan-key');
  const planHost = 'api.minimax.cn', officialHost = 'api.deepseek.com';
  const initial = <Map<String, Object?>>[
    {'role': 'system', 'content': 'private-instruction'},
    {'role': 'system', 'content': 'private-situation'},
  ];
  const ok = 'data: {"choices":[{"delta":{"content":"private-result"},'
      '"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n';
  const usage = 'data: {"choices":[{"delta":{"content":"ok"},'
      '"finish_reason":"stop"}]}\n\n'
      'data: {"choices":[],"usage":{"prompt_tokens":15,"completion_tokens":2}}\n\n'
      'data: [DONE]\n\n';
  const jsonOk = r'{"choices":[{"message":{"content":"{\"ok\":true}"},"finish_reason":"stop"}]}';
  final calls = <http.Request>[];
  final rows = <Map<String, Object?>>[];
  late Future<http.Response> Function(http.Request) respond;
  late DeepSeekClient client;
  late FirstChannelSession session;

  http.Response sse([String text = ok]) => http.Response(
    text, 200, headers: {'content-type': 'text/event-stream; charset=utf-8'},
  );
  http.Client mock() => MockClient((request) async {
    calls.add(request);
    return respond(request);
  });
  Stream<DeepSeekDelta> send({
    GenerationCancellationToken? token,
    FirstChannelRole role = FirstChannelRole.first,
    String lane = 'cedar_background_plan',
    bool correction = false,
    String gameStep = 'private-game-id',
  }) =>
      client.streamChat(
        apiKey: 'private-official-key',
        model: DeepSeekModelProfile.flash,
        messages: correction
            ? const [...initial, {'role': 'user', 'content': 'private-correction'}]
            : initial,
        thinking: !correction,
        effort: correction ? ReasoningEffort.low : ReasoningEffort.high,
        cancellationToken: token,
        firstChannelSession: session,
        firstChannelRole: role,
        usageLane: lane,
        usageExecutionId: gameStep,
      );
  Future<Map<String, dynamic>> outcome() => client.jsonCompletion(
    apiKey: 'private-official-key',
    model: DeepSeekModelProfile.flash,
    messages: initial,
    firstChannelSession: session,
    usageLane: 'cedar_outcome',
    usageExecutionId: 'private-game-id',
  );
  List<Object?> field(String key) => rows.map((r) => r[key]).toList();
  List<String> hosts() => calls.map((r) => r.url.host).toList();
  void expectPrivate() {
    final raw = jsonEncode(rows);
    for (final marker in ['private-', 'Bearer ', planHost, officialHost]) {
      expect(raw, isNot(contains(marker)));
    }
  }

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    await plan.save(secure);
    rows.clear();
    calls.clear();
    FirstChannelTrace.writer = (row) async => rows.add({...row});
    session = FirstChannelSession(retryDelay: Duration.zero);
    respond = (_) async => sse();
    client = DeepSeekClient(
      secureConfig: secure,
      client: mock(),
      streamClientFactory: mock,
      jsonClientFactory: mock,
    );
  });
  tearDown(() {
    FirstChannelTrace.writer = null;
    client.close();
    FlutterSecureStorage.setMockInitialValues({});
  });

  test('two timeouts then official retain one anonymous request ID and no text', () async {
    respond = (request) async {
      if (request.url.host == planHost) {
        throw TimeoutException('private-network-error');
      }
      return sse();
    };
    final output = await send().toList();
    expect(output.first.content, 'private-result');
    expect(hosts(), [planHost, planHost, officialHost]);
    expect(field('provider'), ['m_plan', 'm_plan', 'official']);
    expect(field('reason'), ['initial', 'retry', 'fallback']);
    expect(field('attempt'), [1, 2, 3]);
    expect(field('outcome'), ['timeout', 'timeout', 'ok']);
    expect(field('usage'), [false, false, false]);
    expect(field('adapted'), [true, true, false]);
    expect(field('user_message'), [true, true, false]);
    expect(field('stage'), everyElement('initial'));
    expect(field('lane'), everyElement('cedar_background_plan'));
    expect(field('request_id').toSet().single, isNotEmpty);
    expectPrivate();
  });

  test('a game correction shares the step, while provider retries share the request', () async {
    const step = 'fc752abd-5350-4874-9f2e-28d87a28800e';
    respond = (_) async => calls.length == 1 ? sse('data: [DONE]\n\n') : sse(usage);
    await send(gameStep: step).drain<void>();
    session = FirstChannelSession(retryDelay: Duration.zero);
    await send(correction: true, gameStep: step).drain<void>();
    expect(field('attempt'), [1, 2, 1]);
    expect(field('game_step'), [step, step, step]);
    expect(field('stage'), ['initial', 'initial', 'correction']);
    expect(field('request_id').toSet(), hasLength(2));
    expect(rows.first['request_id'], rows[1]['request_id']);
    expectPrivate();
  });

  test('empty subscription stream retries on plan; one row per actual POST', () async {
    respond = (_) async => calls.length == 1 ? sse('data: [DONE]\n\n') : sse(usage);
    await send(correction: true).drain<void>();
    expect(hosts(), [planHost, planHost]);
    expect(field('provider'), ['m_plan', 'm_plan']);
    expect(field('attempt'), [1, 2]);
    expect(field('stage'), ['correction', 'correction']);
    expect(field('thinking'), [false, false]);
    expect(field('outcome'), ['early_eof', 'ok']);
    expect(field('usage'), [false, true]);
    expectPrivate();
  });

  test('HTTP 200 with 2013 in JSON is a business refusal, not a timeout', () async {
    respond = (request) async => request.url.host == planHost
        ? http.Response('{"base_resp":{"status_code":2013,"status_msg":"private-denial"}}', 200)
        : http.Response(jsonOk, 200);
    expect((await outcome())['ok'], isTrue);
    expect(hosts(), [planHost, officialHost]);
    expect(field('outcome'), ['rejected', 'ok']);
    expect(field('reason'), ['initial', 'fallback']);
    expect(field('stage'), ['outcome', 'outcome']);
    expect(field('adapted'), [true, false]);
    expect(field('mode'), ['json', 'json']);
    expect(field('http'), [200, 200]);
    expect(rows.first['code'], 2013);
    expectPrivate();
  });

  test('partial output prevents replay even if the next frame is transient', () async {
    respond = (_) async => sse(
      'data: {"choices":[{"delta":{"reasoning_content":"private-reasoning"}}]}\n\n'
      'data: {"error":{"code":2064,"message":"private-busy"}}\n\n',
    );
    await expectLater(send().drain<void>(), throwsA(isA<FirstChannelFailure>()));
    expect(hosts(), [planHost]);
    expect(rows.single['after_output'], true);
    expect(rows.single['outcome'], isNot('ok'));
    expect(rows.single['code'], 2064);
    expectPrivate();
  });

  test('a token limit followed by DONE cannot turn a partial answer into success', () async {
    respond = (_) async => sse(
      'data: {"choices":[{"delta":{"content":"private-partial"},"finish_reason":"length"}]}\n\n'
      'data: [DONE]\n\n',
    );
    await send().drain<void>();
    expect(rows.single['outcome'], 'incomplete');
    expect(rows.single['complete'], false);
    expect(hosts(), [planHost]);
    expectPrivate();
  });

  test('cancel in flight records cancellation without a retry', () async {
    final token = GenerationCancellationToken();
    respond = (_) async {
      token.cancel();
      throw http.ClientException('private-stopped');
    };
    await expectLater(
      send(token: token).drain<void>(),
      throwsA(isA<GenerationCancelledByUserException>()),
    );
    expect(hosts(), [planHost]);
    expect(rows.single['outcome'], 'cancelled');
    expectPrivate();
  });

  test('cooldown skips plan without inventing a failed attempt', () async {
    respond = (request) async => request.url.host == planHost
        ? sse('data: {"base_resp":{"status_code":2062}}\n\n')
        : sse();
    await send().drain<void>();
    session = FirstChannelSession(retryDelay: Duration.zero);
    await send().drain<void>();
    expect(hosts(), [planHost, officialHost, officialHost]);
    expect(field('provider'), ['m_plan', 'official', 'official']);
    expect(field('attempt'), [1, 2, 1]);
    expect(rows.last['reason'], 'cooldown');
    expect(rows.first['request_id'], isNot(rows.last['request_id']));
    expect(rows.last['usage'], false);
  });

  test('numbers in error prose are never written as structured business codes', () async {
    respond = (request) async => request.url.host == planHost
        ? http.Response('{"error":{"message":"private-token-count 2067"}}', 400)
        : http.Response(jsonOk, 200);
    expect((await outcome())['ok'], isTrue);
    expect(hosts(), [planHost, officialHost]);
    expect(rows.first['code'], isNot(2067));
    expectPrivate();
  });

  test('a positive quota denial is distinct from network recovery', () async {
    respond = (request) async => request.url.host == planHost
        ? sse('data: {"base_resp":{"status_code":2067}}\n\n')
        : sse();
    await send().drain<void>();
    expect(hosts(), [planHost, officialHost]);
    expect(field('reason'), ['initial', 'quota']);
    expect(rows.first['code'], 2067);
  });

  test('disabled plan and a continuation emit independent trace groups', () async {
    await const FirstChannelPlan().save(secure);
    await send().drain<void>();
    await send().drain<void>();
    expect(hosts(), [officialHost, officialHost]);
    expect(field('reason'), ['disabled', 'pinned']);
    expect(field('attempt'), [1, 1]);
    expect(field('request_id').toSet(), hasLength(2));
    expect(field('adapted'), [false, false]);
  });

  test('an opaque custom lane cannot leak through the trace', () async {
    await send(lane: 'private-untrusted-lane').drain<void>();
    expect(rows.single['provider'], 'm_plan');
    expect(rows.single['lane'], 'other');
    final sanitized = FirstChannelTrace.project({
      ...rows.single,
      'game_step': 'private-identifier',
      'raw_body': 'private-body',
      'http': -1,
      'usage': 'private-payload',
    });
    expect(sanitized, isNotNull);
    expect(jsonEncode(sanitized), isNot(contains('private-')));
    expect(sanitized!.containsKey('http'), isFalse);
    expect(FirstChannelTrace.project({...rows.single, 'reason': 'private-reason'}), isNull);
    expectPrivate();
  });

  test('diagnostic failure cannot affect the answer or trigger another request', () async {
    var writes = 0;
    FirstChannelTrace.writer = (_) async {
      writes++;
      throw StateError('diagnostics unavailable');
    };
    expect((await send().toList()).first.content, 'private-result');
    expect(writes, 1);
    expect(hosts(), [planHost]);
  });

  test('direct calls do not participate in first-channel tracing', () async {
    await send(role: FirstChannelRole.direct).drain<void>();
    expect(hosts(), [officialHost]);
    expect(rows, isEmpty);
  });
}
