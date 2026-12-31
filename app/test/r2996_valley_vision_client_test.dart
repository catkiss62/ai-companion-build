import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/routed_vision_client.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/diagnostics/daily_spend.dart';
import 'package:ai_companion_localfirst/core/diagnostics/model_usage_telemetry.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/core/valley/valley_vision_client.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _png = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';
const _plan = FirstChannelPlan(enabled: true, apiKey: 'plan-only', model: 'Test-Image-Model');
const _answer = '可见木屋，无法确认谁在里面。';
const _question = '房子是什么样子？';
const _evidence = '山谷保存点的风景图';
const _id = 'private-turn-id';

class _Wire extends http.BaseClient {
  _Wire(this.reply);
  final Future<http.Response> Function(http.Request) reply;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final response = await reply(request as http.Request);
    return http.StreamedResponse(Stream.value(response.bodyBytes), response.statusCode,
        headers: response.headers, request: request);
  }
}

http.Response _reply({String? content, String finish = 'stop'}) =>
    http.Response.bytes(utf8.encode(jsonEncode({
      'choices':[{'finish_reason':finish, 'message':{'content':content ??
          jsonEncode({'summary':_answer, 'hidden':'not-an-observation', 'album':{'save':true}})}}],
      'usage':{'prompt_tokens':101, 'prompt_cache_hit_tokens':11, 'prompt_cache_miss_tokens':90,
          'completion_tokens':24},
    })), 200);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late SecureConfig secure;
  late ValleyVisionClient client;
  late Future<http.Response> Function() reply;
  final sent = <http.Request>[];
  final traces = <Map<String,Object?>>[];
  var authorized = true;
  final oldWriter = FirstChannelTrace.writer;
  setUp(() async {
    sent.clear();
    traces.clear();
    FirstChannelTrace.writer = (row) async { traces.add(row); };
    FlutterSecureStorage.setMockInitialValues({
      'deepseek_api_key':'official-only', 'deepseek_chat_endpoint':DeepSeekClient.defaultEndpoint,
      'qwen_vision_api_key':'ordinary-vision', 'qwen_vision_endpoint':'https://other.example/v1/chat/completions',
    });
    secure = SecureConfig.forTesting(const FlutterSecureStorage());
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    await db.setSetting(RoutedVisionClient.qwenEnabledKey, '1');
    authorized = true;
    reply = () async => _reply();
    client = ValleyVisionClient(db, secure:secure, clientFactory:() => _Wire((request) async {
      sent.add(request);
      return reply();
    }));
  });
  tearDown(() async {
    FirstChannelTrace.writer = oldWriter;
    FlutterSecureStorage.setMockInitialValues({});
    await db.closeForTesting();
  });

  Future<String?> read({Uint8List? png, Future<bool> Function()? check, String id = _id}) =>
      client.describe(png:png ?? base64Decode(_png), question:_question, evidence:_evidence,
          requestId:id, current:check ?? () async => authorized);

  test('only the first channel gets pixels and a scoped question; diagnostics do not', () async {
    expect(await read(), _answer);
    final post = sent.single;
    expect(post.url.toString(), DeepSeekClient.defaultEndpoint);
    expect(post.followRedirects, isFalse);
    expect(post.headers['Authorization'], 'Bearer official-only');
    final body = utf8.decode(post.bodyBytes);
    for (final field in [_png, _evidence, _question]) {
      expect(body, contains(field));
    }
    for (final field in [_id, 'ordinary-vision', 'official-only', 'tools']) {
      expect(body, isNot(contains(field)));
    }
    expect(traces.single['lane'], ValleyVisionClient.lane);
    expect(traces.single['outcome'], 'ok');
    expect(traces.single['input_tokens'], 101);
    final official = await DailySpend.diagnostics(db);
    final total = official['total'] as Map;
    expect(total['attempts'], 1);
    expect(total['unpriced'], 0);
    expect(total['completionTokens'], 24);
    final wire = jsonEncode([official, traces]);
    for (final secret in [_answer, _evidence, _question, _png, _id, 'official-only', 'not-an-observation']) {
      expect(wire, isNot(contains(secret)));
    }
  });

  test('a subscription can see without an official key; ordinary image switch is independent', () async {
    await secure.writeApiKey('');
    await _plan.save(secure);
    await db.setSetting(RoutedVisionClient.qwenEnabledKey, '0');
    expect(await read(), _answer);
    expect(sent.single.url.toString(), FirstChannelPlan.endpoint);
    expect(sent.single.followRedirects, isFalse);
    expect(sent.single.headers['Authorization'], 'Bearer plan-only');
    final body = jsonDecode(utf8.decode(sent.single.bodyBytes)) as Map;
    expect(body['model'], _plan.model);
    expect(body.containsKey('response_format'), isFalse);
    expect(body.containsKey('max_completion_tokens'), isTrue);
    final plan = await ModelUsageTelemetry.planDaily(db);
    expect((plan['total'] as Map)['attempts'], 1);
    expect((plan['total'] as Map)['reported'], 1);
    expect(((await DailySpend.diagnostics(db))['total'] as Map)['attempts'], 0);
  });

  test('no paid work for stale authorization, invalid bounds or a relay profile', () async {
    expect(await read(check: () async => false), isNull);
    expect(await read(check: () async => throw StateError('private context')), isNull);
    expect(await read(png: Uint8List(716801)), isNull);
    final pixels = base64Decode(_png);
    ByteData.sublistView(pixels).setUint32(16, 1537);
    expect(await read(png:pixels), isNull);
    await secure.saveFirstProfile('proxy-only', 'https://proxy.example/v1/chat/completions');
    expect(await read(), isNull);
    expect(sent, isEmpty);
    expect(traces, isEmpty);
  });

  test('one verified quota denial permits the configured official POST only', () async {
    await _plan.save(secure);
    reply = () async => sent.length == 1 ? http.Response('{"error":{"code":2053}}',429) : _reply();
    expect(await read(), _answer);
    expect(sent.map((r) => r.url.toString()), [FirstChannelPlan.endpoint, DeepSeekClient.defaultEndpoint]);
    expect(sent.map((r) => r.headers['Authorization']), ['Bearer plan-only', 'Bearer official-only']);
    expect(traces.map((r) => r['attempt']), [1, 2]);
    expect(traces.map((r) => r['request_id']).toSet(), hasLength(1));
    expect(traces.last['reason'], 'quota');
    expect(((await ModelUsageTelemetry.planDaily(db))['total'] as Map)['attempts'], 1);
    expect(((await DailySpend.diagnostics(db))['total'] as Map)['attempts'], 1);
  });

  for (final fault in ['timeout', 'unsupported', 'quota-text', 'bad-json', 'length',
      'relay', 'revoked', 'model', 'profile', 'plan']) {
    test('private image is never resent after $fault', () async {
      await _plan.save(secure);
      reply = () async {
        if (fault == 'timeout') throw TimeoutException('fixture');
        if (fault == 'unsupported') return http.Response('{"error":{"code":1008}}', 400);
        if (fault == 'quota-text') return http.Response('{"error":{"message":"2053"}}',429);
        if (fault == 'bad-json') return _reply(content:'private raw failure');
        if (fault == 'length') return _reply(finish:'length');
        if (fault == 'relay') await secure.saveFirstProfile('proxy-only','https://proxy.example/v1/chat/completions');
        if (fault == 'revoked') authorized = false;
        if (fault == 'model') await db.setSetting('deepseek_model', 'other');
        if (fault == 'profile') await secure.writeApiKey('new-key');
        if (fault == 'plan') await const FirstChannelPlan().save(secure);
        return http.Response('{"error":{"code":2067}}',429);
      };
      expect(await read(), isNull);
      expect(sent.single.url.toString(), FirstChannelPlan.endpoint);
      expect(traces.single['complete'], isFalse);
      expect(jsonEncode(traces), isNot(contains('private raw failure')));
      expect(((await ModelUsageTelemetry.planDaily(db))['total'] as Map)['attempts'], 1);
      expect(((await DailySpend.diagnostics(db))['total'] as Map)['attempts'], 0);
    });
  }

  test('a late answer after revocation is dropped but the paid attempt remains', () async {
    reply = () async {
      authorized = false;
      return _reply();
    };
    expect(await read(), isNull);
    expect(traces.single['outcome'], 'suspended');
    expect(((await DailySpend.diagnostics(db))['total'] as Map)['attempts'], 1);
  });

  test('concurrent duplicate cannot post twice and a later detail can be examined again', () async {
    final posted = Completer<void>(), release = Completer<void>();
    reply = () async {
      posted.complete();
      await release.future;
      return _reply();
    };
    final first = read();
    await posted.future.timeout(const Duration(seconds: 10));
    expect(await read(), isNull);
    release.complete();
    expect(await first, _answer);
    reply = () async => _reply();
    expect(await read(id:'detail'), _answer);
    expect(sent, hasLength(2));
  });
}
