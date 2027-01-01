import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/core/valley/valley_decision.dart';
import 'package:ai_companion_localfirst/core/valley/valley_decision_grant.dart';
import 'package:ai_companion_localfirst/core/valley/valley_vision.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

import 'r2981_valley_consent_test.dart' show Console;
import 'r2996_valley_views_test.dart' show ViewDevice;
import 'valley_fishing_test.dart' show original;

http.Response _reply(String name) {
  final frame = jsonEncode({
    'choices': [{
      'delta': {'tool_calls': [{
        'index': 0, 'id': 'action-1', 'type': 'function',
        'function': {'name': name, 'arguments': name == 'see' ? '{"mode":"2d"}' : '{"place":"farm"}'},
      }]},
      'finish_reason': 'tool_calls',
    }],
    'usage': {'prompt_tokens': 31, 'completion_tokens': 7},
  });
  return http.Response('data: $frame\n\ndata: [DONE]\n\n', 200,
      headers: {'content-type': 'text/event-stream; charset=utf-8'});
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  String uuid() => const Uuid().v4();
  late Console console;
  late ViewDevice views;
  late ValleyVision vision;
  late AppDatabase db;
  late Database storage;
  late SecureConfig secure;
  late ValleyDecision service;
  late ValleyDecisionGrant grant;
  late String epoch, wake, task, origin;
  final posts = <http.Request>[];
  final reads = <String>[];
  late Future<http.Response> Function() answer;
  void Function(String)? onRead;

  Future<Map<String, dynamic>> send({bool check = false, Object? looks}) async {
    final raw = jsonEncode({
      'v': 1, 'id': uuid(), 'type': check ? 'check' : 'decide',
      'expiresAt': DateTime.now().millisecondsSinceEpoch + 90000,
      'key': {
        'task': task, 'origin': origin, 'epoch': epoch, 'wake': check ? uuid() : wake,
        'seq': looks == null ? 1 : 2,
        for (final k in ['saveId', 'branch', 'residentId', 'revision']) k: original[k],
      },
      if (!check) ...{'savedViews': true, 'savedReplays': true, 'looks': looks ?? []},
      'messages': check ? [] : [
        {'role': 'user', 'content': 'Choose one action'},
        if (looks != null) {'role':'tool','tool_call_id':'action-1','content':'{"ok":true}'},
      ],
      'tools': check ? [] : [
        for (final name in ['go', 'see'])
          {'type': 'function', 'function': {'name': name, 'parameters': {'type': 'object'}}},
      ],
    });
    return jsonDecode(await service.decide(raw)) as Map<String, dynamic>;
  }

  Future<void> start({required bool automatic}) async {
    origin = automatic ? 'auto' : 'manual';
    if (automatic) {
      await console.enable();
      await console.play.start();
      task = console.task;
    }
    expect((await send(check: true))['status'], 'ok');
    console.d.reads = 0;
    reads.clear();
    console.actions.clear();
  }

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    secure = SecureConfig.forTesting(const FlutterSecureStorage());
    await secure.writeApiKey('official-fixture');
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    storage = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false));
    console = Console();
    final now = DateTime.now().millisecondsSinceEpoch;
    console.d.row = {...original, 'savedAt':now, 'eventSavedAt':now-2000};
    await console.d.bind();
    epoch = uuid();
    wake = uuid();
    task = uuid();
    onRead = null;
    posts.clear();
    answer = () async => _reply('go');
    http.Client wire() => MockClient((request) async {
      posts.add(request);
      return answer();
    });
    grant = ValleyDecisionGrant(console.d.link, storage: storage);
    await grant.enable(() async => true);
    views = ViewDevice(console.d);
    views.access['savedAt'] = now;
    final replayGrant = uuid();
    final stamp = {'source':uuid(),'day':2,'time':1800,'savedAt':now-1000};
    final entries = jsonEncode([{
      ...stamp, 'event':uuid(), 'kind':'watch', 'location':'矿区',
      'expiresAt':now + const Duration(hours:12).inMilliseconds,
      'frames':[{
        ...stamp,'phase':'start','digest':'a'*64,'generatedAt':now,
      }],
    }]);
    vision = ValleyVision(db, link: console.d.link, storage: storage, describe: views.describe,
        fetch: (method, key) async {
          reads.add(method);
          onRead?.call(method);
          if (method == 'replayList') {
            return {...views.access, 'version':5, 'replayGrant':replayGrant, 'entries':entries};
          }
          return views.fetch(method,key);
        });
    await vision.enable(await vision.access(), () async => true);
    await (await vision.session(() async => true)).enableReplay();
    service = ValleyDecision(db, grant, console.play, (_) async => true,
        vision: vision, secure: secure, clientFactory: () => DeepSeekClient(
          secureConfig: secure, client: wire(), streamClientFactory: wire, jsonClientFactory: wire,
          thirdClientFactory: () => throw StateError('unexpected third channel'),
        ));
  });
  tearDown(() async {
    await storage.close();
    await db.closeForTesting();
    FlutterSecureStorage.setMockInitialValues({});
  });

  for (final automatic in [false, true]) {
    test('catalogue-only decision bounds provider reads with automatic=$automatic', () async {
      await start(automatic: automatic);
      expect((await send())['status'], 'ok');
      expect(utf8.decode(posts.single.bodyBytes), contains('远观黑曜海龙'));
      expect(views.requests, 0);
      // Entry, after catalogue setup, pre-send, pre-return. Automatic play
      // verifies playIdentity plus a status round-trip at each of these gates.
      expect(console.actions, automatic ? List.filled(4, 'status') : isEmpty);
      expect(console.d.reads, automatic ? 8 : 4);
      expect(reads.where((m) => m == 'savedViewAccess'), hasLength(6));
      expect(reads.where((m) => m == 'replayList'), hasLength(5));
      expect(console.d.reads + reads.length, automatic ? 19 : 15);
    });
  }

  test('takeover during catalogue assembly prevents even the initial POST', () async {
    await start(automatic:true);
    onRead = (method) {
      if (method == 'replayList') console.phase = 'paused';
    };
    expect((await send())['status'], isNot('ok'));
    expect(posts, isEmpty);
  });

  test('quota fallback cannot inherit the previous route’s task status', () async {
    await const FirstChannelPlan(enabled:true, apiKey:'catalogue-quota-fixture').save(secure);
    await start(automatic:true);
    answer = () async {
      console.phase = 'paused';
      return http.Response('{"error":{"code":2053}}', 429);
    };
    expect((await send())['status'], isNot('ok'));
    expect(posts.single.url.toString(), FirstChannelPlan.endpoint);
    expect(console.actions, hasLength(4));
  });

  test('a revoked replay cannot be returned with a completed decision', () async {
    await start(automatic:false);
    answer = () async {
      await vision.disableReplay();
      return _reply('go');
    };
    expect((await send())['status'], isNot('ok'));
    expect(posts, hasLength(1));
  });

  test('a real look rechecks the task before passing pixels to recognition', () async {
    await start(automatic:true);
    answer = () async => _reply('see');
    final step = await send();
    expect(step['looks'], hasLength(1));
    onRead = (method) {
      if (method == 'savedView') console.phase = 'paused';
    };
    expect((await send(looks:step['looks']))['status'], isNot('ok'));
    expect(reads, contains('savedView'));
    expect(views.requests, 0);
    expect(posts, hasLength(1));
  });
}
