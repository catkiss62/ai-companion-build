import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/ai/qwen_vision_client.dart';
import 'package:ai_companion_localfirst/core/ai/routed_vision_client.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_config.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/diagnostics/daily_spend.dart';
import 'package:ai_companion_localfirst/core/diagnostics/model_usage_telemetry.dart';
import 'package:ai_companion_localfirst/core/diagnostics/provider_health.dart';
import 'package:ai_companion_localfirst/core/models/message_attachment.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_vision.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _plan = FirstChannelPlan(
  enabled: true, apiKey: 'subscription-secret',
  model: 'Alias-Visual-Future', workModel: 'separate-creation-model',
);
const _first = 'https://api.deepseek.com/chat/completions';
const _qwen = 'https://qwen.example/v1/chat/completions';

http.Response _result() => http.Response.bytes(utf8.encode(jsonEncode({
  // Some compatible endpoints do not echo the model ID.
  'choices': [
    {
      'finish_reason': 'stop',
      'message': {'content': jsonEncode({'summary': '独立观察', 'album': {'save': true}})},
    },
  ],
  'usage': {'prompt_tokens': 30, 'completion_tokens': 5,
    'prompt_cache_hit_tokens': 10, 'prompt_cache_miss_tokens': 20},
})), 200, headers: {'content-type': 'application/json; charset=utf-8'});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final secure = SecureConfig.forTesting(const FlutterSecureStorage());
  late AppDatabase db;
  final sent = <http.Request>[];
  final pixels = Uint8List.fromList([137, 80, 78, 71]);
  setUp(() async {
    sent.clear();
    FlutterSecureStorage.setMockInitialValues({
      'deepseek_api_key': 'official-secret', 'deepseek_chat_endpoint': _first,
      'qwen_vision_api_key': 'qwen-secret', 'qwen_vision_endpoint': _qwen,
      'qwen_vision_model': 'Qwen-Visual',
    });
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    await db.setSettingsAtomically({
      'deepseek_model': 'deepseek-flash',
      RoutedVisionClient.qwenEnabledKey: '1',
    });
    await _plan.save(secure);
    await secure.writeThirdChannel(const ThirdChannelConfig(
      enabled: true, baseUrl: 'https://third.example', apiKey: 'third-secret',
    ));
  });
  tearDown(() async => db.closeForTesting());

  Future<QwenVisionObservation> observe({
    ImageVisionRoute? route, bool qq = false,
    Future<http.Response> Function(http.Request)? handler,
    FirstVisionReceipt? onReceipt,
  }) async {
    final vision = RoutedVisionClient(
      db: db, secure: secure, route: route, qq: qq,
      onFirstReceipt: onReceipt,
      clientFactory: () => MockClient((request) async {
        sent.add(request);
        final keyByHost = {
          Uri.parse(_first).host: 'official-secret',
          Uri.parse(_qwen).host: 'qwen-secret',
          Uri.parse(FirstChannelPlan.endpoint).host: 'subscription-secret',
        };
        expect(request.headers['authorization'], 'Bearer ${keyByHost[request.url.host]}');
        if (handler != null) return await handler(request);
        return _result();
      }),
    );
    try {
      return await vision.observeBytes(
        apiKey: '', endpoint: _qwen, model: 'Qwen-Visual', imageBytes: pixels,
      );
    } finally { vision.close(); }
  }

  Future<List<Map<String, Object?>>> spend() async =>
      (await db.database).query('settings', where: 'key GLOB ?',
        whereArgs: ['${DailySpend.prefix}*']);

  test('Qwen stays first for app auto, QQ always starts in the first channel', () async {
    expect((await observe()).provider, 'qwen_vision');
    expect((await observe(qq: true)).provider, 'minimax_plan');
    expect(sent.map((r) => r.url.toString()), [_qwen, FirstChannelPlan.endpoint]);
    expect(await spend(), isEmpty);
    final planDay = await ModelUsageTelemetry.planDaily(db);
    expect(planDay['total'], {
      'attempts': 1, 'reported': 1, 'inputTokens': 30, 'outputTokens': 5,
    });
    expect((planDay['byCategory'] as Map).keys, ['qq']);
  });

  test('explicit first uses plan model, preserves pixels and never books official cost', () async {
    var receipts = 0;
    final result = await observe(route: ImageVisionRoute.first,
      onReceipt: ({required at, required model, required endpoint, required usage}) async {
        receipts++;
      });
    expect(receipts, 0);
    expect(result.provider, 'minimax_plan');
    expect(ProviderHealth.providers, contains(result.provider));
    expect(result.model, _plan.model);
    expect(result.inputContentSha256, sha256.convert(pixels).toString());
    final request = sent.single;
    expect(request.url.toString(), FirstChannelPlan.endpoint);
    final body = jsonDecode(utf8.decode(request.bodyBytes)) as Map;
    expect(body['model'], _plan.model);
    expect(body['max_completion_tokens'], 4096);
    expect(body.containsKey('max_tokens'), isFalse);
    expect(body.containsKey('response_format'), isFalse);
    expect(body['thinking'], {'type': 'disabled'});
    expect(jsonEncode(body['messages']), contains('data:image/png;base64,${base64Encode(pixels)}'));
    expect(await spend(), isEmpty);
  });


  test('review early end of a vision response',() async {
    await observe(qq:true,handler:(request) async => sent.length==1
        ? http.Response('{"choices":[',200) : _result());
    expect(sent.map((r)=>r.url.toString()), [FirstChannelPlan.endpoint,FirstChannelPlan.endpoint]);
  });

  for (final failure in ['quota', 'invalid', 'transient']) {
    test('Qwen then $failure on plan falls back with original model and body exactly once', () async {
      final result = await observe(route: ImageVisionRoute.qwen, handler: (r) async {
        if (r.url.toString() == _qwen) return http.Response('', 503);
        if (r.url.toString() == FirstChannelPlan.endpoint) {
          if (failure == 'quota') return http.Response('{"base_resp":{"status_code":2056}}', 200);
          if (failure == 'invalid') return http.Response('{"choices":[]}', 200);
          return http.Response('', 503);
        }
        return _result();
      });
      expect(sent.map((r) => r.url.toString()), [
        _qwen, FirstChannelPlan.endpoint,
        if (failure == 'transient') FirstChannelPlan.endpoint,
        _first,
      ]);
      final original = jsonDecode(utf8.decode(sent.first.bodyBytes)) as Map;
      final last = jsonDecode(utf8.decode(sent.last.bodyBytes)) as Map;
      expect(last['messages'], original['messages']);
      expect(last['model'], 'deepseek-flash');
      expect(last['max_tokens'], 4096);
      expect(last['response_format'], {'type':'json_object'});
      expect(last.containsKey('max_completion_tokens'), isFalse);
      expect(result.model, 'deepseek-flash');
      expect(result.provider, 'deepseek');
      final ledger = await spend();
      expect(ledger, hasLength(1));
      final usage = (await ModelUsageTelemetry.planDaily(db))['total'] as Map;
      expect(usage['attempts'], failure == 'transient' ? 2 : 1);
      expect(usage['reported'], 0);
      expect(jsonEncode(ledger), isNot(contains('secret')));
      expect(jsonEncode(ledger), isNot(contains('独立观察')));
    });
  }

  test('restore during plan failure cancels official fallback and receipts', () async {
    final answer = observe(route: ImageVisionRoute.first, handler: (_) async {
      await db.setSetting('runtime_state_epoch_v1', 'restored');
      return http.Response('', 503);
    });
    await expectLater(answer, throwsA(isA<GenerationSuspendedByRuntimeGateException>()));
    expect(sent.single.url.toString(), FirstChannelPlan.endpoint);
    expect(await spend(), isEmpty);
  });

  test('disabling a subscription keeps the official route and its dedicated receipt', () async {
    await const FirstChannelPlan().save(secure);
    final receipts = <String>[];
    final result = await observe(route: ImageVisionRoute.first,
      onReceipt: ({required at, required model, required endpoint, required usage}) async {
        receipts.add('$endpoint|$model');
      });
    expect(sent.single.url.toString(), _first);
    expect(receipts, ['$_first|deepseek-flash']);
    expect(result.provider, 'deepseek');
    expect(await spend(), isEmpty);
  });

  test('QQ photo cache follows vision profile rather than unrelated third channel', () async {
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    final directory = await Directory.systemTemp.createTemp('qq-vision-plan-');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(paths, (call) async => directory.path);
    final png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAACAAAAAYCAIAAAAUMWhjAAAAJElEQVR4nGP8z0BbwERj80ctGLVg1IJRC0YtGLVg1IJRC6gEAPHIAS8Wxt4fAAAAAElFTkSuQmCC');
    final vision = QqVision(secure, usageDb:db, downloader:MockClient((_) async => http.Response.bytes(png, 200)));
    addTearDown(() async {
      vision.close();
      messenger.setMockMethodCallHandler(paths, null);
      if (await directory.exists()) await directory.delete(recursive: true);
    });
    Future<String> hash() async => (await vision.observe(
      'https://fixture.invalid/image.png', firstModel: DeepSeekModelProfile.flash,
      firstChannel: true, fallback: false, current: () async => true,
      cached: (_) async => '已识别',
    )).fingerprint;
    final enabled = await hash();
    await secure.writeThirdChannel(const ThirdChannelConfig());
    expect(await hash(), enabled);
    await const FirstChannelPlan().save(secure);
    expect(await hash(), isNot(enabled));
  });
}
