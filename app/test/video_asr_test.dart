import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/ai/m_plan_quota.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/features/video/video_asr.dart';
import 'package:ai_companion_localfirst/features/video/video_reader.dart' show WifiVideoClient;
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _plan = FirstChannelPlan(enabled: true, apiKey: 'test-plan-key');
const _asr = 'https://api.minimax.cn/v1/speech_to_text';
const _official = 'https://api.deepseek.com/v1/tools/asr';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final secure = SecureConfig.forTesting(const FlutterSecureStorage());
  final wav = Uint8List(32044);
  final requests = <http.Request>[];
  final trace = <Map<String, Object?>>[];
  late VideoAsr asr;
  late Future<http.Response> Function(http.Request request) respond;
  http.Response transcript(String text, {bool plan = true}) =>
      http.Response.bytes(utf8.encode(jsonEncode({
        'text': text, if (plan) 'duration': 1.125 else 'duration_ms': 775,
      })), 200);
  setUp(() async {
    requests.clear();
    trace.clear();
    FirstChannelTrace.writer = (row) async { trace.add(row); };
    FlutterSecureStorage.setMockInitialValues({
      'deepseek_api_key': 'test-base-key',
      'deepseek_chat_endpoint': 'https://api.deepseek.com/chat/completions',
    });
    await _plan.save(secure);
    asr = VideoAsr(
      secure: secure, current: () async => true,
      clientFactory: () => MockClient((request) async {
        requests.add(request);
        return respond(request);
      }),
    );
  });
  tearDown(() {
    asr.close();
    FirstChannelTrace.writer = null;
    MPlanQuota.invalidate(_plan.apiKey);
  });

  test('a withdrawn device gate stops the actual Android handoff after encoding', () async {
    final client=WifiVideoClient('gate',current:()async=>false);
    addTearDown(client.close);
    final messenger=TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var sent=0;
    messenger.setMockMethodCallHandler(WifiVideoClient.channel,(_)async{sent++;return null;});
    addTearDown(()=>messenger.setMockMethodCallHandler(WifiVideoClient.channel,null));
    final upload=http.MultipartRequest('POST',VideoAsr.planUri)
      ..files.add(http.MultipartFile.fromBytes('file',wav,filename:'clip.wav'));
    await expectLater(client.send(upload),throwsA(isA<GenerationSuspendedByRuntimeGateException>()));
    expect(sent,0);
  });

  for(final code in [404,503]){
    test('device lost during subscription response prevents retry and paid fallback: $code',()async{
      var allowed=true;
      final bridge=VideoAsr(secure:secure,current:()async=>allowed,
          clientFactory:()=>MockClient((request)async{
            requests.add(request);
            allowed=false;
            return http.Response('stopped',code);
          }));
      addTearDown(bridge.close);
      await expectLater(bridge.transcribe(wav),throwsA(isA<GenerationSuspendedByRuntimeGateException>()));
      expect(requests.map((r)=>r.url.toString()),[_asr]);
      await expectLater(bridge.transcribe(wav),throwsA(isA<GenerationSuspendedByRuntimeGateException>()));
      expect(requests,hasLength(1));
    });
  }

  test('native MiniMax multipart, seconds to ms, private receipt', () async {
    respond = (_) async => transcript(' 转写结果 ');
    expect(await asr.transcribe(wav), (text: '转写结果', durationMs: 1125));
    final request = requests.single;
    expect(request.url.toString(), _asr);
    expect(request.headers['Authorization'], 'Bearer test-plan-key');
    final form = latin1.decode(request.bodyBytes);
    expect(form, contains('name="file"; filename="clip.wav"'));
    expect(form, contains('asr-1.0'));
    expect(form, contains('response_format'));
    expect(trace.single['lane'], 'video_asr');
    expect(trace.single['provider'], 'm_plan');
    expect(trace.single['outcome'], 'ok');
    expect(jsonEncode(trace), isNot(contains('test-plan-key')));
    expect(jsonEncode(trace), isNot(contains('转写结果')));
  });

  test('a valid silent clip never triggers another paid transcription', () async {
    respond = (_) async => http.Response('{"text":" "}', 200);
    expect(await asr.transcribe(wav), (text: '', durationMs: 1000));
    expect(requests, hasLength(1));
  });

  for (final failure in [
    http.Response('not found', 404),
    http.Response('method not allowed', 405),
    http.Response('gone', 410),
    http.Response('locked', 403),
    http.Response('limited', 429),
    http.Response('{"base_resp":{"status_code":2061},"text":"ignore"}', 200),
    http.Response('{"unexpected":true}', 200),
    http.Response('invalid', 200),
  ]) {
    test('ASR-only refusal ${failure.statusCode} ${failure.body} never cools vision', () async {
      respond = (request) async => request.url.toString() == _asr
          ? failure : transcript('基础转写', plan: false);
      for (var i = 0; i < 2; i++) {
        expect(await asr.transcribe(wav), (text: '基础转写', durationMs: 775));
      }
      expect(requests.map((r) => r.url.toString()), [_asr, _official, _official]);
      expect(requests.map((r) => r.headers['authorization']),
          ['Bearer test-plan-key', 'Bearer test-base-key', 'Bearer test-base-key']);
      expect(latin1.decode(requests[1].bodyBytes), isNot(contains('asr-1.0')));
      expect(await FirstChannelSession.backoff(secure, _plan, 'first'), isNull);
      expect(await FirstChannelSession.backoff(secure, _plan, 'account'), isNull);
      expect(trace.length, requests.length);
      expect(trace[2]['provider'], 'official');
      expect(trace[0]['request_id'], trace[1]['request_id']);
      expect(trace[1]['reason'], 'fallback');
    });
  }

  test('confirmed account depletion is shared and skips the next attempt', () async {
    respond = (r) async => r.url.toString() == _asr
        ? http.Response('{"base_resp":{"status_code":2067}}', 200)
        : transcript('基础', plan: false);
    await asr.transcribe(wav);
    await asr.transcribe(wav);
    expect(requests.map((r) => r.url.toString()), [_asr, _official, _official]);
    expect(await FirstChannelSession.backoff(secure, _plan, 'account', quotaOnly: true), isNotNull);
  });

  test('credits disabled with a fresh empty weekly pool skips subscription', () async {
    await const FirstChannelPlan(enabled: true, apiKey: 'test-plan-key', allowCredits: false).save(secure);
    await MPlanQuota.read(_plan.apiKey, clientFactory: () => MockClient(
        (_) async => http.Response('{"model_remains":[{"model_name":"general","current_weekly_status":2}]}', 200)));
    expect(MPlanQuota.cached(_plan.apiKey)?.exhausted, isTrue);
    respond = (_) async => transcript('基础', plan: false);
    await asr.transcribe(wav);
    expect(requests.single.url.toString(), _official);
    expect(trace.single['reason'], 'quota');
  });

  test('disabled plan retains custom first host and drops unrelated query', () async {
    await const FirstChannelPlan().save(secure);
    await secure.saveFirstProfile('local-key', 'https://first.invalid/x/chat/completions?q=secret');
    respond = (_) async => transcript('基础', plan: false);
    await asr.transcribe(wav);
    expect(requests.single.url.toString(), 'https://first.invalid/x/tools/asr');
    expect(requests.single.headers['authorization'], 'Bearer local-key');
  });

  test('a clip succeeding on plan does not pin the next clip', () async {
    respond = (_) async => transcript('一');
    await asr.transcribe(wav);
    respond = (r) async => r.url.toString() == _asr
        ? http.Response('unsupported', 404) : transcript('二', plan: false);
    expect((await asr.transcribe(wav)).text, '二');
    expect(requests.map((r) => r.url.toString()), [_asr, _asr, _official]);
  });

  for (final denial in [403, 404]) {
    test('R16 same task stops both uploads and WAV decoding after HTTP $denial', () async {
      respond = (r) async => http.Response('denied', r.url.toString() == _asr ? 404 : denial);
      for (var i = 0; i < 6; i++) {
        final clip = Uint8List(32044)..last = i;
        await expectLater(asr.transcribe(clip), throwsStateError);
      }
      await expectLater(asr.checkBeforeDecode(), throwsStateError);
      expect(requests.map((r) => r.url.toString()), [_asr, _official]);
      expect(asr.uploads, 2);
      expect(trace, hasLength(2));
      expect(await FirstChannelSession.backoff(secure, _plan, 'first'), isNull);
      expect(await FirstChannelSession.backoff(secure, _plan, 'account'), isNull);
      await secure.saveFirstProfile('another-base-key', 'https://api.deepseek.com/chat/completions');
      respond = (_) async => transcript('新配置', plan: false);
      await asr.checkBeforeDecode();
      expect((await asr.transcribe(wav)).text, '新配置');
      expect(requests.last.headers['authorization'], 'Bearer another-base-key');
    });
  }

  test('R16 denied endpoint is scoped to one video across reader replacement', () async {
    await const FirstChannelPlan().save(secure);
    final limits = VideoAsrLimits();
    VideoAsr open() => VideoAsr(
      secure: secure, current: () async => true, limits: limits,
      clientFactory: () => MockClient((request) async {
        requests.add(request);
        return requests.length == 1 ? http.Response('no access', 403)
            : transcript('新视频', plan: false);
      }),
    );
    final first = open();
    await expectLater(first.transcribe(wav), throwsStateError);
    first.close();
    final resumed = open();
    addTearDown(resumed.close);
    await expectLater(resumed.checkBeforeDecode(), throwsStateError);
    await expectLater(resumed.transcribe(wav), throwsStateError);
    expect(requests, hasLength(1));
    limits.clear();
    expect((await resumed.transcribe(wav)).text, '新视频');
    expect(requests, hasLength(2));
  });

  for (final denial in ['{"status":403}', '{"code":"permission_denied"}',
        '{"base_resp":{"status_code":429}}']) {
    test('R16 an embedded ASR refusal stops later uploads: $denial', () async {
      await const FirstChannelPlan().save(secure);
      respond = (_) async => http.Response(denial, 200);
      await expectLater(asr.transcribe(wav), throwsStateError);
      await expectLater(asr.transcribe(wav), throwsStateError);
      expect(requests, hasLength(1));
    });
  }

  test('R16 structured permission denial blocks only the rejected ASR address', () async {
    await const FirstChannelPlan().save(secure);
    respond = (_) async => http.Response('{"error":{"type":"permission_denied"}}', 200);
    await expectLater(asr.transcribe(wav), throwsStateError);
    await expectLater(asr.checkBeforeDecode(), throwsStateError);
    await secure.saveFirstProfile('test-base-key', 'https://another.invalid/chat/completions');
    respond = (_) async => transcript('另一个接口', plan: false);
    await asr.checkBeforeDecode();
    expect((await asr.transcribe(wav)).text, '另一个接口');
    expect(requests.last.url.host, 'another.invalid');
  });

  test('R16 ASR retry-after limits uploads without pinning a damaged clip', () async {
    await const FirstChannelPlan().save(secure);
    var now = DateTime.utc(2026, 12, 22);
    final bridge = VideoAsr(
      secure: secure, current: () async => true,
      limits: VideoAsrLimits(clock: () => now),
      clientFactory: () => MockClient((request) async {
        requests.add(request);
        return switch (requests.length) {
          1 => http.Response('limited', 429, headers: {'retry-after': '7'}),
          2 => http.Response('bad clip', 422),
          3 => http.Response('temporarily unavailable', 503),
          _ => transcript('下一段', plan: false),
        };
      }),
    );
    addTearDown(bridge.close);
    await expectLater(bridge.transcribe(wav), throwsStateError);
    now = now.add(const Duration(seconds: 6));
    await expectLater(bridge.checkBeforeDecode(), throwsStateError);
    await expectLater(bridge.transcribe(wav), throwsStateError);
    expect(requests, hasLength(1));
    now = now.add(const Duration(seconds: 1));
    for (var i = 0; i < 2; i++) {
      await bridge.checkBeforeDecode();
      await expectLater(bridge.transcribe(wav), throwsStateError);
    }
    expect((await bridge.transcribe(wav)).text, '下一段');
    expect(requests, hasLength(4));
  });

  test('retry one cut-off subscription envelope before fallback', () async {
    respond = (_) async => requests.length == 1
        ? http.Response('{"text":', 200) : transcript('恢复');
    expect((await asr.transcribe(wav)).text, '恢复');
    expect(requests.map((r) => r.url.toString()), [_asr, _asr]);
    expect(trace.map((r) => r['reason']), ['initial', 'retry']);
  });

  for (final change in ['base', 'plan', 'close']) {
    test('no fallback after $change changes during upload', () async {
      respond = (_) async {
        if (change == 'base') {
          await secure.saveFirstProfile('new-base', 'https://new.invalid/chat/completions');
        } else if (change == 'plan') {
          await const FirstChannelPlan().save(secure);
        } else {
          asr.close();
        }
        return http.Response('not supported', 404);
      };
      await expectLater(asr.transcribe(wav),
          throwsA(isA<GenerationSuspendedByRuntimeGateException>()));
      expect(requests, hasLength(1));
    });
  }

  for (final code in ['network', 'vision_io']) {
    test('Android $code only retries an active connection failure', () async {
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final urls = <String>[];
      messenger.setMockMethodCallHandler(WifiVideoClient.channel, (call) async {
        final args = call.arguments as Map;
        urls.add(args['url'] as String);
        expect(args['subscriptionVision'], isTrue);
        if (urls.length == 1) throw PlatformException(code: code);
        return {'status': 200, 'location': '', 'body': transcript('恢复').bodyBytes};
      });
      addTearDown(() => messenger.setMockMethodCallHandler(WifiVideoClient.channel, null));
      final bridge = VideoAsr(secure: secure, current: () async => true,
          clientFactory: () => WifiVideoClient('asr-test'));
      addTearDown(bridge.close);
      if (code == 'network') {
        await expectLater(bridge.transcribe(wav),
            throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'network')));
        expect(urls, [_asr]);
      } else {
        expect((await bridge.transcribe(wav)).text, '恢复');
        expect(urls, [_asr, _asr]);
      }
    });
  }

  test('closing an active Android upload aborts its ticket without replay', () async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final started = Completer<String>();
    final stopped = Completer<String>();
    final methods = <String>[];
    messenger.setMockMethodCallHandler(WifiVideoClient.channel, (call) async {
      final key = (call.arguments as Map)['key'] as String;
      methods.add(call.method);
      if (call.method == 'abortRequest') {
        stopped.complete(key);
        return null;
      }
      started.complete(key);
      await stopped.future;
      throw PlatformException(code: 'video');
    });
    addTearDown(() => messenger.setMockMethodCallHandler(WifiVideoClient.channel, null));
    final bridge = VideoAsr(secure: secure, current: () async => true,
        clientFactory: () => WifiVideoClient('asr-test'));
    final pending = expectLater(bridge.transcribe(wav),
        throwsA(isA<GenerationSuspendedByRuntimeGateException>()));
    final ticket = await started.future;
    bridge.close();
    expect(await stopped.future, ticket);
    await pending;
    expect(methods, ['request', 'abortRequest']);
  });
}
