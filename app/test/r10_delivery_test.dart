import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/app_delivery_writer.dart';
import 'package:ai_companion_localfirst/core/ai/chat_api_provider.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/final_reply_failure_policy.dart';
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_client.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_config.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/diagnostics/third_channel_diagnostics.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'third_channel_v042149_test.dart' as fixture show complete, frame;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  for (final scenario in ['normal', '503', 'wait', 'broken', 'both', 'length', 'first_only']) {
    test('R10 delivery attributes the actual response and advances once: $scenario', () async {
      FlutterSecureStorage.setMockInitialValues({});
      addTearDown(() => FlutterSecureStorage.setMockInitialValues({}));
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      final secure = SecureConfig.instance;
      await secure.saveFirstProfile('first-key', 'https://first.invalid/v1/chat/completions');
      await secure.writeChatProvider(scenario == 'first_only'
          ? ChatApiProvider.deepSeek : ChatApiProvider.aiWangYouGemini);
      await secure.writeAiWangYouApiKey('second-key');
      await secure.writeAiWangYouEndpoint('https://second.invalid/v1/chat/completions');
      await secure.writeAiWangYouModel('second-selected');
      await secure.writeThirdChannel(const ThirdChannelConfig(enabled: true, modelName: 'third-selected',
          baseUrl: 'https://third.invalid/v1', apiKey: 'third-key'));

      final calls = <String>[];
      final failures = <String>[];
      Future<http.Response> answer(http.Request request) async {
        if (request.url.path == '/health') return http.Response('{"status":"ok"}', 200);
        final author = request.url.host.split('.').first;
        calls.add(author);
        if (author == 'third' && scenario == '503') return http.Response('{}', 503);
        final text = author == 'third' ? switch (scenario) {
          'normal' => '第三通道正常',
          'broken' || 'length' => '「没有结束',
          _ => 'WAIT',
        } : author == 'second' ? (scenario == 'both' ? 'WAIT' : '第二通道正常') : '第一通道正常';
        final body = author == 'third' && scenario == 'length'
            ? fixture.frame({'content': text}, finish: 'length', accounting: true) + 'data: [DONE]\n\n'
            : fixture.complete(text);
        return http.Response.bytes(utf8.encode(body), 200,
            headers: {'content-type': 'text/event-stream; charset=utf-8'});
      }
      final client = DeepSeekClient(secureConfig: secure,
          thirdClientFactory: () => ThirdChannelClient(clientFactory: () => MockClient(answer)),
          streamClientFactory: () => MockClient(answer));
      addTearDown(client.close);
      final result = writeAppDelivery(db: db, client: client, model: DeepSeekModelProfile.flash,
          messages: const [{'role': 'user', 'content': '作品完成'}], current: () async => true,
          lane: 'creative_completion', executionId: 'delivery-fixture',
          onSecondaryFailure: (reason) async { failures.add(reason); });
      if (scenario == 'length') {
        await expectLater(result, throwsA(isA<GenerationStreamIncompleteException>()));
        expect(calls, ['third']);
      } else {
        final accepted = await result;
        final first = scenario == 'both' || scenario == 'first_only';
        expect(calls, [
          'third', if (scenario != 'normal' && scenario != 'first_only') 'second', if (first) 'first',
        ]);
        expect(accepted.model, first ? DeepSeekModelProfile.flash.apiName
            : scenario == 'normal' ? 'third-selected' : 'second-selected');
        expect(accepted.text, first ? '第一通道正常' : scenario == 'normal' ? '第三通道正常' : '第二通道正常');
      }
      expect(failures, scenario == 'both' ? ['没有返回正文'] : isEmpty);
      // The diagnostics sink is intentionally asynchronous.
      Future<String> readEvents() async => await db.getSetting(ThirdChannelDiagnostics.settingKey) ?? '';
      var raw = await readEvents();
      for (var i = 0; raw.isEmpty && i < 50; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        raw = await readEvents();
      }
      final events = ThirdChannelDiagnostics.decode(raw);
      expect(events, hasLength(1));
      expect(events.single['outcome'], scenario == 'normal' ? 'success' : scenario == 'length' ? 'incomplete' : 'failed');
      if (scenario == 'broken') expect(events.single['code'], 'structured_incomplete');
      if (scenario == 'wait' || scenario == 'both' || scenario == 'first_only') {
        expect(events.single['code'], 'empty');
      }
    });
  }
}
