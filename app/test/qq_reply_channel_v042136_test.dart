import 'dart:async';
import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ai_companion_localfirst/core/ai/chat_api_provider.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_failure.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_private_config.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_reply_generator.dart';

class _Config extends SecureConfig {
  _Config({this.onEndpointRead}):super.forTesting(const FlutterSecureStorage());
  final void Function()? onEndpointRead;
  @override Future<String?> readApiKey()async=>'first-key';
  @override Future<String> readEndpoint()async{
    onEndpointRead?.call();return 'https://first.test/chat';
  }
  @override Future<String?> readAiWangYouApiKey()async=>'second-key';
  @override Future<String> readAiWangYouEndpoint()async=>'https://second.test/chat';
  @override Future<String> readAiWangYouModel()async=>'configurable-second-model';
  @override Future<ChatApiProvider> readChatProvider()async=>ChatApiProvider.aiWangYouGemini;
}
class _ReplyTransport extends http.BaseClient {
  final bytes = StreamController<List<int>>();
  final closed = Completer<void>();

  void event(Object data) => bytes.add(utf8.encode('data: ${jsonEncode(data)}\n\n'));
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      http.StreamedResponse(bytes.stream, 200);
  @override
  void close() {
    if (closed.isCompleted) return;
    closed.complete();
    unawaited(bytes.close());
  }
}

http.Response sse(String text,{String finish='stop'})=>http.Response.bytes(utf8.encode(
  'data: ${jsonEncode({'choices':[{'delta':{'content':text},'finish_reason':finish}]})}\n\ndata: [DONE]\n\n'),200,
  headers:{'content-type':'text/event-stream; charset=utf-8'});

void main(){
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final scenario in ['body', 'reasoning', 'tool', 'length', 'empty', 'official']) {
    test('QQ does not requeue a paid M Plan fragment / $scenario', () async {
      final secure = _Config();
      FlutterSecureStorage.setMockInitialValues({});
      addTearDown(() => FlutterSecureStorage.setMockInitialValues({}));
      if (scenario != 'official') {
        await const FirstChannelPlan(enabled: true, apiKey: 'plan-key', model: 'plan-model').save(secure);
      }
      final hosts = <String>[];
      final client = DeepSeekClient(secureConfig: secure, streamClientFactory: () => MockClient((request) async {
        hosts.add(request.url.host);
        if (scenario == 'empty') {
          return hosts.length == 1 ? http.Response('', 200) : sse('完整的订阅回复');
        }
        if (scenario == 'length') return sse('没有写完', finish: 'length');
        final delta = switch (scenario) {
          'reasoning' => {'reasoning_content': '尚未完成'},
          'tool' => {'tool_calls': [{'index': 0, 'id': 'partial', 'function': {'name': 'tool', 'arguments': '{'}}]},
          _ => {'content': '半句话'},
        };
        final event = jsonEncode({'choices': [{'delta': delta}]});
        return http.Response.bytes(utf8.encode('data: $event\n\n'), 200,
          headers: {'content-type': 'text/event-stream; charset=utf-8'});
      }));
      addTearDown(client.close);
      final generator = QqReplyGenerator(client: client, secure: secure, current: () async => true);
      final pending = generator.generate(channel: 'first', firstModel: DeepSeekModelProfile.flash,
        firstEffort: ReasoningEffort.high, secondEffort: ReasoningEffort.high,
        messages: const [{'role':'user','content':'你好'}]);
      if (scenario == 'empty') {
        expect(await pending, '完整的订阅回复');
        expect(hosts, ['api.minimax.cn', 'api.minimax.cn']);
      } else if (scenario == 'official') {
        await expectLater(pending, throwsA(predicate<Object>(QqFailure.retryable)));
        expect(hosts, ['first.test']);
      } else {
        await expectLater(pending, throwsA(isA<QqOperationFailure>()
            .having((e) => e.code, 'failure', 'reply_incomplete')
            .having((e) => QqFailure.retryable(e), 'batch can be retried', isFalse)));
        expect(hosts, ['api.minimax.cn']);
      }
    });
  }
  for(final scenario in ['first','second_success','second_retry','second_fallback','partial_fallback','stopped','all_failed']){
    test('QQ production reply generator: $scenario',()async{
      final requests=<http.Request>[];var current=true,secondaryCalls=0;
      final statuses=<String>[];
      final client=DeepSeekClient(streamClientFactory:()=>MockClient((request)async{
        requests.add(request);
        final body=jsonDecode(request.body) as Map;
        if(request.url.host=='second.test'){
          secondaryCalls++;
          expect(body['model'],'configurable-second-model');
          expect(request.headers['Authorization'],'Bearer second-key');
          if(scenario=='second_success'||scenario=='second_retry'&&secondaryCalls==2)return sse('第二通道完整回复');
          if(scenario=='stopped')current=false;
          if(scenario=='partial_fallback')return sse('不该送出的半句',finish:'length');
          return http.Response('upstream failure',503);
        }
        expect(request.url.host,'first.test');
        expect(body['model'],'configured-deepseek-next');
        expect(request.headers['Authorization'],'Bearer first-key');
        if(scenario=='all_failed')return http.Response('first unavailable',503);
        return sse('DeepSeek完整回复');
      }));
      try{
        final generator=QqReplyGenerator(client:client,secure:_Config(),current:()async=>current,onStatus:statuses.add);
        final future=generator.generate(channel:scenario=='first'?'first':'second',
          firstModel:DeepSeekModelProfile.fromApiName('configured-deepseek-next'),
          firstEffort:ReasoningEffort.high,secondEffort:ReasoningEffort.low,
          messages:const[{'role':'user','content':'你好'}]);
        if(scenario=='stopped'||scenario=='all_failed'){
          await expectLater(future,throwsA(anything));
          expect(requests.where((r)=>r.url.host=='first.test').length,scenario=='stopped'?0:1);
        }else{
          final output=await future;
          expect(output,scenario=='second_success'||scenario=='second_retry'?'第二通道完整回复':'DeepSeek完整回复');
          expect(output,isNot(contains('半句')));
          expect(secondaryCalls,scenario=='first'?0:scenario=='second_success'?1:2);
          expect(requests.where((r)=>r.url.host=='first.test').length,
            scenario=='second_success'||scenario=='second_retry'?0:1);
        }
      }finally{client.close();}
    });
  }
  test('QQ explicit relay retry keeps one profile while App defaults to first', () async {
    FlutterSecureStorage.setMockInitialValues({});
    addTearDown(() => FlutterSecureStorage.setMockInitialValues({}));
    final config = SecureConfig.forTesting(const FlutterSecureStorage());
    await config.writeChatProvider(ChatApiProvider.deepSeek);
    await config.saveFirstProfile('first-fixture', 'https://first.invalid/v1/chat/completions');
    Future<void> setRelay(String id) => config.saveSecondProfile(
        'relay-fixture-$id', 'https://$id.invalid/v1/chat/completions', 'relay-model-$id');
    await setRelay('original');
    final calls = <String>[];
    final client = DeepSeekClient(secureConfig: config, streamClientFactory: () => MockClient((req) async {
      final payload = jsonDecode(utf8.decode(req.bodyBytes)) as Map;
      final keyMatches = req.headers['authorization'] == 'Bearer relay-fixture-original';
      calls.add('${req.url.host} ${payload['model']} $keyMatches');
      if (calls.length == 1) return http.Response('temporary', 503);
      return sse('第二通道');
    }));
    addTearDown(client.close);
    final generator = QqReplyGenerator(client:client, secure:config, current:() async => true,
      onFailure:(phase, error, index) async {
        if (phase == 'second_reply' && index == 1) await setRelay('updated');
      });
    final result = await generator.generate(channel:'second', firstModel:DeepSeekModelProfile.flash,
      firstEffort:ReasoningEffort.high, secondEffort:ReasoningEffort.low,
      messages:const [{'role':'user','content':'试一下'}]);
    expect(result, '第二通道');
    expect(calls, ['original.invalid relay-model-original true', 'original.invalid relay-model-original true']);
    expect((await config.readSecondProfile()).model, 'relay-model-updated');
  });

  test('QQ rechecks accepted context after awaiting secure configuration',()async{
    var current=true,requests=0;
    final client=DeepSeekClient(streamClientFactory:()=>MockClient((request)async{
      requests++;return sse('不应请求模型');
    }));
    try{
      final generator=QqReplyGenerator(client:client,
        secure:_Config(onEndpointRead:(){current=false;}),current:()async=>current);
      await expectLater(generator.generate(channel:'first',firstModel:DeepSeekModelProfile.flash,
        firstEffort:ReasoningEffort.high,secondEffort:ReasoningEffort.high,
        messages:const[{'role':'user','content':'旧存档的问题'}]),throwsA(anything));
      expect(requests,0);
    }finally{client.close();}
  });
  test('QQ bounds a continuously progressing unfinished second reply before fallback',()async{
    var secondaryCalls=0;
    final client=DeepSeekClient(streamClientFactory:()=>MockClient.streaming((request,body)async{
      if(request.url.host=='second.test'){
        secondaryCalls++;
        // Real parsed model progress arrives frequently: an idle timeout
        // alone would never finish this attempt.
        return http.StreamedResponse(Stream<List<int>>.periodic(const Duration(milliseconds:10),(_)=>
          utf8.encode('data: ${jsonEncode({'choices':[{'delta':{'reasoning_content':'继续思考'}}]})}\n\n')),200);
      }
      return http.StreamedResponse(Stream.value(sse('限时后完整兜底').bodyBytes),200);
    }));
    try{
      final output=await QqReplyGenerator(client:client,secure:_Config(),current:()async=>true,
        secondTimeout:const Duration(milliseconds:200),firstTimeout:const Duration(seconds:2))
        .generate(channel:'second',firstModel:DeepSeekModelProfile.flash,
          firstEffort:ReasoningEffort.high,secondEffort:ReasoningEffort.high,
          messages:const[{'role':'user','content':'你好'}]);
      expect(secondaryCalls,2);expect(output,'限时后完整兜底');
    }finally{client.close();}
  });
  test('QQ accepts a completed reply without waiting for the relay to close SSE',()async{
    var secondaryCalls=0,firstCalls=0;
    final client=DeepSeekClient(streamClientFactory:()=>MockClient.streaming((request,body)async{
      if(request.url.host=='second.test'){
        secondaryCalls++;
        return http.StreamedResponse(Stream<List<int>>.periodic(const Duration(milliseconds:10),(index)=>
          utf8.encode('data: ${jsonEncode({'choices':[index==0
            ? {'delta':{'content':'第二通道已经完成'},'finish_reason':'stop'}
            : {'delta':{'reasoning_content':'连接仍未关闭'}}]})}\n\n')),200);
      }
      firstCalls++;return http.StreamedResponse(Stream.value(sse('不该兜底').bodyBytes),200);
    }));
    try{
      final output=await QqReplyGenerator(client:client,secure:_Config(),current:()async=>true,
        secondTimeout:const Duration(milliseconds:200),firstTimeout:const Duration(seconds:2))
        .generate(channel:'second',firstModel:DeepSeekModelProfile.flash,
          firstEffort:ReasoningEffort.high,secondEffort:ReasoningEffort.high,
          messages:const[{'role':'user','content':'你好'}]);
      expect(output,'第二通道已经完成');expect(secondaryCalls,1);expect(firstCalls,0);
    }finally{client.close();}
  });
  for (final scenario in ['inline', 'separate', 'inline_and_tail', 'duplicate_tail', 'cumulative', 'no_usage', 'open_connection', 'open_with_usage', 'failed_tail']) {
    test('completed QQ reply and usage: $scenario', () async {
      final transport = _ReplyTransport();
      final usage = <DeepSeekUsageEvent>[];
      final billed = <Object?>[];
      final recorded = Completer<void>();
      var requests = 0;
      final client = DeepSeekClient(
        relayTailGrace: const Duration(milliseconds: 250),
        streamClientFactory: () { requests++; return transport; },
        runCostRecorder: (attempt) async {
          if (attempt['usage'] == null) return;
          billed.add(attempt['usage']);
          if (!recorded.isCompleted) recorded.complete();
        },
        onUsage: (event) async { usage.add(event); },
      );
      addTearDown(client.close);
      const counts = {'prompt_tokens': 11, 'completion_tokens': 7};
      if (scenario == 'cumulative') {
        transport.event({'usage': {'prompt_tokens': 11, 'completion_tokens': 1},
          'choices': [{'delta': {'reasoning_content': '早期累积计数'}}]});
      }
      transport.event({
        'choices': [{'delta': {'content': '已完成'}, 'finish_reason': 'stop'}],
        if ({'inline','inline_and_tail','open_with_usage'}.contains(scenario)) 'usage': counts,
        if (scenario == 'cumulative') 'usage': {'prompt_tokens': 11, 'completion_tokens': 4},
      });
      final body = await QqReplyGenerator(client: client, secure: _Config(),
        current: () async => true).generate(
          channel: 'first', firstModel: DeepSeekModelProfile.flash,
          firstEffort: ReasoningEffort.high, secondEffort: ReasoningEffort.low,
          messages: const [{'role':'user', 'content':'合成输入'}]);
      expect(body, '已完成');
      // The complete text is ready even though our transport hasn't closed or
      // supplied a separate usage block. Late content/errors cannot reopen it.
      final inline = {'inline', 'inline_and_tail', 'open_with_usage'}.contains(scenario);
      final separate = {'separate', 'inline_and_tail', 'duplicate_tail', 'cumulative'}.contains(scenario);
      expect(transport.closed.isCompleted, isFalse);
      if (separate) {
        transport.event({'choices': [], 'usage': counts});
        if (scenario == 'duplicate_tail') transport.event({'choices': [], 'usage': counts});
        transport.event({'choices': [{'delta': {'content': '迟到内容'}}]});
      }
      if (scenario == 'failed_tail') transport.bytes.addError(StateError('late error'));
      if (!{'open_connection', 'open_with_usage', 'failed_tail'}.contains(scenario)) {
        transport.bytes.add(utf8.encode('data: [DONE]\n\n'));
      }
      await transport.closed.future.timeout(const Duration(seconds: 4));
      expect(requests, 1);
      if (inline || separate) {
        await recorded.future.timeout(const Duration(seconds: 4));
        expect(billed, [counts]);
        expect(usage.single.inputTokens, 11);
        expect(usage.single.outputTokens, 7);
        expect(usage.single.lane, 'qq_private_reply');
      } else {
        expect(usage, isEmpty);
        expect(billed, isEmpty);
      }
    });
  }
  test('QQ channel persists independently and does not change App reply provider',()async{
    FlutterSecureStorage.setMockInitialValues({'chat_api_provider':'aiwangyou_gemini'});
    final config=const QqPrivateConfig(appId:'123',secret:'device-only',namespace:'binding',replyChannel:'first');
    await config.save();
    expect((await QqPrivateConfig.read()).replyChannel,'first');
    expect(await SecureConfig.instance.readChatProvider(),ChatApiProvider.aiWangYouGemini);
    await config.withReplyChannel('second').save();
    expect((await QqPrivateConfig.read()).replyChannel,'second');
    expect(await SecureConfig.instance.readChatProvider(),ChatApiProvider.aiWangYouGemini);
  });
}
