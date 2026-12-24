import 'dart:async';
import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/diagnostics/island_usage.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_scene_vision.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Secure implements SecureConfig {
  bool usePlan = false;
  @override
  Future<({String apiKey, String endpoint})> readFirstProfile() async =>
      (apiKey: 'local-test', endpoint: await readEndpoint());
  @override
  Future<String?> readFirstPlanRaw() async => usePlan
      ? const FirstChannelPlan(enabled:true, apiKey:'plan-fixture').encode() : null;
  @override
  Future<String?> readApiKey() async => 'local-test';
  @override
  Future<String> readEndpoint() async =>
      'https://api.deepseek.com/chat/completions';
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _png =
    'iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAIAAAD8GO2jAAAAK0lEQVR42u3NQQEA'
    'QAQAMC6hYNJJdCX4bQWW1ROXXhwTCAQCgUAgEAgEWz7rPQHu8hmbmAAAAABJRU5E'
    'rkJggg==';
const _url =
    'https://fishbowltown.com/town/api/outside/isle/pic/040506070809.png';
const _pic = {'url': _url, 'alt': '岛服图注，不应进入识图请求'};
const _map = {'url': 'isle/pic/010203040506.png'};

http.Response _reply(String summary) => http.Response.bytes(
  utf8.encode(
    jsonEncode({
      'choices': [
        {
          'finish_reason': 'stop',
          'message': {
            'content': jsonEncode({'summary': summary}),
          },
        },
      ],
      'usage': {
        'prompt_cache_hit_tokens': 12,
        'prompt_cache_miss_tokens': 215,
        'completion_tokens': 32,
      },
    }),
  ),
  200,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late IslandSceneVision vision;
  late _Secure secure;
  final gets = <http.Request>[], posts = <http.Request>[];
  late DateTime now;
  var current = true;
  late Future<http.Response> Function() get;
  late Future<http.Response> Function() post;

  Future<IslandSceneResult> run({
    List<Object?> pics = const [_pic],
    String topic = '样子',
    String scope = 'fish-A:archive-1',
    Duration timeout = const Duration(seconds: 4),
  }) => vision.read(
    scope: scope,
    topic: topic,
    pics: pics,
    current: () async => current,
    timeout: timeout,
  );

  setUp(() async {
    // Freeze each case within the daily spend retention window.
    now = DateTime.now();
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    await db.setSetting('deepseek_model', 'deepseek-flash');
    await db.setSetting('app_qwen_vision_enabled_v1', '1');
    gets.clear();
    posts.clear();
    current = true;
    get = () async => http.Response.bytes(
      base64Decode(_png),
      200,
      headers: {'content-type': 'image/png'},
    );
    post = () async => _reply('浅色高塔，有蓝色尖顶。');
    secure = _Secure();
    vision = IslandSceneVision(
      database: db,
      secure: secure,
      clock: () => now,
      openPictures: () => MockClient((r) async {
        gets.add(r);
        return get();
      }),
      openModel: () => MockClient((r) async {
        posts.add(r);
        return post();
      }),
    );
  });
  tearDown(() async => db.closeForTesting());

  test(
    'scene is sent only to the first channel and only tokens reach billing',
    () async {
      final result = await run();
      expect(result.status, 'ok');
      expect(result.summary, '浅色高塔，有蓝色尖顶。');
      expect(result.count, 1);
      expect(gets.single.url.toString(), _url);
      expect(gets.single.method, 'GET');
      expect(gets.single.followRedirects, isFalse);
      expect(gets.single.headers.containsKey('authorization'), isFalse);
      final request = posts.single;
      expect(request.url.host, 'api.deepseek.com');
      expect(request.headers['authorization'], 'Bearer local-test');
      final body = utf8.decode(request.bodyBytes);
      expect(body, isNot(contains('岛服图注')));
      expect(body, isNot(contains('fish-A')));
      expect(body, isNot(contains('fishbowltown')));
      final json = jsonDecode(body);
      expect(json['model'], 'deepseek-flash');
      expect(json['thinking']['type'], 'disabled');
      expect(json['max_tokens'], lessThanOrEqualTo(300));
      expect(json['messages'][0]['content'], contains('地点外观'));
      expect(
        json['messages'][1]['content'][1]['image_url']['url'],
        'data:image/png;base64,$_png',
      );
      final lane = (await IslandUsage.today(db, now: now))['byLane'] as Map;
      final cost = lane['fishbowl_scene_vision'];
      expect(cost['attempts'], 1);
      expect(cost['knownEstimateCny'], greaterThan(0));
      expect(cost['tokenSamples'], 1);
      expect(cost['completionTokens'], 32);
      expect(jsonEncode(lane), isNot(contains('浅色高塔')));
    },
  );

  test(
    'a restored save invalidates an ongoing first-channel request',
    () async {
      post = () async {
        await db.setSetting('runtime_state_epoch_v1', 'restored');
        return _reply('旧存档的城堡');
      };
      expect((await run()).status, 'cancelled');
      post = () async => _reply('新存档的地标');
      expect((await run()).summary, '新存档的地标');
      expect(posts, hasLength(2));
    },
  );

  test('paired map pictures share one request with their own prompt', () async {
    expect(
      (await run(
        pics: const [
          _pic,
          _map,
          {'url': 'isle/pic/112233445566.png'},
        ],
        topic: '地图',
      )).count,
      2,
    );
    expect(gets, hasLength(2));
    expect(gets.last.url.host, 'api.fishbowltown.com');
    final body = jsonDecode(utf8.decode(posts.single.bodyBytes));
    expect(body['messages'][0]['content'], contains('区域俯视图'));
    expect(body['messages'][1]['content'], hasLength(3));
  });

  test(
    'cache requires the same topic, bytes, account and archive epoch',
    () async {
      expect((await run()).status, 'ok');
      expect((await run(pics: const [_map])).status, 'cached');
      expect((await run(scope: 'fish-A:archive-2')).status, 'ok');
      expect((await run(scope: 'fish-B:archive-1')).status, 'ok');
      expect((await run(topic: '地图')).status, 'ok');
      now = now.add(const Duration(minutes: 11));
      expect((await run()).status, 'ok');
      expect(posts, hasLength(5));
    },
  );

  test(
    'external links, fake images and unrelated topics never reach the model',
    () async {
      for (final path in [
        'https://elsewhere.example/town/api/outside/isle/pic/040506070809.png',
        '$_url?token=secret',
        '$_url#anchor',
        _url.replaceFirst('https://', 'http://'),
        _url.replaceFirst('https://', 'https://example@'),
        _url.replaceFirst('isle/', '../isle/'),
        'isle/pic/../040506070809.png',
        'isle/pic/040506070809.html',
      ]) {
        expect(
          (await run(
            pics: [
              {'url': path},
            ],
          )).status,
          'invalid',
          reason: path,
        );
      }
      expect((await run(topic: '店')).status, 'invalid');
      expect(gets, isEmpty);
      get = () async =>
          http.Response('redirect', 302, headers: {'location': _url});
      expect((await run()).status, 'failed');
      get = () async => http.Response(
        'not an image',
        200,
        headers: {'content-type': 'image/png'},
      );
      expect((await run()).status, 'failed');
      get = () async => http.Response.bytes(
        List<int>.filled(1500001, 0),
        200,
        headers: {'content-type': 'image/png'},
      );
      expect((await run()).status, 'failed');
      expect(gets, hasLength(3));
      expect(posts, isEmpty);
    },
  );

  test(
    'expired, interrupted or failed vision leaves no cached description',
    () async {
      current = false;
      expect((await run()).status, 'cancelled');
      expect(gets, isEmpty);
      current = true;
      post = () async {
        current = false;
        return _reply('旧存档');
      };
      expect((await run()).status, 'cancelled');
      current = true;
      post = () async => _reply('');
      expect((await run()).status, 'failed');
      post = () async => _reply('新的观察');
      expect((await run()).summary, '新的观察');
      expect(posts, hasLength(3));
    },
  );

  test('scene vision passes its remaining time to subscription retries', () async {
    secure.usePlan = true;
    final waiting = Completer<http.Response>();
    post = () async => posts.length == 1 ? await waiting.future : _reply('新的观察');
    try {
      final result = await run(timeout: const Duration(seconds: 4));
      expect(result.summary, '新的观察');
      expect(posts.map((p) => p.url.toString()),
          [FirstChannelPlan.endpoint, FirstChannelPlan.endpoint]);
    } finally {
      waiting.complete(_reply('迟到的旧结果'));
    }
  });

  test(
    'short deadlines stop optional work before late images can start vision',
    () async {
      final late = Completer<http.Response>();
      get = () => late.future;
      expect(
        (await run(timeout: const Duration(milliseconds: 40))).status,
        'timeout',
      );
      late.complete(
        http.Response.bytes(
          base64Decode(_png),
          200,
          headers: {'content-type': 'image/png'},
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 15));
      expect(posts, isEmpty);
    },
  );
}
