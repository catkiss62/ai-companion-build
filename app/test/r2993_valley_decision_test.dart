import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/diagnostics/daily_spend.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/core/valley/valley_decision.dart';
import 'package:ai_companion_localfirst/core/valley/valley_decision_grant.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

import 'r2981_valley_consent_test.dart' show Console;
import 'package:ai_companion_localfirst/core/valley/valley_notebook.dart';
import 'r2995_valley_notebook_test.dart' show plantNote, suggestion;
import 'r2996_valley_views_test.dart' show ViewDevice;
import 'valley_fishing_test.dart' show original;

typedef _Json = Map<String, Object?>;

http.Response _response({String name = 'go'}) {
  final frame = jsonEncode({
    'choices': [{
      'delta': {
        'reasoning_content': 'private-thinking',
        'tool_calls': [{
          'index': 0, 'id': 'walk-1', 'type': 'function',
          'function': {'name': name, 'arguments': '{"place":"farm"}'},
        }],
      },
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
  late AppDatabase db;
  late Database storage;
  late Directory dir;
  late SecureConfig secure;
  late ValleyDecisionGrant grant;
  late ValleyDecision service;
  late String task, epoch, wake;
  late bool connected;
  late Future<http.Response> Function() answer;
  final posts = <http.Request>[];
  final stages = <(String, String)>[];
  var brokenObserver = false;
  void Function()? afterReserve;
  final usage = <DeepSeekUsageEvent>[];
  http.Client wire() => MockClient((request) async {
    posts.add(request);
    return answer();
  });
  late ViewDevice pictures;
  Future<void> connect() async {
    storage = await databaseFactoryFfi.openDatabase('${dir.path}/gate.db');
    grant = ValleyDecisionGrant(console.d.link, storage: storage);
    pictures = ViewDevice(console.d);
    service = ValleyDecision(db, grant, console.play, (_) async => connected,
        onStage: (id, stage) {
          stages.add((id, stage));
          if (brokenObserver) throw StateError('unavailable');
        },
        vision: pictures.host(db, storage), secure: secure, clientFactory: () {
          afterReserve?.call();
          return DeepSeekClient(
            secureConfig: secure, client: wire(), streamClientFactory: wire,
            jsonClientFactory: wire, thirdClientFactory: () => throw StateError('third channel'),
            onUsage: (e) async { usage.add(e); },
          );
        });
  }
  Future<void> allow() => grant.enable(() async => true);
  String request({bool check = false, String? id, int seq = 1, String origin = 'manual',
      _Json overrides = const {}}) => jsonEncode({
    'v': 1, 'id': id ?? uuid(), 'type': check ? 'check' : 'decide',
    'expiresAt': DateTime.now().millisecondsSinceEpoch + 90000,
    'key': {
      'task': task, 'origin': origin, 'epoch': epoch, 'wake': check ? uuid() : wake, 'seq': seq,
      for (final k in ['saveId', 'branch', 'residentId', 'revision']) k: original[k],
      ...overrides,
    },
    'messages': check ? [] : [{'role': 'user', 'content': 'private-game-message'}],
    'tools': check ? [] : [
      {'type': 'function', 'function': {'name': 'go', 'parameters': {'type': 'object'}}},
    ],
  });
  Future<_Json> run(String raw) async => jsonDecode(await service.decide(raw)) as _Json;
  Future<void> check({String origin = 'manual'}) async {
    expect((await run(request(check: true, origin: origin)))['status'], 'ok');
  }
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    secure = SecureConfig.forTesting(const FlutterSecureStorage());
    await secure.writeApiKey('official-fixture');
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    console = Console();
    await console.d.bind();
    dir = await Directory.systemTemp.createTemp('decision-test-');
    connected = true;
    task = uuid();
    epoch = uuid();
    wake = uuid();
    posts.clear();
    stages.clear();
    brokenObserver = false;
    afterReserve = null;
    usage.clear();
    answer = () async => _response();
    await connect();
  });
  tearDown(() async {
    await storage.close();
    await dir.delete(recursive: true);
    await db.closeForTesting();
    FlutterSecureStorage.setMockInitialValues({});
  });

  Future<_Json> prepareLook() async {
    await allow();
    await check();
    final views = pictures.host(db, storage);
    await views.enable(await views.access(), () async => true);
    _Json step(int seq) {
      final data = jsonDecode(request(seq: seq)) as _Json;
      data['savedViews'] = true;
      (data['tools'] as List).add({
        'type': 'function', 'function': {'name': 'see', 'parameters': {'type': 'object'}},
      });
      return data;
    }
    answer = () async => _response(name: 'see');
    final seen = await run(jsonEncode(step(1)));
    expect(seen['status'], 'ok');
    expect(seen['looks'], hasLength(1));
    expect(pictures.requests, 0);
    final next = step(2)..['looks'] = seen['looks'];
    (next['messages'] as List).add({'role': 'tool','tool_call_id': 'walk-1','content':'{"ok":true}'});
    answer = () async => _response();
    return next;
  }

  test('R29.9.6 authorized see feeds the next decision without returning pictures or descriptions', () async {
    final next = await prepareLook();
    final result = await run(jsonEncode(next));
    expect(result['status'], 'ok');
    expect(pictures.requests, 1);
    expect(utf8.decode(posts.last.bodyBytes), contains('左上有一片蓝色'));
    expect(jsonEncode(result), isNot(contains('左上有一片蓝色')));
    expect(jsonEncode(result), isNot(contains('iVBOR')));
  });

  test('a paid look prevents a not-sent receipt even if the decision was never posted', () async {
    final next = await prepareLook();
    pictures.during = () async { connected = false; };
    final result = await run(jsonEncode(next));
    expect(result['status'], isNot('ok'));
    expect(result['outcome'], 'unknown');
    expect(pictures.requests, 1);
    expect(posts, hasLength(1)); // Only the previous turn that requested the look.
    expect(jsonEncode(result), isNot(contains('左上有一片蓝色')));
  });

  test('R29.9.5 deleted notes cannot be posted again on JSON repair', () async {
    final book = ValleyNotebook(db, link: console.d.link);
    await plantNote(db, book);
    final snapshot = await book.read(current: () async => true);
    final client = DeepSeekClient(secureConfig: secure, client: wire(), retryMalformedJson: true);
    addTearDown(client.close);
    answer = () async {
      expect(await book.delete(snapshot, snapshot.items.single, current: () async => true), isTrue);
      return http.Response('{"choices":[{"message":{"content":"broken"}}]}', 200);
    };
    var checks = 0;
    final pending = client.jsonCompletion(apiKey: 'official-fixture', model: DeepSeekModelProfile.flash,
        firstChannelSession: SourceCheckedSession(() async {
          checks++;
          return book.current(snapshot);
        }),
        usageLane: 'memory_extraction', messages: [{'role':'user', 'content': snapshot.prompt}]);
    await expectLater(pending, throwsA(isA<GenerationSuspendedByRuntimeGateException>()));
    expect(posts, hasLength(1));
    expect(checks, 2);
  });

  test('R29.9.5 only decision model sees the short note and a late deletion blocks return', () async {
    final book = ValleyNotebook(db, link: console.d.link);
    final p = await plantNote(db, book);
    await allow();
    await check();
    expect(posts, isEmpty);
    final first = await run(request());
    expect(first['status'], 'ok');
    expect(jsonEncode(first), isNot(contains(suggestion)));
    final body = utf8.decode(posts.single.bodyBytes);
    expect(body, contains(suggestion));
    expect(body, isNot(contains(p.user.content)));
    expect(body, isNot(contains(p.assistant.content)));
    expect(body, isNot(contains(p.ticket.identity)));
    answer = () async {
      final snapshot = await book.read(current: () async => true);
      expect(await book.delete(snapshot, snapshot.items.single, current: () async => true), isTrue);
      return _response();
    };
    final late = await run(request(seq: 2));
    expect(late['status'], 'denied');
    expect(late.containsKey('toolCalls'), isFalse);
    expect(posts, hasLength(2));
  });

  test('read access alone, stale save, wrong resident and a missing session cannot spend', () async {
    expect((await run(request(check: true)))['status'], 'denied');
    await allow();
    expect((await run(request()))['status'], 'denied');
    for (final field in ['branch', 'saveId', 'residentId', 'revision']) {
      expect((await run(request(check: true, overrides: {field: uuid()})))['status'], 'denied');
    }
    await check();
    expect((await run(request(seq: 2)))['status'], 'denied');
    await grant.disable();
    await allow();
    expect((await run(request(check: true)))['status'], 'denied');
    expect((await run(request()))['status'], 'denied');
    await console.d.link.disconnect();
    await console.d.bind();
    expect(await grant.token(), isNull);
    expect(posts, isEmpty);
  });

  test('manual step returns only the game call and cannot be replayed across engines', () async {
    await allow();
    await check();
    await check();
    expect(posts, isEmpty);
    final id = uuid();
    final raw = request(id: id);
    final results = await Future.wait([run(raw), run(raw)]);
    expect(results.first, results.last);
    expect(stages, [(id, 'send_ready'), (id, 'stream_end'), (id, 'return_ready')]);
    expect(results.first, {
      'v': 1, 'id': id, 'status': 'ok', 'content': null,
      'toolCalls': [{'id': 'walk-1', 'name': 'go', 'arguments': {'place': 'farm'}}],
    });
    await storage.close();
    await connect();
    expect((await run(raw))['status'], 'denied');
    expect((await run(request()))['status'], 'denied');
    expect((await run(request(id: id, seq: 2)))['status'], 'denied');
    expect(posts.single.url.toString(), DeepSeekClient.defaultEndpoint);
    final body = jsonDecode(utf8.decode(posts.single.bodyBytes)) as Map;
    final messages = body['messages'] as List;
    expect(messages, hasLength(2));
    expect(messages.first['role'], 'system');
    expect(messages.first['content'], contains('你是小鲸鱼'));
    expect(messages.first['content'], contains('由用户推进'));
    expect(messages.first['content'], contains('自己的主见'));
    expect(messages.last['content'], 'private-game-message');
    expect((body['tools'] as List).single['function']['name'], 'go');
    expect(body.containsKey('key'), isFalse);
    expect(usage.single.lane, 'valley_decision');
    expect(usage.single.executionId, decisionHash(id));
    expect(DailySpend.category(usage.single.lane), 'valley');
    final rows = jsonEncode(await storage.query('steps'));
    for (final secret in [id, task, 'private-game-message', 'private-thinking', 'farm']) {
      expect(rows, isNot(contains(secret)));
    }
    final revision = uuid();
    console.d.row = {...original, 'revision': revision};
    expect((await run(request(seq: 2)))['status'], 'denied');
    expect((await run(request(seq: 2, overrides: {'revision': revision})))['status'], 'ok');
    wake = uuid();
    expect((await run(request(overrides: {'revision': revision})))['status'], 'ok');
    expect(posts, hasLength(3));
  });

  test('only a fresh reservation stopped before dispatch can prove no send', () async {
    await allow();
    await check();
    final id = uuid();
    final raw = request(id: id);
    afterReserve = () { console.d.row = {...original, 'revision': uuid()}; };
    final result = await run(raw);
    expect(result, {'v': 1, 'id': id, 'status': 'denied', 'outcome': 'not_sent'});
    expect(posts, isEmpty);
    expect((await storage.query('steps')).single['phase'], 'reserved');
    console.d.row = {...original};
    afterReserve = null;
    final duplicate = await run(raw);
    expect(duplicate['status'], 'denied');
    expect(duplicate['outcome'], 'unknown');
    expect(posts, isEmpty);
  });

  test('revocation between reservation and dispatch invalidates both the claim and its session', () async {
    await allow();
    await check();
    final token = (await grant.token())!;
    final session = decisionHash(epoch);
    final id = decisionHash(uuid());
    expect(await grant.reserve(token, session, id, decisionHash('step'), decisionHash(wake), 1), isTrue);
    await grant.disable();
    await allow();
    expect(await grant.transition(token, session, id, 'reserved', 'sent'), isFalse);
    expect((await run(request(check: true)))['status'], 'denied');
    expect((await storage.query('steps')).single['phase'], 'reserved');
    expect(posts, isEmpty);
  });

  test('auto needs the active autonomous task in addition to independent consent', () async {
    await allow();
    expect((await run(request(check: true, origin: 'auto')))['status'], 'denied');
    await console.enable();
    await console.play.start();
    expect((await run(request(check: true, origin: 'auto')))['status'], 'denied');
    task = console.task;
    await check(origin: 'auto');
    console.phase = 'unknown';
    expect((await run(request(origin: 'auto')))['status'], 'denied');
    console.phase = 'running';
    expect((await run(request(origin: 'auto')))['status'], 'ok');
    final body = jsonDecode(utf8.decode(posts.single.bodyBytes)) as Map;
    expect((body['messages'] as List).first['content'], contains('你自主发起'));
    console.permit = null;
    expect((await run(request(origin: 'auto', seq: 2)))['status'], 'denied');
    expect(posts, hasLength(1));
  });

  test('preflight without a first channel refuses before any model request', () async {
    await allow();
    await secure.writeApiKey('');
    expect((await run(request(check: true)))['status'], 'offline');
    expect(posts, isEmpty);
    expect(await storage.query('sessions'), isEmpty);
  });

  test('a subscription alone can return a complete first-channel game step', () async {
    await allow();
    await secure.writeApiKey('');
    await const FirstChannelPlan(enabled: true, apiKey: 'fixture-success').save(secure);
    await check();
    expect((await run(request()))['status'], 'ok');
    expect(posts.single.url.toString(), FirstChannelPlan.endpoint);
    expect(usage.single.provider, FirstChannelPlan.provider);
    expect(usage.single.lane, 'valley_decision');
  });

  test('a subscription disconnect does not retry or fall through to an official POST', () async {
    await allow();
    await const FirstChannelPlan(enabled: true, apiKey: 'fixture-timeout').save(secure);
    await check();
    answer = () async => throw TimeoutException('no response');
    final raw = request();
    final lost = await run(raw);
    expect(lost['status'], isNot('ok'));
    expect(lost['outcome'], 'unknown');
    await storage.close();
    await connect();
    final replay = await run(raw);
    expect(replay['status'], 'denied');
    expect(replay['outcome'], 'unknown');
    expect((await run(request(seq: 2)))['status'], 'denied');
    expect(posts.single.url.toString(), FirstChannelPlan.endpoint);
    expect((await storage.query('steps')).single['phase'], 'sent');
  });

  test('explicit subscription quota denial can use the official first channel', () async {
    await allow();
    await const FirstChannelPlan(enabled: true, apiKey: 'fixture-quota').save(secure);
    await check();
    answer = () async => posts.length == 1
        ? http.Response('{"error":{"code":2053}}', 429) : _response();
    expect((await run(request()))['status'], 'ok');
    expect(posts.map((r) => r.url.toString()), [FirstChannelPlan.endpoint, DeepSeekClient.defaultEndpoint]);
  });

  test('R29.9.4 merges only adopted catalog traits into the game system message', () async {
    await db.setSetting('personality_base_key', 'playful');
    await db.setSetting('personality_posture_key', 'private-value');
    await allow();
    await check();
    final input = jsonDecode(request()) as Map;
    (input['messages'] as List).insert(0, {'role':'system', 'content':'town rules'});
    expect((await run(jsonEncode(input)))['status'], 'ok');
    final body = jsonDecode(utf8.decode(posts.single.bodyBytes)) as Map;
    final messages = body['messages'] as List;
    expect(messages, hasLength(2));
    expect(messages.first['content'], contains('松弛、会逗弄'));
    expect(messages.first['content'], contains('镇民'));
    expect(messages.first['content'], endsWith('town rules'));
    expect(messages.toString(), isNot(contains('private-value')));
    expect(messages.toString(), isNot(contains('不额外套用')));
    expect(jsonEncode(await storage.query('steps')), isNot(contains('松弛')));
  });

  test('diagnostic delivery failure cannot interrupt or duplicate a decision', () async {
    await allow();
    await check();
    brokenObserver = true;
    expect((await run(request()))['status'], 'ok');
    expect(posts, hasLength(1));
  });

  for (final reason in ['consent', 'brain', 'offline', 'cancel', 'revision', 'tool', 'persona']) {
    test('a late or invalid result cannot be delivered after $reason', () async {
      await allow();
      await check();
      final id = uuid();
      final receipts = <bool>[];
      answer = () async {
        if (reason == 'consent') { await grant.disable(); await allow(); }
        if (reason == 'brain') {
          await (await db.database).rawInsert("INSERT OR REPLACE INTO settings(key, value) VALUES ('transfer_lock', '1')");
        }
        if (reason == 'persona') await db.setSetting('personality_base_key', 'gentle');
        if (reason == 'offline') connected = false;
        if (reason == 'cancel') {
          receipts.addAll([service.cancel(uuid()), service.cancel(id), service.cancel(id)]);
        }
        if (reason == 'revision') console.d.row = {...original, 'revision': uuid()};
        return _response(name: reason == 'tool' ? 'chat_send' : 'go');
      };
      final reply = await run(request(id: id));
      expect(reply['status'], isNot('ok'));
      expect(reply.containsKey('toolCalls'), isFalse);
      expect(reply['outcome'], reason == 'tool' ? 'rejected' : 'unknown');
      expect(posts, hasLength(1));
      expect(stages, isNot(contains((id, 'return_ready'))));
      if (reason == 'cancel') {
        expect(receipts, [false, true, false]);
        expect(service.cancel(id), isFalse);
      }
      if (reason == 'revision') expect(stages, contains((id, 'source_changed')));
      if (reason == 'tool') expect(stages, contains((id, 'bad_response')));
    });
  }
}
