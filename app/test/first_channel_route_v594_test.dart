import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/ai/chat_api_provider.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/ai/m_plan_quota.dart';
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final secure = SecureConfig.forTesting(const FlutterSecureStorage());
  const plan = FirstChannelPlan(enabled:true, apiKey:'plan-secret',
    model:'PlanExact', workModel:'WorkExact');
  const messages = <Map<String,Object?>>[{'role':'user','content':'请回复测试。'}];
  const planHost = 'api.minimax.cn', official = 'api.deepseek.com';
  const okText = 'data: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n';
  const okJson = r'{"choices":[{"message":{"content":"{\"ok\":true}"},"finish_reason":"stop"}]}';
  http.Response sse([String body = okText]) => http.Response(body,200,
    headers:{'content-type':'text/event-stream; charset=utf-8'});
  late List<http.Request> calls;
  late Future<http.Response> Function(http.Request) responder;
  late DeepSeekClient client;
  late FirstChannelSession session;
  final usage = <DeepSeekUsageEvent>[];
  final officialCharges = <Map<String,Object?>>[], plans = <Map<String,Object?>>[];
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    await plan.save(secure);
    session = FirstChannelSession(retryDelay:Duration.zero);
    calls = [];
    usage.clear(); plans.clear(); officialCharges.clear();
    responder = (_) async => sse();
    http.Client mock() => MockClient((req) async {
      calls.add(req);
      if (req.url.host == planHost) {
        expect(req.headers['authorization'],'Bearer plan-secret');
      } else {
        expect(req.headers['authorization'],'Bearer official-secret');
      }
      return responder(req);
    });
    DeepSeekClient.planCostRecorder = (v) async => plans.add(v);
    client = DeepSeekClient(secureConfig:secure, streamClientFactory:mock,
      jsonClientFactory:mock,client:mock(),onUsage:(u) async => usage.add(u),
      runCostRecorder:(v) async => officialCharges.add(v));
  });
  tearDown(() {
    client.close();
    DeepSeekClient.planCostRecorder = null;
    FlutterSecureStorage.setMockInitialValues({});
  });
  Stream<DeepSeekDelta> send({FirstChannelRole role = FirstChannelRole.first,
      GenerationCancellationToken? token, ChatApiProvider? provider,
      String? toolChoice, List<Map<String,Object?>> tools = const []}) =>
    client.streamChat(apiKey:'official-secret',model:DeepSeekModelProfile.flash,
      effort:ReasoningEffort.high,messages:messages,firstChannelRole:role,
      firstChannelSession:session,cancellationToken:token,requestProvider:provider,
      tools:tools, toolChoice:toolChoice, maxTokens:500);
  Future<Map<String,dynamic>> jsonCall() => client.jsonCompletion(
      apiKey:'official-secret',model:DeepSeekModelProfile.flash,
      messages:messages, firstChannelSession:session);
  List<String> hosts() => calls.map((r)=>r.url.host).toList();
  Map body(int index) => jsonDecode(calls[index].body) as Map;

  test('fresh install, corrupted optional data and disabled mode leave official shape intact',() async {
    for (final raw in [null,'{',const FirstChannelPlan().encode()]) {
      FlutterSecureStorage.setMockInitialValues({if(raw!=null)'minimax_first_plan_v1':raw});
      session=FirstChannelSession();
      await send().drain<void>();
      expect(body(calls.length-1)['max_tokens'],500);
    }
    expect(hosts(),[official,official,official]);
    expect(plans,isEmpty);
    expect(()=>FirstChannelPlan.decode('{"enabled":true}'),throwsFormatException);
  });
  test('subscription keeps exact id, thinking, tool history and accounts independently',() async {
    responder=(_)async=>sse('data: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}\n\n'
      'data: {"choices":[],"usage":{"prompt_tokens":5,"completion_tokens":3}}\n\n'
      'data: {"choices":[],"usage":{"prompt_tokens":5,"completion_tokens":3}}\n\ndata: [DONE]\n\n');
    await send(tools:[{'type':'function','function':{'name':'lookup','parameters':{'type':'object'}}}]).drain<void>();
    expect(hosts(),[planHost]);expect(body(0)['model'],'PlanExact');
    expect(body(0)['max_completion_tokens'],500);
    expect(body(0)['tools'],isNotEmpty);
    expect(body(0)['reasoning_effort'],'high');
    expect(session.usedPlan,isTrue);
    expect(session.modelName,'PlanExact');
    expect(usage.single.provider,FirstChannelPlan.provider);
    expect(officialCharges,isEmpty);
    expect(plans.first['id'],plans.last['id']);
    expect(jsonEncode(plans),isNot(contains('secret')));
  });
  test('user-selected work model is independent and never guessed from an id',()async{
    await send(role:FirstChannelRole.work).drain<void>();
    expect(body(0)['model'],'WorkExact');
    await const FirstChannelPlan(enabled:true,apiKey:'plan-secret').save(secure);
    session=FirstChannelSession();
    await send(role:FirstChannelRole.work).drain<void>();
    expect(hosts(),[planHost,official]);
  });
  test('direct and second calls are never captured',() async {
    await send(role:FirstChannelRole.direct).drain<void>();
    session=FirstChannelSession();
    await send(provider:ChatApiProvider.aiWangYouGemini).drain<void>();
    expect(hosts(),[official,official]);
    expect(plans,isEmpty);
  });
  test('empty stream retries subscription before any official request',() async {
    responder=(_)async=>calls.length==1?sse('data: [DONE]\n\n'):sse();
    final result=await send().toList();
    expect(result.first.content,'ok');
    expect(hosts(),[planHost,planHost]);
    expect(session.planAttempts,2);
  });
  test('two connection drops fall back once and continuation stays on the same author',()async{
    responder=(req)async{
      if(req.url.host==planHost)throw const SocketException('signal lost');
      return sse();
    };
    await send().drain<void>();
    await send().drain<void>();
    expect(hosts(),[planHost,planHost,official,official]);
    expect(body(2)['model'],DeepSeekModelProfile.flash.apiName);
    expect(session.usedPlan,isFalse); expect(session.fallbackReason,isNotNull);
  });
  test('200 error frames skip futile retries and respect cooldown',()async{
    responder=(req)async=>req.url.host==planHost?sse('data: {"base_resp":{"status_code":2067}}\n\n'):sse();
    await send().drain<void>();
    expect(session.fallbackReason,contains('积分'));
    session=FirstChannelSession();
    await send().drain<void>();
    expect(hosts(),[planHost,official,official]);
    expect(jsonEncode(officialCharges),isNot(contains('minimax')));
  });
  for (final provider in [ChatApiProvider.deepSeek, ChatApiProvider.aiWangYouGemini]) {
    test('R10 direct SSE errors precede empty choices, usage and stop: $provider', () async {
      final failures = {
        'data: {"error":{"code":"401","message":"secret"},"choices":[]}': 401,
        'data: {"error":{"type":"permission_error"},"usage":{"prompt_tokens":5,"completion_tokens":1}}': 403,
        'data: {"error":{"status":429},"choices":[{"delta":{"content":"bad"},"finish_reason":"stop"}]}': 429,
        'data: {"choices":[{"error":{"code":503},"finish_reason":"error"}]}': 503,
        'event: error\ndata: {"code":"invalid_api_key"}': 401,
        '{"error":{"status_code":403}}': 403,
      };
      for (final frame in failures.entries) {
        session = FirstChannelSession();
        responder = (_) async => sse('${frame.key}\n\ndata: [DONE]\n\n');
        await expectLater(send(role: FirstChannelRole.direct, provider: provider).drain<void>(),
            throwsA(isA<DeepSeekException>()
              .having((e) => e.statusCode, 'explicit code', frame.value)
              .having((e) => e.message, 'no raw provider text', isNot(contains('secret')))));
      }
      expect(calls, hasLength(failures.length));
      expect(usage, isEmpty);
      for (final event in ['{"error":{"message":"401 tokens"}}', '{"choices":[{"finish_reason":"error"}]}']) {
        session = FirstChannelSession();
        responder = (_) async => sse('data: $event\n\ndata: [DONE]\n\n');
        await expectLater(send(role: FirstChannelRole.direct, provider: provider).drain<void>(),
            throwsFormatException);
      }
    });

    test('R10 ordinary keepalive, empty choices and usage still work: $provider', () async {
      responder = (_) async => sse(': keepalive\n\ndata: \n\ndata: {"choices":[]}\n\n'
          'data: {"error":null,"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}\n\n'
          'data: {"choices":[],"usage":{"prompt_tokens":5,"completion_tokens":2,"total_tokens":7}}\n\n'
          'data: [DONE]\n\n');
      final deltas = await send(role: FirstChannelRole.direct, provider: provider).toList();
      expect(deltas.map((d) => d.content).join(), 'ok');
      expect(deltas.last.done, isTrue);
      expect(usage, hasLength(1));
    });
  }
  test('R10 embedded subscription authentication uses the ordinary official fallback', () async {
    responder = (req) async => req.url.host == planHost
        ? sse('data: {"error":{"code":"invalid_api_key"}}\n\ndata: [DONE]\n\n')
        : sse();
    final deltas = await send().toList();
    expect(deltas.map((d) => d.content).join(), 'ok');
    expect(hosts(), [planHost, official]);
    expect(session.fallbackReason, '订阅认证失败');
  });
  test('R10 non-stream JSON error cannot masquerade as a valid answer', () async {
    await const FirstChannelPlan().save(secure);
    responder = (_) async => http.Response('{"error":{"code":401},"choices":[{"message":{"content":"{}"}}]}', 200);
    await expectLater(jsonCall(), throwsA(isA<DeepSeekException>().having((e) => e.statusCode, 'status', 401)));
    expect(hosts(), [official]);
  });

  test('no rerun after text, reasoning or a partial tool',()async{
    for(final delta in [
      {'content':'partial'}, {'reasoning_content':'partial'},
      {'tool_calls':[{'index':0,'id':'id','function':{'name':'buy','arguments':'{'}}]},
    ]) {
      session=FirstChannelSession();
      responder=(_)async=>sse('data: ${jsonEncode({'choices':[{'delta':delta}]})}\n\ndata: {"error":{"code":2064}}\n\n');
      await expectLater(send().drain<void>(),throwsA(isA<FirstChannelFailure>()));
      expect(session.usedPlan,isTrue);
    }
    expect(hosts(),[planHost,planHost,planHost]);
  });
  test('stop signal prevents both retry and failover',()async{
    final token=GenerationCancellationToken();
    responder=(_)async {token.cancel();throw http.ClientException('stopped');};
    await expectLater(send(token:token).drain<void>(),throwsA(isA<GenerationCancelledByUserException>()));
    expect(hosts(),[planHost]);
  });
  test('JSON business error is not mistaken for a valid 200',()async{
    responder=(req)async=>req.url.host==planHost
        ?http.Response('{"base_resp":{"status_code":2056}}',200)
        :http.Response(okJson,200);
    expect((await jsonCall())['ok'],isTrue);
    expect(hosts(),[planHost,official]);
    expect(body(0)['max_completion_tokens'],1400);
    expect(body(1)['response_format'],{'type':'json_object'});
  });
  test('JSON timeout retries same plan then accepts structured result',()async{
    responder=(_) async{
      if(calls.length==1)throw TimeoutException('lost');
      return http.Response(okJson,200);
    };
    expect((await jsonCall())['ok'],isTrue);
    expect(hosts(),[planHost,planHost]);
    expect(session.usedPlan,isTrue);
  });
  test('changing the plan during a denial never hands stale work to official',()async{
    responder=(_)async {
      await const FirstChannelPlan().save(secure);
      return http.Response('{"base_resp":{"status_code":2056}}',429);
    };
    await expectLater(jsonCall(),throwsA(isA<GenerationSuspendedByRuntimeGateException>()));
    expect(hosts(),[planHost]);
  });
  test('half of first event and nested 503 retry the same subscription first',()async{
    for (final broken in [
      sse('data: {"choices":[{"delta":{"content":"incomplete'),
      http.Response('{"base_resp":{"status_code":0},"error":{"code":503}}',503),
    ]) {
      calls.clear();
      session=FirstChannelSession(retryDelay:Duration.zero);
      responder=(_)async => calls.length==1 ? broken : sse();
      await send().drain<void>();
      expect(hosts(),[planHost,planHost]);
    }
  });
  http.Response cutCharacter({String prefix = '', List<int> tail = const [0xe5, 0xb0]}) =>
      http.Response.bytes([
        ...utf8.encode(prefix + 'data: {"choices":[{"delta":{"content":"'),
        ...tail,
      ], 200, headers: const {'content-type':'text/event-stream; charset=utf-8'});

  test('a cut UTF-8 character before first output retries the plan, no official charge', () async {
    responder = (_) async => calls.length == 1 ? cutCharacter() : sse();
    expect(await send().map((d) => d.content).join(), 'ok');
    expect(hosts(), [planHost, planHost]);
    expect(officialCharges, isEmpty);
  });

  test('a valid split character is accepted, illegal bytes are not a retryable EOF', () async {
    final chunks = Stream<List<int>>.fromIterable([[0xe5], [0xb0, 0x8f]]);
    expect(await FirstChannelFailure.decodeSse(chunks).join(), '小');
    responder = (_) async => calls.length == 1 ? cutCharacter(tail: [0xff]) : sse();
    await send().drain<void>();
    expect(hosts(), [planHost, official]);
  });

  test('a cut UTF-8 character after text never retries or splices another writer', () async {
    responder = (_) async => cutCharacter(prefix: 'data: {"choices":[{"delta":{"content":"原文"}}]}\n\n');
    final text = StringBuffer();
    await expectLater(send().forEach((d) => text.write(d.content)), throwsA(isA<Exception>()));
    expect(text.toString(), '原文');
    expect(hosts(), [planHost]);
    expect(session.usedPlan, isTrue);
  });

  test('billing code takes precedence over wrapper rate limit',()async{
    responder=(_)async => calls.length==1
        ? http.Response('{"error":{"code":2067},"base_resp":{"status_code":0}}',429)
        : sse();
    await send().drain<void>();
    expect(hosts(),[planHost,official]);
    expect(session.fallbackReason,contains('积分'));
  });
  test('malformed first delta falls back, bad optional usage never drops text',()async{
    responder=(_)async => calls.length==1
        ? sse('data: {"choices":[{"delta":{"content":[]}}]}\n\n')
        : sse('data: {"usage":{"prompt_tokens":"n/a","completion_tokens":"3"}}\n\n$okText');
    final answer = await send().toList();
    expect(answer.first.content,'ok');
    expect(hosts(),[planHost,official]);
  });
  test('cancellation during receipt bookkeeping prevents the send',()async{
    final token=GenerationCancellationToken();
    DeepSeekClient.planCostRecorder = (_) async { token.cancel(); };
    await expectLater(send(token:token).drain<void>(),throwsA(isA<GenerationCancelledByUserException>()));
    expect(calls,isEmpty);
  });

  for (final scenario in ['empty', 'cut', 'space', 'optional']) {
    test('review first meaningful output / $scenario', () async {
      if (scenario == 'optional') {
        responder = (r) async => calls.length == 1
            ? http.Response('tools not supported', 422) : sse();
        await send(tools: [{'type':'function','function':{
          'name':'agent_request', 'parameters':{'type':'object'}
        }}]).drain<void>();
      } else if (scenario == 'space') {
        responder = (r) async => calls.length == 1
            ? sse('data: {"choices":[{"delta":{"content":" "}}]}\n\n') : sse();
        await send().drain<void>();
      } else {
        responder = (r) async => http.Response(
          calls.length == 1 ? (scenario == 'empty' ? '' : '{"choices":[') : okJson, 200);
        await jsonCall();
      }
      expect(hosts(), [planHost,planHost]);
      if (scenario == 'optional') expect(body(1).containsKey('tools'), false);
    });
  }

  test('review pinned subscription continuation after known depletion', () async {
    const noPoints = FirstChannelPlan(enabled:true, apiKey:'plan-secret',
        model:'PlanExact', workModel:'WorkExact',allowCredits:false);
    await noPoints.save(secure);
    Future<void> prime(int status) async {
      final value = await MPlanQuota.read(noPoints.apiKey, refresh:true,
          clientFactory:() => MockClient((_) async => http.Response(jsonEncode({
            'base_resp': {'status_code':0},
            'model_remains':[{'model_name':'general','current_weekly_status':status,
              'current_weekly_used_percent': status == 2 ? '100%' : '60%'}],
          }),200)));
      expect(value?.exhausted,status == 2);
    }
    await prime(1);
    await send().drain<void>();
    await prime(2);
    await expectLater(send().drain<void>(), throwsA(isA<PinnedPlanQuotaExhausted>()));
    expect(hosts(), [planHost]);
  });

  for (final code in [2053, 2056, 2067, 2062, 429]) {
    test('a pinned writer honors another session’s quota denial, not rate limits / $code', () async {
      await send().drain<void>();
      final writer = session;
      session = FirstChannelSession();
      responder = (_) async => calls.length == 2
          ? http.Response('{"base_resp":{"status_code":$code}}', 429)
          : sse();
      await send(role: FirstChannelRole.work).drain<void>();
      expect(hosts(), [planHost, planHost, official]);
      expect(await FirstChannelSession.backoff(secure, plan, 'account'), isNotNull);
      session = writer;
      if (code == 2062 || code == 429) {
        await send().drain<void>();
        expect(hosts(), [planHost, planHost, official, planHost]);
      } else {
        await expectLater(send().drain<void>(), throwsA(isA<PinnedPlanQuotaExhausted>()));
        expect(hosts(), [planHost, planHost, official]);
      }
      expect(session.usedPlan, isTrue);
    });
  }

  for (final continuation in [false, true]) {
    test('denial after pinning leaves text intact and blocks the next fresh request / $continuation', () async {
      if (continuation) await send().drain<void>();
      responder = (req) async => req.url.host == planHost
          ? sse('data: {"choices":[{"delta":{"content":"保留我"}}]}\n\n'
                'data: {"base_resp":{"status_code":2067}}\n\n')
          : sse();
      final text = StringBuffer();
      await expectLater(send().forEach((d) => text.write(d.content)),
          throwsA(continuation ? isA<PinnedPlanQuotaExhausted>() : isA<FirstChannelFailure>()));
      expect(text.toString(), '保留我');
      expect(hosts(), [if (continuation) planHost, planHost]);
      session = FirstChannelSession();
      await send(role: FirstChannelRole.work).drain<void>();
      expect(hosts(), [if (continuation) planHost, planHost, official]);
    });
  }

  test('preserve alignment only once real content arrives', () async {
    responder = (_) async => sse(
      'data: \n\ndata: {"choices":[{"delta":{"content":"\\n  ","reasoning_content":"\\t"}}]}\n\n'
      'data: {"choices":[{"delta":{"content":"story","reasoning_content":"thought"},"finish_reason":"stop"}]}\n\n'
      'data: [DONE]\n\n');
    final events = await send().toList();
    expect(events.first.content, '\n  story');
    expect(events.first.reasoning, '\tthought');
    expect(events.first.finishReason, 'stop');
    expect(events.last.done, isTrue);
    expect(hosts(), [planHost]);
  });

  test('whitespace-only thinking never prefixes the retry', () async {
    responder = (_) async => calls.length == 1
        ? sse('data: {"choices":[{"delta":{"reasoning_content":"\\t "}}]}\n\ndata: [DONE]\n\n')
        : sse();
    final events = await send().toList();
    expect(events.first.reasoning, isEmpty);
    expect(events.first.content, 'ok');
    expect(hosts(), [planHost,planHost]);
  });

  for (final scenario in ['inner', 'malformed', 'auth']) {
    test('only a cut-off envelope retries JSON / $scenario', () async {
      responder = (request) async {
        if (request.url.host == official) return http.Response(okJson, 200);
        return switch (scenario) {
          'inner' => http.Response('{"choices":[{"message":{"content":"{"},"finish_reason":"stop"}]}', 200),
          'malformed' => http.Response('{"choices":??}', 200),
          _ => http.Response('', 401),
        };
      };
      expect((await jsonCall())['ok'], isTrue);
      expect(hosts(), [planHost,official]);
    });
  }

  const optional = <Map<String,Object?>>[
    {'type':'function','function':{'name':'agent_request','parameters':{'type':'object'}}},
  ];
  Future<void> model(String id) => FirstChannelPlan(
      enabled:true, apiKey:plan.apiKey, model:id).save(secure);

  test('optional rejection and network failure share two plan attempts; cache by model', () async {
    await model('TextOnly');
    responder = (_) async {
      if (calls.length == 1) return http.Response('tools unsupported', 400);
      if (calls.length == 2) throw const SocketException('interrupted');
      return sse();
    };
    await send(tools:optional).drain<void>();
    expect(hosts(), [planHost,planHost,official]);
    expect(body(0)['tools'], isNotEmpty);
    expect(body(1).containsKey('tools'), isFalse);
    expect(body(2)['tools'], isNotEmpty);
    expect(session.planAttempts, 2);
    session = FirstChannelSession(retryDelay:Duration.zero);
    await send(tools:optional).drain<void>();
    expect(body(3).containsKey('tools'), isFalse);
    await model('OtherPlan');
    session = FirstChannelSession(retryDelay:Duration.zero);
    await send(tools:optional).drain<void>();
    expect(body(4)['tools'], isNotEmpty);
    expect(hosts(), [planHost,planHost,official,planHost,planHost]);
  });

  for (final scenario in ['auth', 'quota', 'required', 'task', 'other400', 'late']) {
    test('optional recovery never discards a required tool or an explicit refusal / $scenario', () async {
      await model('Boundary-$scenario');
      responder = (request) async {
        if (request.url.host == official) return sse();
        if (scenario == 'late' && calls.length == 1) throw const SocketException('lost');
        if (scenario == 'quota') {
          return http.Response('{"error":{"code":2056,"message":"tools unsupported"}}', 422);
        }
        return http.Response(scenario == 'other400' ? 'context length' : 'tools unsupported',
            scenario == 'auth' ? 401 : 400);
      };
      await send(tools: scenario == 'task'
          ? [{'type':'function','function':{'name':'lookup'}}] : optional,
          toolChoice: scenario == 'required' ? 'required' : null).drain<void>();
      expect(hosts(), [planHost, if (scenario == 'late') planHost, official]);
      for (var i=0; i<calls.length; i++) { expect(body(i)['tools'], isNotEmpty); }
    });
  }

  test('a newly exhausted pool blocks only plans without credit permission', () async {
    Future<void> prime(int status) async {
      final quota = await MPlanQuota.read(plan.apiKey, refresh:true,
          clientFactory:() => MockClient((_) async => http.Response(jsonEncode({
            'model_remains':[{'model_name':'general','current_weekly_status':status,
                'current_weekly_used_percent':status == 2 ? '100%' : '25%'}],
          }), 200)));
      expect(quota?.exhausted,status == 2);
    }
    await const FirstChannelPlan(enabled:true,apiKey:'plan-secret',model:'PlanExact',allowCredits:false)
        .save(secure);
    await prime(1);
    responder = (_) async {
      if (calls.length == 1) {
        await prime(2);
        throw const SocketException('lost');
      }
      return sse();
    };
    await send().drain<void>();
    expect(hosts(), [planHost,official]);
    await prime(1);
    session = FirstChannelSession(retryDelay:Duration.zero);
    await send().drain<void>();
    await prime(2);
    await expectLater(send().drain<void>(), throwsA(isA<PinnedPlanQuotaExhausted>()));
    expect(hosts(), [planHost,official,planHost]);
    await plan.save(secure);
    await prime(2);
    session = FirstChannelSession(retryDelay:Duration.zero);
    await send().drain<void>();
    await send().drain<void>();
    expect(hosts(), [planHost,official,planHost,planHost,planHost]);
  });

  group('creative M Plan spending guard', () {
    Stream<DeepSeekDelta> build({FirstChannelRole role = FirstChannelRole.work}) =>
        client.streamChat(apiKey: 'official-secret', model: DeepSeekModelProfile.flash,
          effort: ReasoningEffort.high, messages: messages, usageLane: 'creative_build',
          firstChannelRole: role, firstChannelSession: session);
    Future<Map<String, dynamic>> creativeJson(String lane) => client.jsonCompletion(
        apiKey: 'official-secret', model: DeepSeekModelProfile.flash,
        messages: messages, usageLane: lane, firstChannelSession: session);
    Matcher blocked({bool pause = false}) => throwsA(
        isA<CreativePlanBlocked>().having((e) => e.pause, 'pause', pause));

    test('a lost connection retries the same work model and then stops', () async {
      responder = (req) async {
        if (req.url.host == planHost) throw const SocketException('signal lost');
        return sse();
      };
      await expectLater(build().drain<void>(), blocked());
      expect(hosts(), [planHost, planHost]);
      expect([body(0)['model'], body(1)['model']], ['WorkExact', 'WorkExact']);
      expect(officialCharges, isEmpty);
    });

    test('a successful retry after an empty stream keeps the subscription', () async {
      responder = (_) async => calls.length == 1 ? sse('data: [DONE]\n\n') : sse();
      expect((await build().toList()).first.content, 'ok');
      expect(hosts(), [planHost, planHost]);
    });

    for (final lane in ['creative_inspiration', 'creative_illustration_planning',
        'creative_visual_review']) {
      test('JSON temporary failure cannot spend official funds / $lane', () async {
        responder = (req) async => req.url.host == planHost
            ? http.Response('{"error":{"code":2064}}', 503) : http.Response(okJson, 200);
        await expectLater(creativeJson(lane), blocked());
        expect(hosts(), [planHost, planHost]);
        expect(officialCharges, isEmpty);
      });
    }

    for (final code in [2056, 2062, 2057, 2068]) {
      test('a denial or its cooldown cannot authorize official fallback / $code', () async {
        final pause = code == 2057 || code == 2068;
        responder = (req) async => req.url.host == planHost
            ? sse('data: {"base_resp":{"status_code":$code}}\n\n') : sse();
        await expectLater(build().drain<void>(), blocked(pause: pause));
        session = FirstChannelSession(retryDelay: Duration.zero);
        await expectLater(build().drain<void>(), blocked(pause: pause));
        expect(hosts(), [planHost]);
      });
    }

    test('a number in a rate limit message cannot authorize spending now or later', () async {
      responder = (req) async => req.url.host == planHost
          ? http.Response('{"error":{"code":429,"message":"request 2053 tokens over limit"}}', 429)
          : sse();
      await expectLater(build().drain<void>(), blocked());
      session = FirstChannelSession(retryDelay: Duration.zero);
      await expectLater(build().drain<void>(), blocked());
      expect(hosts(), [planHost]);
      expect(officialCharges, isEmpty);
    });

    test('ordinary work fallback does not authorize creative spending during cooldown', () async {
      responder = (req) async => req.url.host == planHost
          ? sse('data: {"base_resp":{"status_code":2056}}\n\n') : sse();
      await send(role: FirstChannelRole.work).drain<void>();
      expect(hosts(), [planHost, official]);
      session = FirstChannelSession(retryDelay: Duration.zero);
      await expectLater(build().drain<void>(), blocked());
      expect(hosts(), [planHost, official]);
    });

    for (final oldCode in [null, 2053]) {
      test('a legacy cooldown cannot prove depletion / $oldCode', () async {
        await secure.writePlanBackoff('account', jsonEncode({
          'hash': plan.fingerprint,
          'until': DateTime.now().add(const Duration(minutes: 1)).millisecondsSinceEpoch,
          'reason': '积分不足', if (oldCode != null) 'code': oldCode,
        }));
        await expectLater(build().drain<void>(), blocked());
        expect(calls, isEmpty);
      });
    }

    for (final code in [2053, 2067]) {
      test('confirmed depletion before output permits official fallback / $code', () async {
        responder = (req) async => req.url.host == planHost
            ? sse('data: {"base_resp":{"status_code":$code}}\n\n') : sse();
        await build().drain<void>();
        expect(hosts(), [planHost, official]);
        expect(body(1)['model'], DeepSeekModelProfile.flash.apiName);
      });
    }

    test('a subscription receipt is cleared before official dispatch without a receipt', () async {
      final receiptsAtDispatch = <int>[];
      session = FirstChannelSession(onAttempt: () => receiptsAtDispatch.add(usage.length));
      responder = (req) async => req.url.host == planHost
          ? sse('data: {"choices":[],"usage":{"prompt_tokens":123,"completion_tokens":1}}\n\n'
                'data: {"base_resp":{"status_code":2067}}\n\n')
          : sse();
      await build().drain<void>();
      expect(hosts(), [planHost, official]);
      expect(receiptsAtDispatch, [0, 1]);
      expect(usage.single.provider, FirstChannelPlan.provider);
      expect(usage.length, receiptsAtDispatch.last);
      // A fresh account denial applies to a later step of the same work.
      session = FirstChannelSession();
      await build().drain<void>();
      expect(hosts(), [planHost, official, official]);
      expect(session.routeDecision, 'exhausted');
      expect(session.routeReason, '2067');
      expect(session.planAttempts, 0);
      expect(session.officialAttempts, 1);
    });

    test('depletion after partial work never replays the request', () async {
      responder = (_) async => sse('data: {"choices":[{"delta":{"content":"draft"}}]}\n\n'
          'data: {"base_resp":{"status_code":2067}}\n\n');
      final text = StringBuffer();
      await expectLater(build().forEach((d) => text.write(d.content)), throwsException);
      expect(text.toString(), 'draft');
      expect(hosts(), [planHost]);
    });

    for (final allowCredits in [false, true]) {
      test('fresh empty weekly pool respects credit permission / $allowCredits', () async {
        await FirstChannelPlan(enabled: true, apiKey: plan.apiKey, model: plan.model,
            workModel: plan.workModel, allowCredits: allowCredits).save(secure);
        final quota = await MPlanQuota.read(plan.apiKey, refresh: true,
            clientFactory: () => MockClient((_) async => http.Response(jsonEncode({
              'model_remains': [{'model_name': 'general', 'current_weekly_status': 2,
                'current_weekly_used_percent': '100%'}],
            }), 200)));
        expect(quota?.exhausted, isTrue);
        await build().drain<void>();
        expect(hosts(), [allowCredits ? planHost : official]);
      });
    }

    test('a missing work model pauses without a paid request', () async {
      await const FirstChannelPlan(enabled: true, apiKey: 'plan-secret').save(secure);
      await expectLater(build().drain<void>(), blocked(pause: true));
      expect(calls, isEmpty);
    });

    test('an unreadable plan cannot be confused with a disabled plan', () async {
      await secure.writeFirstPlanRaw('{"enabled":true,');
      await expectLater(build().drain<void>(), blocked(pause: true));
      expect(calls, isEmpty);
    });

    test('a mismatched saved plan cannot silently switch to official', () async {
      session = FirstChannelSession(expectedPlanFingerprint: 'previous-profile');
      await expectLater(build().drain<void>(), blocked(pause: true));
      expect(calls, isEmpty);
    });

    test('a direct route never bypasses active work subscription protection', () async {
      await expectLater(build(role: FirstChannelRole.direct).drain<void>(), blocked(pause: true));
      expect(calls, isEmpty);
      expect(session.officialAttempts, 0);
    });

    test('a plan disabled after binding pauses this in-flight work turn', () async {
      session = FirstChannelSession(expectedPlanFingerprint: plan.fingerprint);
      await const FirstChannelPlan().save(secure);
      await expectLater(build().drain<void>(), blocked(pause: true));
      expect(calls, isEmpty);
    });

    test('a disabled plan keeps the original work route', () async {
      await const FirstChannelPlan().save(secure);
      await build().drain<void>();
      expect(hosts(), [official]);
    });
  });

  test('change of profile cancels the old pinned session',()async{
    await send().drain<void>();
    await const FirstChannelPlan().save(secure);
    await expectLater(send().drain<void>(),throwsA(isA<GenerationSuspendedByRuntimeGateException>()));
    expect(hosts(),[planHost]);
  });
}
