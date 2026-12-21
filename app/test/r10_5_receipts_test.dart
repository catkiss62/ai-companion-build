import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/ai/chat_api_provider.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/durable_generation_runner.dart';
import 'package:ai_companion_localfirst/core/ai/final_reply_control.dart';
import 'package:ai_companion_localfirst/core/ai/jev_decision_gateway.dart';
import 'package:ai_companion_localfirst/core/ai/playful_self_judge.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_client.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_config.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/personality/playful_form_state.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getTemporaryPath() async => path;
}

http.Response _stream(String content, {String? tool, Map<String, Object?>? args}) {
  final delta = tool == null ? {'content': content} : {
    'reasoning_content': 'private-thought-$tool',
    'tool_calls': [
      {'index': 0, 'id': 'id-$tool', 'type': 'function',
        'function': {'name': tool, 'arguments': jsonEncode(args)}},
    ],
  };
  final frame = jsonEncode({
    'choices': [{'delta': delta, 'finish_reason': tool == null ? 'stop' : 'tool_calls'}],
    'usage': {'prompt_tokens': 10, 'completion_tokens': 5,
      'completion_tokens_details': {'reasoning_tokens': 2}, 'total_tokens': 17},
  });
  return http.Response.bytes(utf8.encode('data: $frame\n\ndata: [DONE]\n\n'), 200,
      headers: {'content-type': 'text/event-stream; charset=utf-8'});
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  for (final third in [false, true]) {
    for (final reason in ['repetition', 'unsupported', 'takeover']) {
      test('R10.5 third=$third $reason retains the optional receipt exactly once', () async {
        final directory = await Directory.systemTemp.createTemp('r105-receipts-');
        final paths = PathProviderPlatform.instance;
        PathProviderPlatform.instance = _Paths(directory.path);
        const bridge = MethodChannel('ai_companion/system');
        final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(bridge,
            (call) async => call.method == 'runtimeProcessEpoch' ? 'fixture' : null);
        FlutterSecureStorage.setMockInitialValues({});
        final db = await AppDatabase.createForTesting(databaseFactoryFfi);
        final secure = SecureConfig.forTesting(const FlutterSecureStorage());
        await secure.writeApiKey('first-fixture');
        await secure.writeEndpoint('http://first.invalid/chat');
        if (third) {
          await secure.writeThirdChannel(const ThirdChannelConfig(enabled: true,
              modelName: 'third-fixture', baseUrl: 'http://gateway.invalid/v1', apiKey: 'third'));
        } else {
          await secure.writeChatProvider(ChatApiProvider.aiWangYouGemini);
          await secure.writeAiWangYouApiKey('second');
          await secure.writeAiWangYouEndpoint('http://second.invalid/v1/chat/completions');
          await secure.writeAiWangYouModel('second-fixture');
        }

        const old = '「今天的风看起来很轻。」';
        const fixed = '「可以分享视频，也能管理工作提醒。」';
        final control = FinalReplyControl();
        final authors = <String>[];
        final prompts = <List>[];
        var reads = 0;
        Future<http.Response> handle(http.Request request) async {
          if (request.url.path == '/health') return http.Response('{"status":"ok"}', 200);
          final body = jsonDecode(request.body) as Map;
          final messages = body['messages'] as List;
          final tools = (body['tools'] as List? ?? []).map((t) => t['function']['name']);
          if (request.url.host == 'first.invalid') {
            if (tools.contains('system_self_read') && prompts.length == 1 &&
                !messages.any((m) => m['tool_call_id'] == 'id-system_self_read')) {
              reads++;
              return _stream('', tool: 'system_self_read', args: {'scope': 'facts'});
            }
            if (tools.any((name) => name != 'agent_request')) return _stream('已有资料足够。');
            if (body.containsKey('max_tokens')) return _stream('{}');
          }
          authors.add(request.url.host);
          prompts.add(messages);
          if (prompts.length == 1) {
            return _stream('', tool: 'agent_request', args: {
              'goal': '查看已有系统能力', 'families': ['system'],
            });
          }
          if (prompts.length == 2) {
            return _stream(reason == 'unsupported' ? '屏幕上最后停在那堆呆毛的调试页上。' : old);
          }
          return _stream(fixed);
        }

        final client = DeepSeekClient(secureConfig: secure,
            thirdClientFactory: () => ThirdChannelClient(clientFactory: () => MockClient(handle)),
            streamClientFactory: () => MockClient(handle),
            jsonClientFactory: () => MockClient((_) async => http.Response(jsonEncode({
              'choices': [{'message': {'content': '{}'}, 'finish_reason': 'stop'}],
            }), 200)));
        final judge = PlayfulSelfJudge(client: client,
            jevGateway: JevDecisionGateway(enabledReader: () async => false),
            fallbackClassifier: (_, text) async {
              // The first candidate is complete and hasn't been committed yet.
              if (reason == 'takeover' && text.contains('今天的风')) control.requestDeepSeek();
              return PlayfulSelfActivity.none;
            });
        try {
          await db.setSetting('nsfw_manual_override', 'off');
          await db.setSetting('cedar_toy_enabled', '0');
          if (reason == 'repetition') {
            await db.insertMessage(ChatMessage(id: 'old', role: 'assistant',
                content: old, createdAt: DateTime.now().subtract(const Duration(minutes: 1))));
          }
          await db.tryAcquireLocalLease('chat_turn_lease');
          final job = await db.createGenerationTurn(
              user: ChatMessage(id: 'user', role: 'user', content: '继续聊吧', createdAt: DateTime.now()),
              assistantMessageId: 'a', model: 'deepseek-v4-flash', reasoningEffort: 'high');
          final result = await DurableGenerationRunner(db: db, client: client,
              secureConfig: secure, selfJudge: judge).run(job, replyControl: control);
          expect(result.status, 'completed', reason: '${result.error}');
          final external = third ? 'gateway.invalid' : 'second.invalid';
          expect(authors, [external, external, reason == 'takeover' ? 'first.invalid' : external]);
          expect(reads, 1);
          expect(result.assistant!.content, contains('管理工作提醒'));
          String receipt(List prompt) {
            final replies = prompt.where((m) => m['role'] == 'tool' &&
                m['tool_call_id'] == 'id-agent_request');
            expect(replies.length, 1);
            final reply = replies.single;
            final call = prompt[prompt.indexOf(reply) - 1];
            expect(call['role'], 'assistant');
            expect((call['tool_calls'] as List).single['id'], 'id-agent_request');
            return reply['content'] as String;
          }
          final original = receipt(prompts[1]);
          final outcome = (jsonDecode(original)['outcomes'] as List).single;
          expect(outcome['tool'], 'system_self.read');
          expect(outcome['data'], contains('【SYSTEM FACTS'));
          expect(receipt(prompts.last), original);
          final last = jsonEncode(prompts.last);
          expect(last.contains('private-thought-'), isFalse);
          expect(last.contains('id-system_self_read'), isFalse);
          expect(last.contains('事实与重复修正'), reason != 'takeover');
        } finally {
          client.close();
          await db.releaseLocalLease('chat_turn_lease');
          await db.closeForTesting();
          messenger.setMockMethodCallHandler(bridge, null);
          PathProviderPlatform.instance = paths;
          await directory.delete(recursive: true);
        }
      });
    }
  }
}
