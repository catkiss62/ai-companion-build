import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/ai/chat_api_provider.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/durable_generation_runner.dart';
import 'package:ai_companion_localfirst/core/ai/final_reply_control.dart';
import 'package:ai_companion_localfirst/core/ai/routed_vision_client.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_client.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_config.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/message_attachment.dart';
import 'package:ai_companion_localfirst/core/storage/message_attachment_storage.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/features/chat/chat_controller.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path); final String path;
  @override Future<String?> getApplicationSupportPath() async => path;
  @override Future<String?> getTemporaryPath() async => path;
}

class _ImageFile extends MessageAttachmentStorage {
  _ImageFile(this.file);
  final File file;
  @override
  Future<File> fileFor(String path) async => file;
}
http.Response _stream(String text, {bool tools = false}) => http.Response.bytes(utf8.encode(
  'data: ${jsonEncode({'choices': [{'delta': tools ? {'tool_calls': [
    {'index': 0, 'id': 'gateway-entry', 'type': 'function', 'function': {'name': 'agent_request',
      'arguments': jsonEncode({'goal': '查看已有系统能力', 'families': ['system']})}}]} : {'content': text},
    'finish_reason': tools ? 'tool_calls' : 'stop'}], 'usage': {'prompt_tokens': 10, 'completion_tokens': 5,
      'completion_tokens_details': {'reasoning_tokens': 2}, 'total_tokens': 17}})}\n\ndata: [DONE]\n\n'),
  200, headers: {'content-type': 'text/event-stream; charset=utf-8'});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); sqfliteFfiInit();
  test(
    'chat keeps the vision fallback and the later reply fallback independently',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'chat-vision-fallback-',
      );
      final paths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(directory.path);
      const bridge = MethodChannel('ai_companion/system');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        bridge,
        (call) async =>
            call.method == 'runtimeProcessEpoch' ? 'fixture-process' : null,
      );
      FlutterSecureStorage.setMockInitialValues({});
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      final secure = SecureConfig.forTesting(const FlutterSecureStorage());
      await secure.writeApiKey('first-fixture');
      await secure.writeEndpoint('http://first.invalid/chat');
      await secure.writeVisionApiKey('qwen-fixture');
      await secure.writeVisionEndpoint('http://qwen.invalid/vision');
      await secure.writeThirdChannel(
        const ThirdChannelConfig(
          enabled: true,
          baseUrl: 'http://gateway.invalid/v1',
          apiKey: 'third-fixture',
        ),
      );
      final client = DeepSeekClient(
        secureConfig: secure,
        thirdClientFactory: () => ThirdChannelClient(
          clientFactory: () =>
              MockClient((_) async => http.Response('{}', 503)),
        ),
        streamClientFactory: () =>
            MockClient((_) async => _stream('<emotion>正常</emotion>\n「看到照片了。」')),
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
      final attempted = <String>[];
      final vision = RoutedVisionClient(
        secure: secure,
        db: db,
        clientFactory: () => MockClient((request) async {
          attempted.add(request.url.host);
          if (request.url.host == 'qwen.invalid')
            return http.Response('{}', 503);
          return http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {'content': '{"summary":"A test image."}'},
                },
              ],
            }),
            200,
          );
        }),
      );
      final file = await File(
        '${directory.path}/thumbnail.png',
      ).writeAsBytes([1, 2, 3]);
      final controller = ChatController(
        db: db,
        client: client,
        visionClient: vision,
        secureConfig: secure,
        attachmentStorage: _ImageFile(file),
        externalRecoveryOrchestrator: true,
      );
      try {
        await db.setSettingsAtomically({
          for (final key in [
            'tts_enabled',
            'auto_tts',
            'emotion_sound_enabled',
            'cedar_toy_enabled',
            'post_turn_queue_enabled',
            'daily_continuity_enabled',
            'memory_fading_enabled',
            'memory_consolidation_enabled',
            'relationship_continuity_enabled',
            'personality_learning_enabled',
            'simulated_phone_enabled',
          ])
            key: '0',
        });
        final image = MessageAttachment(
          id: 'image',
          messageId: 'user',
          kind: 'image',
          originalPath: 'original.png',
          thumbnailPath: 'thumbnail.png',
          mimeType: 'image/png',
          byteSize: 3,
          width: 8,
          height: 8,
          source: 'gallery',
          createdAt: DateTime.now(),
        );
        final user = ChatMessage(
          id: 'user',
          role: 'user',
          content: '看看图片',
          createdAt: DateTime.now(),
          attachments: [image],
          expectsReply: false,
        );
        await db.insertMessageWithAttachments(user, [
          image,
        ], imageVisionRoute: ImageVisionRoute.qwen);
        await controller
            .retryImageVision(user)
            .timeout(const Duration(seconds: 20));
        expect(attempted, ['qwen.invalid', 'first.invalid']);
        expect(
          controller.visionFallbackNotice,
          contains('已改用 DS 识图'),
          reason: controller.error,
        );
        expect(controller.notice, contains('第三通道调用失败'));
        controller.dismissVisionFallbackNotice();
        expect(controller.visionFallbackNotice, isNull);
        expect(controller.notice, contains('第三通道调用失败'));
      } finally {
        controller.dispose();
        await db.closeForTesting();
        messenger.setMockMethodCallHandler(bridge, null);
        PathProviderPlatform.instance = paths;
        await directory.delete(recursive: true);
      }
    },
  );
  for (final scenario in ['first_base', 'second_key_missing', 'manual_first', 'active_manual_first', 'tool_entry', 'health_fallback', 'http_fallback', 'health_first', 'both_fallback']) {
    test('durable App generation preserves $scenario routing and committed model provenance', () async {
      final directory = await Directory.systemTemp.createTemp('third-chat-149-');
      final paths = PathProviderPlatform.instance; PathProviderPlatform.instance = _Paths(directory.path);
      const bridge = MethodChannel('ai_companion/system');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(bridge, (call) async => call.method == 'runtimeProcessEpoch' ? 'fixture-process' : null);
      FlutterSecureStorage.setMockInitialValues({});
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      final secure = SecureConfig.forTesting(const FlutterSecureStorage());
      await secure.writeApiKey('first-fixture'); await secure.writeEndpoint('http://first.invalid/chat');
      await secure.writeThirdChannel(const ThirdChannelConfig(enabled: true, modelName:'custom-route-fixture', baseUrl: 'http://gateway.invalid/v1', apiKey: 'third-fixture'));
      if (scenario == 'second_key_missing' || scenario.endsWith('_fallback')) await secure.writeChatProvider(ChatApiProvider.aiWangYouGemini);
      if (scenario.endsWith('_fallback')) {
        await secure.writeAiWangYouApiKey('second-fixture');
        await secure.writeAiWangYouEndpoint('http://second.invalid/v1/chat/completions');
        await secure.writeAiWangYouModel('fixture-second');
      }
      var posts = 0, secondPosts = 0;
      final gatewayRequests = <Map>[];
      final entered = Completer<void>(), release = Completer<http.Response>();
      final control = FinalReplyControl();
      final client = DeepSeekClient(secureConfig: secure,
        thirdClientFactory: () => ThirdChannelClient(clientFactory: () => MockClient((request) async {
          if (request.url.path == '/health') return http.Response('{"status":"ok"}', (scenario == 'health_fallback' || scenario == 'health_first' || scenario == 'both_fallback') ? 503 : 200);
          posts++; gatewayRequests.add(jsonDecode(request.body) as Map);
          if (scenario == 'http_fallback') return http.Response('private upstream detail', 503);
          if (scenario == 'active_manual_first') {
            if (!entered.isCompleted) entered.complete();
            return release.future;
          }
          return _stream('<emotion>正常</emotion>\n「我在听，继续聊。」', tools: scenario == 'tool_entry' && posts == 1);
        })), streamClientFactory: () => MockClient((request) async {
          if (request.url.host != 'first.invalid') {
            secondPosts++;
            if (scenario == 'both_fallback') return http.Response('private upstream detail', 503);
          }
          return _stream('<emotion>正常</emotion>\n「今天就慢慢聊。」');
        }), jsonClientFactory: () => MockClient((_) async => http.Response(jsonEncode({
          'choices': [{'message': {'content': '{}'}, 'finish_reason': 'stop'}]}), 200)));
      try {
        await db.setSettingsAtomically({'tts_enabled': '0', 'auto_tts': '0', 'emotion_sound_enabled': '0',
          'cedar_toy_enabled': '0', 'post_turn_queue_enabled': '0', 'daily_continuity_enabled': '0',
          'memory_fading_enabled': '0', 'memory_consolidation_enabled': '0', 'relationship_continuity_enabled': '0',
          'personality_learning_enabled': '0'});
        if (scenario == 'first_base') {
          final now = DateTime.now();
          await db.insertMessage(ChatMessage(id:'prior-u', role:'user',
            content:'画完了。', createdAt:now.subtract(const Duration(minutes:2))));
          await db.insertMessage(ChatMessage(id:'prior-a', role:'assistant',
            content:'「画的是哪种花？」', createdAt:now.subtract(const Duration(minutes:1))));
        }
        final job = await db.createGenerationTurn(user: ChatMessage(id: 'u', role: 'user', content: scenario == 'first_base' ? '两朵向日葵。' : '继续聊吧', createdAt: DateTime.now()),
          assistantMessageId: 'a', model: 'deepseek-v4-flash', reasoningEffort: 'high', thinking: false);
        if (scenario == 'manual_first') await db.selectDeepSeekForGeneration(job.id);
        await db.tryAcquireLocalLease('chat_turn_lease');
        final running = DurableGenerationRunner(db: db, client: client, secureConfig: secure).run(job, replyControl: control);
        if (scenario == 'active_manual_first') {
          await entered.future.timeout(const Duration(seconds: 15));
          expect(control.requestDeepSeek(), true);
        }
        final result = await running.timeout(const Duration(seconds: 30));
        expect(result.status, 'completed', reason: '${result.error}');
        if (scenario == 'first_base') {
          final sent = gatewayRequests.single['messages'] as List;
          final tail = sent.sublist(sent.length - 3);
          expect(tail.map((m) => m['role']), ['user', 'assistant', 'user']);
          expect(tail.map((m) => m['content']),
              ['画完了。', '「画的是哪种花？」', '两朵向日葵。']);
          expect(sent.where((m) => m['content'] == '两朵向日葵。'), hasLength(1));
          expect(sent.any((m) => m['role'] == 'system' &&
              m['content'].toString().contains('【本轮回答对象】')), isTrue);
        }
        final assistant = (await db.messageById('a'))!;
        expect(secondPosts, scenario == 'both_fallback' ? 2 : scenario.endsWith('_fallback') ? 1 : 0);
        if (scenario == 'health_first' || scenario == 'both_fallback') {
          expect(assistant.model, 'deepseek-v4-flash');
          expect(result.notice, contains('第三通道调用失败（健康检查 HTTP 503），本轮已改用第一通道（自定义接口 · deepseek-v4-flash）'));
          if (scenario == 'both_fallback') expect(result.notice, contains('第二通道调用失败'));
          expect(assistant.content, isNot(contains('第三通道调用失败')));
        } else if (scenario.endsWith('_fallback')) {
          expect(assistant.model, 'fixture-second'); expect(assistant.content, contains('慢慢聊'));
          final route = jsonDecode((await db.getSetting('generation_final_route_v1'))!) as Map;
          final request = jsonDecode((await db.getSetting('generation_request_state_v1'))!) as Map;
          final code = scenario == 'health_fallback' ? 'health_http_503' : 'http_503';
          expect(route['reason'], 'second_channel'); expect(route['thirdAttempted'], true);
          expect(result.notice, contains('第三通道调用失败'));
          expect(result.notice, contains('本轮已改用第二通道'));
          expect(result.notice, isNot(contains('private upstream detail')));
          expect(assistant.content, isNot(contains('第三通道调用失败')));
          expect(route['thirdFailureCode'], code); expect(request['thirdFailureCode'], code);
          expect(request['provider'], 'aiWangYouGemini'); expect(request['phase'], 'committed');
          final raw = await db.getSetting('third_channel_diagnostics_v1');
          expect(raw, isNotNull); expect(raw, contains(code)); expect(raw, isNot(contains('private upstream detail')));
        } else if (scenario == 'manual_first' || scenario == 'active_manual_first') {
          expect(result.notice ?? '', isNot(contains('第三通道调用失败')));
          expect(posts, scenario == 'manual_first' ? 0 : 1);
          expect(assistant.content, contains('慢慢聊')); expect(assistant.model, 'deepseek-v4-flash');
        } else {
          expect(result.notice ?? '', isNot(contains('第三通道调用失败')));
          expect(posts, greaterThanOrEqualTo(1)); expect(assistant.content, contains('我在听'));
          expect(assistant.model, 'custom-route-fixture');
          expect(jsonDecode((await db.getSetting('generation_final_route_v1'))!)['reason'], 'third_channel');
          final requestState=jsonDecode((await db.getSetting('generation_request_state_v1'))!) as Map;
          expect(requestState['provider'],'third_channel');
          expect(requestState['thirdAttempted'],true);
          if (scenario == 'tool_entry') {
            expect(posts, greaterThanOrEqualTo(2));
            expect((gatewayRequests[1]['messages'] as List).any((m) => m['role'] == 'tool' && m['tool_call_id'] == 'gateway-entry'), true);
          }
        }
      } finally {
        if (!release.isCompleted) release.complete(_stream('late discarded fixture'));
        client.close(); await db.releaseLocalLease('chat_turn_lease'); await db.closeForTesting();
        messenger.setMockMethodCallHandler(bridge, null); PathProviderPlatform.instance = paths;
        await directory.delete(recursive: true);
      }
    });
  }
}
