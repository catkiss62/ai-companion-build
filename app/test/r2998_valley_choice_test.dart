import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/core/valley/valley_share_choice.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test('wait, plain text and one local ordinal pair are distinct', () {
    for (final choice in const [
      ValleyShareChoice.wait(),
      ValleyShareChoice.text(),
      ValleyShareChoice.picture(2, 3),
    ]) {
      final copy = ValleyShareChoice.parse(choice.toJson(), episodeCount: 2)!;
      expect(copy.wait, choice.wait);
      expect(copy.episode, choice.episode);
      expect(copy.frame, choice.frame);
    }
  });

  test('reject extra fields, paths, invalid indices and untrusted prose', () {
    const valid = {'action': 'picture', 'episode': 1, 'frame': 2};
    for (final bad in <Object?>[
      null, 'wait', [], {}, {'action': 'send'},
      {'action': 'wait', 'episode': 1}, {'action': 'text', 'body': 'reply'},
      {...valid, 'path': 'file.png'}, {...valid, 'frame': 0},
      {...valid, 'episode': 2}, {...valid, 'episode': 0},
      {...valid, 'frame': 4}, {...valid, 'frame': 1.0},
      {...valid, 'episode': '1'}, {...valid, 'frame': [1, 2]},
    ]) {
      expect(ValleyShareChoice.parse(bad, episodeCount: 1), isNull);
    }
    expect(ValleyShareChoice.parse(valid, episodeCount: 13), isNull);
    expect(ValleyShareChoice.parse(valid, episodeCount: 0), isNull);
  });

  group('private first-channel nomination', () {
    late AppDatabase db;
    late SecureConfig secure;
    late bool allowed;
    final requests = <http.Request>[];
    const plan = FirstChannelPlan(enabled: true, apiKey: 'plan-fixture');
    http.Response answer({String finish = 'stop'}) => http.Response(jsonEncode({
      'choices': [
        {'message': {'content': '{"action":"picture","episode":1,"frame":2}'},
         'finish_reason': finish},
      ],
      'usage': {'prompt_tokens': 52, 'completion_tokens': 11},
    }), 200, headers: {'content-type': 'application/json; charset=utf-8'});
    Future<ValleyShareChoice?> choose({
      List<String> episodes = const ['矿区 1=开场，2=中段'],
      http.Response Function()? respond,
      Future<bool> Function()? current,
    }) => chooseValleyShare(
      db, facts: '一次远观', episodes: episodes, secure: secure,
      current: current ?? () async => allowed,
      clientFactory: () => MockClient((request) async {
        requests.add(request);
        return respond?.call() ?? answer();
      }),
    );

    setUp(() async {
      FlutterSecureStorage.setMockInitialValues({});
      secure = SecureConfig.forTesting(const FlutterSecureStorage());
      await secure.writeApiKey('official-fixture');
      db = await AppDatabase.createForTesting(databaseFactoryFfi);
      allowed = true;
      requests.clear();
    });
    tearDown(() async { await db.closeForTesting(); });

    test('no candidates or withdrawn before POST makes no request', () async {
      expect(await choose(episodes: []), isNull);
      var checks = 0;
      expect(await choose(current: () async => ++checks == 1), isNull);
      expect(checks, greaterThan(1));
      expect(requests, isEmpty);
    });

    test('one text catalogue only, with a one-based selection', () async {
      final choice = await choose();
      expect(choice?.episode, 1);
      expect(choice?.frame, 2);
      expect(requests.single.url.toString(), SecureConfig.defaultEndpoint);
      final payload = jsonDecode(utf8.decode(requests.single.bodyBytes)) as Map;
      final messages = payload['messages'] as List;
      expect(messages, hasLength(2));
      expect(jsonDecode(messages.last['content'] as String), {
        '新进展': '一次远观',
        '可选经历': [{'episode': 1, '内容': '矿区 1=开场，2=中段'}],
      });
    });

    test('a late result is dropped without consuming a refusal', () async {
      expect(await choose(respond: () {
        allowed = false;
        return answer();
      }), isNull);
      expect(requests, hasLength(1));
    });

    test('an incomplete subscription result is never repeated on official', () async {
      await secure.writeFirstPlanRaw(plan.encode());
      expect(await choose(respond: () => answer(finish: 'length')), isNull);
      expect(requests.single.url.toString(), FirstChannelPlan.endpoint);
    });

    test('confirmed exhaustion may fall back to official once', () async {
      await secure.writeFirstPlanRaw(plan.encode());
      final choice = await choose(respond: () => requests.length == 1
          ? http.Response('{"base_resp":{"status_code":2053}}', 200)
          : answer());
      expect(choice?.frame, 2);
      expect(requests.map((r) => r.url.toString()), [
        FirstChannelPlan.endpoint, SecureConfig.defaultEndpoint,
      ]);
    });
  });
}
