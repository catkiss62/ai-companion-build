import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/routed_vision_client.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/diagnostics/daily_spend.dart';
import 'package:ai_companion_localfirst/core/diagnostics/island_usage.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_photo_vision.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  final png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAIAAAD8GO2jAAAAK0lEQVR42u3NQQEAQAQAMC6hYNJJdCX4bQWW1ROXXhwTCAQCgUAgEAgEWz7rPQHu8hmbmAAAAABJRU5ErkJggg==',
  );
  late AppDatabase db;
  late Database island;
  late IslandStore store;
  late List<http.Request> calls;
  late bool bound;
  late Future<http.Response> Function() answer;

  http.Response result(String summary) => http.Response(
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
        'prompt_cache_miss_tokens': 200,
        'completion_tokens': 24,
      },
    }),
    200,
    headers: const {'content-type': 'application/json; charset=utf-8'},
  );

  Future<String> read({
    String fish = 'private-identity', List<int>? bytes, bool automatic = false,
    String category = '',
    void Function()? onPending, Future<bool> Function()? current,
  }) =>
      IslandPhotoVision(
        db,
        store: store,
        onPending: onPending,
        clientFactory: () => MockClient((request) async {
          calls.add(request);
          return answer();
        }),
      ).read(
        fish: fish, bytes: bytes ?? png, automatic: automatic,
        category: category, current: current ?? () async => bound,
      );

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    island = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    addTearDown(island.close);
    store = IslandStore(open: () async => island);
    calls = [];
    bound = true;
    answer = () async => result('预览中是蓝色的屋顶。');
    FlutterSecureStorage.setMockInitialValues({
      'deepseek_api_key': 'test-first-key',
      'qwen_vision_api_key': 'test-other-key',
    });
    await db.setSetting(RoutedVisionClient.qwenEnabledKey, '1');
    await db.setSetting('deepseek_model', 'deepseek-v4-flash');
  });

  test(
    'island photo uses one Qwen request, no official receipt, private content cache',
    () async {
      final source = Uint8List.fromList([
        ...png,
        ...utf8.encode('not-part-of-the-pixels'),
      ]);
      expect(await read(bytes: source), '预览中是蓝色的屋顶。');
      expect(await read(bytes: source.toList()), '预览中是蓝色的屋顶。');
      final first = calls.single;
      expect(first.url.host, isNot('api.deepseek.com'));
      expect(first.headers['Authorization'], 'Bearer test-other-key');
      expect(first.body, isNot(contains('private-identity')));
      final body = jsonDecode(first.body);
      expect(first.body, contains('画风'));
      final content = body['messages'][1]['content'] as List;
      final image =
          content.singleWhere(
                (m) => m['type'] == 'image_url',
              )['image_url']['url']
              as String;
      expect(image, startsWith('data:image/png;base64,'));
      expect(
        latin1.decode(base64Decode(image.split(',').last)),
        isNot(contains('not-part-of-the-pixels')),
      );
      final ledger = await (await db.database).query(
        'settings',
        where: 'key GLOB ?',
        whereArgs: ['${DailySpend.prefix}*'],
      );
      expect(ledger, isEmpty);
      final routes = await IslandPhotoVision.diagnostics(island, 'private-identity');
      expect(routes.map((e) => e['outcome']), unorderedEquals(['qwen_vision', 'cached']));
      expect(await db.getSetting(RoutedVisionClient.qwenEnabledKey), '1');
      expect(await (await db.database).query('messages'), isEmpty);
      final entries = await island.query('island_photo_vision_v1');
      expect(entries, hasLength(1));
      expect(jsonEncode(entries), isNot(contains('private-identity')));
      expect(jsonEncode(entries), isNot(contains('base64')));
      bound = false;
      expect(await read(bytes: source), '');
      bound = true;
      expect(await read(fish: 'other', bytes: source), '预览中是蓝色的屋顶。');
      expect(await read(), '预览中是蓝色的屋顶。');
      expect(calls, hasLength(3));
    },
  );

  test('ordinary photo uses official Flash once despite Pro, Qwen and a live plan', () async {
    FlutterSecureStorage.setMockInitialValues({
      'deepseek_api_key': 'test-first-key',
      'qwen_vision_api_key': 'test-other-key',
      'minimax_first_plan_v1': const FirstChannelPlan(
        enabled: true, apiKey: 'test-plan-key', model: 'plan-vision',
      ).encode(),
    });
    await db.setSetting('deepseek_model', 'deepseek-v4-pro');
    expect(await read(category: 'photo', automatic: true), '预览中是蓝色的屋顶。');
    expect(await read(), '预览中是蓝色的屋顶。');
    final request = calls.single;
    expect(request.url.scheme, 'https');
    expect(request.url.host, 'api.deepseek.com');
    expect(request.headers['Authorization'], 'Bearer test-first-key');
    final body = jsonDecode(request.body);
    expect(body['model'], 'deepseek-v4-flash');
    expect(body['thinking'], {'type': 'disabled'});
    expect(request.body, isNot(contains('private-identity')));
    final prompt = body['messages'][1]['content'].last['text'] as String;
    for (final cue in ['手持物', '前景', '丶浅浅', '藏蓝', '青色', '黑颈环', '银色水滴吊坠',
        '形状可能变化', '不按左右', '不用拍照前后的事件推断']) {
      expect(prompt, contains(cue));
    }
    expect(prompt.indexOf('手持物'), lessThan(prompt.indexOf('丶浅浅')));
    expect(await db.getSetting('deepseek_model'), 'deepseek-v4-pro');
    final ledger = await (await db.database).query(
      'settings', where: 'key GLOB ?', whereArgs: ['${DailySpend.prefix}*'],
    );
    final receipt = jsonDecode(ledger.single['value'] as String);
    expect(receipt['known'], true);
    expect(receipt['lane'], IslandUsage.photoVisionLane);
    final routes = await IslandPhotoVision.diagnostics(island, 'private-identity');
    expect(routes.map((e) => e['outcome']), unorderedEquals(['deepseek', 'cached']));
  });

  test('art and commissions keep the configured Qwen model and separate credentials', () async {
    FlutterSecureStorage.setMockInitialValues({
      'deepseek_api_key': 'test-first-key',
      'qwen_vision_api_key': 'test-other-key',
      'qwen_vision_model': 'test-art-model',
    });
    for (final category in ['art', 'paint']) {
      expect(await read(category: category, fish: category, automatic: true), '预览中是蓝色的屋顶。');
      expect(calls.last.headers['Authorization'], 'Bearer test-other-key');
      expect(jsonDecode(calls.last.body)['model'], 'test-art-model');
    }
    expect(calls, hasLength(2));
    expect(await (await db.database).query(
      'settings', where: 'key GLOB ?', whereArgs: ['${DailySpend.prefix}*'],
    ), isEmpty);
  });

  test('ordinary photos without an official pair only use enabled Qwen', () async {
    for (final endpoint in [
      '', 'http://api.deepseek.com/chat/completions', 'https://relay.invalid/chat/completions',
    ]) {
      FlutterSecureStorage.setMockInitialValues({
        if (endpoint.isNotEmpty) 'deepseek_api_key': 'test-relay-key',
        if (endpoint.isNotEmpty) 'deepseek_chat_endpoint': endpoint,
        'qwen_vision_api_key': 'test-other-key',
      });
      expect(await read(category: 'photo', fish: 'fish-${calls.length}'), '预览中是蓝色的屋顶。');
      expect(calls.last.headers['Authorization'], 'Bearer test-other-key');
      expect(calls.last.url.host, isNot('api.deepseek.com'));
    }
    expect(calls, hasLength(3));
    await db.setSetting(RoutedVisionClient.qwenEnabledKey, '0');
    expect(await read(category: 'photo'), '');
    expect(calls, hasLength(3));
    await db.setSetting(RoutedVisionClient.qwenEnabledKey, '1');
    answer = () async => http.Response('unavailable', 503);
    expect(await read(category: 'photo'), '');
    expect(calls, hasLength(4));
    expect(calls.last.headers['Authorization'], 'Bearer test-other-key');
  });

  test('failed official Flash does not trigger another charge or a cached observation', () async {
    answer = () async => http.Response('unavailable', 503);
    expect(await read(category: 'photo'), '');
    expect(calls.single.url.host, 'api.deepseek.com');
    expect(await island.query('island_photo_vision_v1'), isEmpty);
    final routes = await IslandPhotoVision.diagnostics(island, 'private-identity');
    expect(routes.single['outcome'], 'failed');
  });

  test('Qwen failure uses first channel and records only that receipt', () async {
    answer = () async => calls.length == 1
        ? http.Response('unavailable', 503) : result('水彩');
    expect(await read(), '水彩');
    expect(calls.map((r) => r.headers['Authorization']),
        ['Bearer test-other-key', 'Bearer test-first-key']);
    expect(calls.last.url.host, 'api.deepseek.com');
    expect(jsonDecode(calls.last.body)['model'], 'deepseek-v4-flash');
    final ledger = await (await db.database).query(
      'settings', where: 'key GLOB ?', whereArgs: ['${DailySpend.prefix}*'],
    );
    final receipt = jsonDecode(ledger.single['value'] as String);
    expect(receipt['lane'], IslandUsage.photoVisionLane);
    expect(receipt['known'], true);
    final today = await IslandUsage.today(db, now: DateTime.fromMillisecondsSinceEpoch(receipt['at']));
    expect(((today['byLane'] as Map)[IslandUsage.photoVisionLane] as Map)['tokenSamples'], 1);
    expect(await read(), '水彩');
    expect(calls, hasLength(2));
  });

  test(
    'read failure, unsafe summary, missing image and stale binding never become observations',
    () async {
      expect(await read(bytes: [1, 2, 3]), '');
      bound = false;
      expect(await read(), '');
      expect(calls, isEmpty);
      bound = true;
      answer = () async => http.Response('failure', 503);
      expect(await read(), '');
      answer = () async => result('地址 https://example.com/hidden');
      expect(await read(), '');
      answer = () async {
        bound = false;
        return result('过期照片');
      };
      expect(await read(), '');
      expect(await island.query('island_photo_vision_v1'), isEmpty);
      bound = true;
      answer = () async => result('灯塔');
      expect(await read(), '灯塔');
      expect(calls, hasLength(5));
    },
  );

  test(
    'only one owner may send the image while an earlier inspection is running',
    () async {
      final started = Completer<void>(), release = Completer<void>();
      answer = () async {
        started.complete();
        await release.future;
        return result('海边');
      };
      final pending = read();
      await started.future.timeout(const Duration(seconds: 10));
      try {
        var waiting = false;
        expect(await read(onPending: () => waiting = true), '');
        expect(waiting, isTrue);
        expect(calls, hasLength(1));
      } finally {
        release.complete();
      }
      expect(await pending, '海边');
      expect(await read(), '海边');
      expect(calls, hasLength(1));
    },
  );

  test('manual wait joins automatic observation, cancelled waiter sees nothing', () async {
    final started = Completer<void>(), release = Completer<void>();
    answer = () async {
      started.complete();
      await release.future;
      return result('水彩');
    };
    final pending = read(automatic: true);
    await started.future.timeout(const Duration(seconds: 10));
    var live = 0, stopped = 0;
    final manual = read(current: () async {
      if (++live == 2 && !release.isCompleted) release.complete();
      return true;
    });
    final cancelled = read(current: () async => ++stopped == 1);
    try {
      expect(await manual, '水彩');
      expect(await cancelled, '');
      expect(await pending, '水彩');
      expect(calls, hasLength(1));
    } finally {
      if (!release.isCompleted) release.complete();
    }
  });

  test(
    'an aborted reservation expires and old cached summaries are bounded',
    () async {
      expect(await read(), '预览中是蓝色的屋顶。');
      await island.update('island_photo_vision_v1', {
        'owner': 'interrupted',
        'at': 0,
        'summary': '',
      });
      await island.transaction((txn) async {
        final batch = txn.batch();
        for (var i = 0; i < 130; i++) {
          batch.insert('island_photo_vision_v1', {
            'owner': '',
            'at': i,
            'id': 'old-$i',
            'summary': '旧图片',
          });
        }
        await batch.commit(noResult: true);
      });
      expect(await read(), '预览中是蓝色的屋顶。');
      expect(await read(), '预览中是蓝色的屋顶。');
      expect(calls, hasLength(2));
      expect(await island.query('island_photo_vision_v1'), hasLength(128));
    },
  );

  test(
    'optional first-channel receipt leaves the normal Qwen route and fallback unchanged',
    () async {
      final receipts = <Object?>[];
      var rejectPrimary = false;
      final vision = RoutedVisionClient(
        db: db,
        clientFactory: () => MockClient((request) async {
          calls.add(request);
          if (rejectPrimary && request.url.host != 'api.deepseek.com')
            return http.Response('', 502);
          return result('树');
        }),
        onFirstReceipt:
            ({
              required at,
              required model,
              required endpoint,
              required usage,
            }) async {
              receipts.add(usage);
              throw StateError('no accounting database');
            },
      );
      addTearDown(vision.close);
      Future<String> route() async => (await vision.observeBytes(
        apiKey: '',
        endpoint: 'https://unused.invalid',
        model: '',
        imageBytes: png,
      )).provider;
      expect(await route(), 'qwen_vision');
      expect(receipts, isEmpty);
      rejectPrimary = true;
      expect(await route(), 'deepseek');
      expect(calls, hasLength(3));
      expect((receipts.single as Map)['completion_tokens'], 24);
    },
  );
}
