import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/agent/commission_workspace.dart';
import 'package:ai_companion_localfirst/core/agent/on_demand_agent_entry.dart';
import 'package:ai_companion_localfirst/core/agent/semantic_tool_route.dart';
import 'package:ai_companion_localfirst/core/agent/turn_task_intent.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/durable_generation_runner.dart';
import 'package:ai_companion_localfirst/core/ai/jev_decision_gateway.dart';
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/ai/nsfw_context_router.dart';
import 'package:ai_companion_localfirst/core/ai/playful_self_judge.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/conversation_source_store.dart';
import 'package:ai_companion_localfirst/core/immersive/immersive_room_repository.dart';
import 'package:ai_companion_localfirst/core/memory/turn_recall_trace.dart';
import 'package:ai_companion_localfirst/core/model_dialogue/model_dialogue_repository.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/core/valley/valley_vision.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
// Test double for the platform behind path_provider, matching the workspace tests.
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'r2996_valley_views_test.dart' show ViewDevice;
import 'valley_fishing_test.dart' show Device;

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getTemporaryPath() async => path;
}

const _picture = '仅识图可见的薄荷青V01';
// A literal title in an unrelated summary must not turn it into private view evidence.
const _summary = '摘要里的春日M02【山谷画面】';
const _secret = '不能回填的对谈逐字稿D03';
const _room = 'fixture-room';
const _file = '报告-春游.md';
const _report = '野餐清单W04';
const _attempt = '你先看看能不能看到山谷里的画面';
const _both = '看看山谷3D，顺便查一下模型对谈的摘要';
const _mixed = SemanticToolRoute(available: true, kind: 'mixed', multiStep: true);

enum _Choice { view, skip, missing, unavailable }

typedef _Request = ({String host, Set<String> menu, String messages});

http.Response _reply(Map<String, Object?> delta) {
  final frame = jsonEncode({
    'choices': [
      {'delta': delta, 'finish_reason': delta.containsKey('tool_calls') ? 'tool_calls' : 'stop'},
    ],
  });
  return http.Response.bytes(
    utf8.encode('data: $frame\n\ndata: [DONE]\n\n'),
    200,
    headers: {'content-type': 'text/event-stream; charset=utf-8'},
  );
}

http.Response _call(String name, Map<String, Object?> arguments) => _reply({
  'tool_calls': [
    {
      'index': 0,
      'id': 'c-$name',
      'type': 'function',
      'function': {'name': name, 'arguments': jsonEncode(arguments)},
    },
  ],
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late ViewDevice device;
  late ValleyVision vision;
  late List<String> questions;
  late List<_Request> plans, writers;
  late List<String> executed;

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('mixed-view-');
    final old = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root.path);
    const system = MethodChannel('ai_companion/system');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(system, (_) async => null);
    addTearDown(() async {
      messenger.setMockMethodCallHandler(system, null);
      PathProviderPlatform.instance = old;
      await root.delete(recursive: true);
    });
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final storage = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    addTearDown(storage.close);
    final source = Device();
    await source.bind();
    device = ViewDevice(source);
    questions = [];
    plans = [];
    writers = [];
    vision = ValleyVision(
      db,
      link: source.link,
      storage: storage,
      fetch: device.fetch,
      describe:
          ({required png, required question, required evidence, required current, required requestId}) async {
            questions.add(question);
            await device.describe(
              png: png,
              question: question,
              evidence: evidence,
              current: current,
              requestId: requestId,
            );
            return _picture;
          },
    );
    await vision.enable(await vision.access(), () async => true);
    device.events.clear();
  });

  Future<void> seedRoom({bool archived = true, String id = _room}) async {
    final when = DateTime.now().subtract(const Duration(hours: 1)).millisecondsSinceEpoch;
    await db.setSetting(
      '${ModelDialogueRepository.roomPrefix}$id',
      jsonEncode({
        'version': 1,
        'id': id,
        'status': archived ? 'ended' : 'paused',
        'title': '花园',
        'topic': '写诗',
        'updated_at': when,
        if (archived) 'archive_summary': _summary,
      }),
    );
    await db.setSetting(
      '${ModelDialogueRepository.messagePrefix}$id:1',
      jsonEncode({
        'id': 'line-$id',
        'room_id': id,
        'sequence': 1,
        'speaker': 'deepseek',
        'text': _secret,
        'model': 'fixture',
        'created_at': when,
      }),
    );
  }

  // Exercise the real turn, tool runners and final request. Only the device,
  // classifier hint, chat transport and image service are simulated.
  Future<void> run(
    String question, {
    SemanticToolRoute hint = _mixed,
    _Choice choice = _Choice.view,
    bool failSecond = false,
    bool rejectOptional = false,
    bool revokeWhileWriting = false,
    bool overreach = false,
    bool reconsider = false,
    bool revokeOnReview = false,
    bool emptyAgain = false,
  }) async {
    FlutterSecureStorage.setMockInitialValues({
      'deepseek_api_key': rejectOptional ? 'fixture-reject-${choice.name}' : 'fixture',
      'chat_api_provider': failSecond ? 'aiwangyou_gemini' : 'deepseek',
      if (failSecond) ...{
        'aiwangyou_gemini_api_key': 'fixture-second',
        'aiwangyou_final_reply_endpoint': 'https://relay.invalid/v1/chat/completions',
        'aiwangyou_final_reply_model': 'fixture-second',
      },
    });
    final secure = SecureConfig.forTesting(const FlutterSecureStorage());
    final issued = <String>{};
    final selections = <List<Object?>>[];
    Future<http.Response> send(http.Request req) async {
      if (req.url.path == '/health') return http.Response('{"status":"ok"}', 200);
      final body = jsonDecode(utf8.decode(req.bodyBytes)) as Map;
      final request = (
        host: req.url.host,
        menu: {for (final tool in body['tools'] as List? ?? []) tool['function']['name'] as String},
        messages: jsonEncode(body['messages']),
      );
      final menu = request.menu;
      bool canCall(String name) => menu.contains(name) && issued.add(name);
      if (menu.contains('valley_reconsider')) {
        writers.add(request);
        if (revokeOnReview) await vision.disable();
        if (reconsider) return _call('valley_reconsider', overreach ? {'view': 'map'} : {});
        return _reply({'content': '「你想看哪个视角呀？」'});
      }
      if (menu.any((name) => name != 'agent_request')) {
        plans.add(request);
        if (menu.contains('valley_saved_view') && issued.contains('valley_saved_view') && reconsider) {
          return emptyAgain ? _reply({'content': '不确定。'}) : _call('valley_saved_view', {'view': 'scene'});
        }
        if (canCall('valley_saved_view')) {
          return switch (choice) {
            _Choice.view => _call('valley_saved_view', {'view': 'scene'}),
            _Choice.skip => _call('valley_no_view', {'reason': 'skip'}),
            _Choice.missing => _reply({'content': '不确定。'}),
            _Choice.unavailable => http.Response('tools unsupported', 400),
          };
        }
        if (canCall('chat_history_search')) return _call('chat_history_search', {'query': '写的诗'});
        for (final tool in ['room_history_read', 'chat_history_read']) {
          if (!canCall(tool)) continue;
          final selection = (body['tools'] as List).single['function'];
          final properties = selection['parameters']['properties'] as Map;
          selections.add(properties.keys.toList());
          return _call(tool, {
            'handle': (properties['handle']['enum'] as List).first,
            if (overreach) 'view': 'transcript',
          });
        }
        return _reply({'content': '已核对。'});
      }
      if (menu.isEmpty && (body.containsKey('max_tokens') || body.containsKey('max_completion_tokens'))) {
        return _reply({'content': '{}'});
      }
      writers.add(request);
      if (revokeWhileWriting && request.messages.contains(_picture)) await vision.disable();
      if (failSecond && request.host == 'relay.invalid') return http.Response('offline', 503);
      if (rejectOptional && menu.contains('agent_request')) return http.Response('tools unsupported', 400);
      return _reply({'content': '「嗯。」'});
    }

    final client = DeepSeekClient(
      secureConfig: secure,
      client: MockClient((_) async => http.Response('{}', 503)),
      streamClientFactory: () => MockClient(send),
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
    addTearDown(client.close);
    if (rejectOptional) {
      // Cache a real 400 response for the very same first-channel profile.
      final profile = await secure.readReplyProfile();
      await client
          .streamChat(
            apiKey: profile.apiKey,
            endpoint: profile.endpoint,
            model: DeepSeekModelProfile.fromApiName('fixture-first'),
            effort: ReasoningEffort.high,
            messages: const [
              {'role': 'user', 'content': '你好'},
            ],
            tools: const [OnDemandAgentEntry.definition],
          )
          .drain<void>();
      expect(writers.map((r) => r.menu), [
        {'agent_request'},
        <String>{},
      ]);
      writers.clear();
    }
    await db.tryAcquireLocalLease('chat_turn_lease');
    addTearDown(() async {
      await db.releaseLocalLease('chat_turn_lease');
    });
    final job = await db.createGenerationTurn(
      user: ChatMessage(id: 'u', role: 'user', content: question, createdAt: DateTime.now()),
      assistantMessageId: 'a',
      model: 'fixture-first',
      reasoningEffort: 'high',
    );
    final sql = await db.database;
    final source = (await ConversationSourceStore.captureMessage(sql, 'u'))!;
    final identity = {'turn_id': 'u', 'source_key': '${source.contentHash}:${source.revision}'};
    await db.setSettingsAtomically({
      'nsfw_route_turn_id': 'u',
      'nsfw_route_source_key_v2': identity['source_key']!,
      'route_tool_intent_v1': jsonEncode({...identity, 'route': hint.toJson()}),
      'route_task_intent_v1': jsonEncode({
        ...identity,
        'intent': const TurnTaskIntent(available: true).toJson(),
      }),
    });
    final offline = JevDecisionGateway(enabledReader: () async => false);
    SemanticToolRoute? actual;
    final result = await DurableGenerationRunner(
      db: db,
      client: client,
      secureConfig: secure,
      valleyVision: vision,
      nsfwRouter: NsfwContextRouter(db: db, client: client, jevGateway: offline),
      selfJudge: PlayfulSelfJudge(
        client: client,
        jevGateway: offline,
        fallbackClassifier: (_, _) async => null,
      ),
    ).run(job, onNsfwRoute: (decision) => actual = decision.toolRoute).timeout(const Duration(seconds: 25));
    if (revokeWhileWriting) {
      expect(result.status, isNot('completed'));
      expect(result.error.toString(), contains('山谷读取授权或存档已变化'));
      expect(await db.messageById('a'), isNull);
    } else {
      expect(result.status, 'completed', reason: result.error?.toString());
    }
    expect(actual?.kind, hint.kind);
    for (final keys in selections) {
      expect(keys, ['handle']);
    }
    expect(writers, isNotEmpty);
    if (rejectOptional) expect(writers.every((r) => r.menu.isEmpty), isTrue);
    executed = [
      for (final row in await sql.query('agent_tool_outcomes', columns: ['tool_id']))
        row['tool_id'] as String,
    ];
    for (final request in [...plans, ...writers]) {
      expect(request.messages, isNot(contains(_secret)));
      expect(request.messages, isNot(contains('data:image/')));
    }
    for (final request in plans) {
      expect(request.messages, isNot(contains(_picture)));
      if (request.menu.contains('valley_saved_view')) {
        expect(request.messages, isNot(contains(_summary)));
        expect(request.messages, isNot(contains(_report)));
      }
    }
    for (final focus in questions) {
      expect(focus, isNot(contains('对谈')));
      expect(focus, isNot(contains(_file)));
    }
  }

  const none = SemanticToolRoute(available: true);
  const game = SemanticToolRoute(available: true, kind: 'game_record');
  for (final hint in [none, game, _mixed]) {
    for (final skip in [false, true]) {
      test('V02 ${hint.kind} 先尝试，保留明确跳过 $skip', () async {
        await run(_attempt, hint: hint, choice: skip ? _Choice.skip : _Choice.view);
        final choice = plans.singleWhere((p) => p.menu.contains('valley_saved_view'));
        expect(choice.messages, contains(_attempt));
        expect(choice.menu, contains('valley_no_view'));
        expect(device.requests, skip ? 0 : 1);
        expect(writers.last.messages, skip ? isNot(contains(_picture)) : contains(_picture));
        if (skip) expect(writers.last.messages, contains('暂不看图'));
        expect(writers.every((w) => !w.menu.contains('valley_reconsider')), isTrue);
        expect(executed, isEmpty);
      });
    }
  }

  test('V01 能力提问不额外选图', () async {
    await run('山谷支持看图吗', hint: none);
    expect(plans, isEmpty);
    expect(device.events, isEmpty);
    expect(executed, isEmpty);
  });

  for (final (choice, reason) in [(_Choice.missing, '没有得到有效的画面选择'), (_Choice.unavailable, '选择服务不可用')]) {
    test('V03 未能获得选择与明确跳过不同，$choice', () async {
      await run('看看山谷里的画面', hint: game, choice: choice);
      expect(writers.last.messages, contains(reason));
      expect(writers.last.messages, isNot(contains('暂不看图')));
      expect(device.requests, 0);
    });
  }

  for (final variant in ['ready', 'revoked', 'injected', 'missing']) {
    test('V03 正文只能请原入口复核一次，不能指定新目标 $variant', () async {
      await seedRoom(archived: true);
      await run(
        '$_attempt，顺便查一下模型对谈的摘要',
        choice: _Choice.missing,
        reconsider: true,
        revokeOnReview: variant == 'revoked',
        overreach: variant == 'injected',
        emptyAgain: variant == 'missing',
      );
      expect(writers.first.menu, {'valley_reconsider'});
      expect(writers.last.menu, isEmpty);
      expect(writers, hasLength(2));
      expect(device.requests, variant == 'ready' ? 1 : 0);
      expect(writers.last.messages, variant == 'ready' ? contains(_picture) : isNot(contains(_picture)));
      expect(executed.where((id) => id == 'room_history.search'), hasLength(1));
      if (variant != 'injected') expect(writers.last.messages, contains(_summary));
      if (variant == 'revoked') {
        expect(writers.last.messages, contains('授权、居民或保存点已变更'));
        expect(writers.last.messages, isNot(contains('没有得到有效的画面选择')));
      }
      expect(
        plans.where((r) => r.menu.contains('valley_saved_view')),
        hasLength(variant == 'revoked' || variant == 'injected' ? 1 : 2),
      );
    });
  }

  test('V11 正文不支持可选入口，缺少选择仍能正常回复', () async {
    await run(_attempt, choice: _Choice.missing, rejectOptional: true);
    expect(device.requests, 0);
    expect(writers.last.messages, contains('没有得到有效的画面选择'));
  });

  test('V04 误报游戏查询也不能把陈述当委托', () async {
    await run('我觉得山谷3D很好看', hint: game);
    expect(device.events, isEmpty);
    expect(executed, isEmpty);
  });

  test('V05 只聊画面，明确拒绝不受初判影响', () async {
    await run('这次不取图，聊聊山谷3D好看吗', hint: game);
    expect(device.events, isEmpty);
    expect(questions, isEmpty);
    expect(executed, isEmpty);
  });

  test('V06 限制鱼获不影响已明确委托的保存点画面', () async {
    await run('看看山谷3D，先别查鱼获', hint: game);
    expect(device.requests, 1);
    expect(executed, isEmpty);
    expect(writers.last.messages, contains(_picture));
  });

  for (final variant in ['both', 'no view', 'no summary', 'no room']) {
    test('V07 独立取山谷画面和模型对谈摘要 $variant', () async {
      if (variant != 'no room') await seedRoom(archived: variant != 'no summary');
      if (variant == 'no view') await vision.disable();
      await run(_both);
      final last = writers.last.messages;
      expect(device.requests, variant == 'no view' ? 0 : 1);
      expect(last, variant == 'no view' ? isNot(contains(_picture)) : contains(_picture));
      expect(
        last,
        variant == 'no summary' || variant == 'no room' ? isNot(contains(_summary)) : contains(_summary),
      );
      expect(executed, contains('room_history.search'));
      expect(executed, everyElement(isIn(['room_history.search', 'room_history.read'])));
      if (variant == 'no summary') expect(last, contains('暂无归档摘要'));
      if (variant == 'both') {
        final trace = jsonEncode(await TurnRecallTrace.read(await db.database));
        expect(trace, contains(_summary));
        expect(trace, isNot(contains(_picture)));
        expect(trace, isNot(contains(_secret)));
      }
    });
  }

  for (final extra in ['顺便查模型对谈的摘要，再查沉浸房间的原话', '顺便查沉浸房间的原话，再查模型对谈的摘要', '顺便查模型对谈的摘要，原话不需要']) {
    test('V07 限定模型对谈摘要，不因其他分句误给逐字稿 $extra', () async {
      await seedRoom(archived: false);
      const story = '剧中台词I7341';
      final immersive = ImmersiveRoomRepository(db);
      final room = await immersive.createRoom(title: '夏日花园', openingScene: '河岸', inheritCurrentChat: false);
      await (await db.database).insert('immersive_messages', {
        'id': 'fiction',
        'room_id': room.id,
        'role': 'user',
        'content': story,
        'reasoning_content': '',
        'created_at': DateTime.now().millisecondsSinceEpoch,
      });
      await immersive.endRoomLocally(room.id);
      await run('看看山谷3D，$extra');
      expect(writers.last.messages, extra.contains('沉浸') ? contains(story) : isNot(contains(story)));
      expect(writers.last.messages, contains('暂无归档摘要'));
      expect(writers.last.messages, contains(_picture));
      expect(executed, contains('room_history.read'));
    });
  }

  test('V07 拒绝查对谈不取消看图，也不读取目录', () async {
    await seedRoom();
    await run('看看山谷3D，别查模型对谈的摘要');
    expect(device.requests, 1);
    expect(writers.last.messages, contains(_picture));
    expect(writers.last.messages, isNot(contains(_summary)));
    expect(executed, isEmpty);
  });

  test('V07 拒绝画面仍能查摘要', () async {
    await seedRoom();
    await run('这次不取山谷画面，帮我查模型对谈的摘要');
    expect(device.requests, 0);
    expect(writers.last.messages, contains(_summary));
    expect(executed, contains('room_history.read'));
  });

  for (final overreach in [false, true]) {
    test('V07 多房间需真实句柄，禁止越权请求原文 $overreach', () async {
      await seedRoom();
      await seedRoom(id: 'other');
      await run(_both, overreach: overreach);
      final selects = plans.where((p) => p.menu.contains('room_history_read'));
      expect(selects, isNotEmpty);
      for (final req in selects) {
        expect(req.menu, {'room_history_read'});
        expect(req.messages, isNot(contains('看看山谷')));
      }
      expect(writers.last.messages, contains(_picture));
      expect(executed.contains('room_history.read'), !overreach);
      if (!overreach) expect(writers.last.messages, contains(_summary));
    });
  }

  test('V08 聊天里找诗，没有授权工作区、生图、控制游戏或看私图', () async {
    await db.insertMessage(
      ChatMessage(
        id: 'prior',
        role: 'assistant',
        content: '上次写的诗是：桥上清风S778',
        createdAt: DateTime.now().subtract(const Duration(days: 40)),
      ),
    );
    await run('山谷画面很好看，帮我找上次写的诗');
    final search = plans.firstWhere((p) => p.menu.contains('chat_history_search'));
    expect(search.menu, {'chat_history_search'});
    expect(search.messages, isNot(contains('山谷画面很好看')));
    expect(executed, unorderedEquals(['chat_history.search', 'chat_history.read']));
    expect(writers.last.messages, contains('桥上清风S778'));
    expect(device.requests, 0);
  });

  test('V08 决定看图前后都不向普通历史选择器提供私有结果', () async {
    await run('看看山谷3D，帮我找上次写的诗');
    expect(device.requests, 1);
    final request = plans.singleWhere((p) => p.menu.contains('chat_history_search'));
    expect(request.menu, {'chat_history_search'});
    expect(request.messages, isNot(contains('山谷3D')));
    expect(questions.single, isNot(contains('诗')));
    expect(writers.last.messages, contains(_picture));
  });

  for (final (request, lookup, body) in [
    ('顺便读$_file', true, true),
    ('请读「$_file」，如果有错再告诉我', true, true),
    ('如果方便，请读$_file', true, true),
    ('等我同意了再读$_file', false, false),
    ('查一下$_file还在吗', true, false),
    ('我读过$_file', false, false),
  ]) {
    test('V08 区别报告的正文委托、确认存在和提及 $request', () async {
      final workspace = await CommissionWorkspace.open();
      await File('${workspace.directory!.path}/$_file').writeAsString(_report);
      await run('看看山谷3D，$request');
      expect(executed, [if (lookup) 'workspace.lookup']);
      expect(device.requests, 1);
      final finalText = writers.last.messages;
      expect(finalText, contains(_picture));
      expect(finalText, body ? contains(_report) : isNot(contains(_report)));
      if (lookup && !body) {
        final evidence = (jsonDecode(finalText) as List).where(
          (m) => m['role'] == 'system' && m['content'].toString().contains(_file),
        );
        expect(evidence, isNotEmpty);
      }
    });
  }

  test('V11 第二通道失败转第一通道，复用有效摘要且不重复识图', () async {
    await seedRoom();
    await run(_both, failSecond: true);
    expect(writers.first.host, 'relay.invalid');
    expect(writers.last.host, isNot('relay.invalid'));
    for (final request in writers) {
      expect(request.messages, allOf(contains(_summary), contains(_picture)));
    }
    expect(device.requests, 1);
  });

  test('V11 第一通道已降为可选工具禁用，明确画面请求仍有独立入口', () async {
    await run(_attempt, hint: none, rejectOptional: true);
    expect(device.requests, 1);
    expect(writers.last.messages, contains(_picture));
  });

  test('V12 识图过程中撤权，失效画面不影响独立的摘要', () async {
    await seedRoom();
    device.during = vision.disable;
    await run(_both);
    expect(device.requests, 1);
    expect(writers.last.messages, contains(_summary));
    expect(writers.last.messages, isNot(contains(_picture)));
  });

  test('V12 含山谷私有结果的正文提交前撤权，禁止落库', () async {
    await seedRoom();
    await run(_both, revokeWhileWriting: true);
    expect(writers, hasLength(1));
    expect(writers.single.messages, contains(_picture));
    expect(device.requests, 1);
  });

  test('V15 闲聊可直接回复，不调用规划', () async {
    await run('今天风挺舒服的', hint: none);
    expect(plans, isEmpty);
    expect(writers, hasLength(1));
    expect(device.events, isEmpty);
    expect(executed, isEmpty);
  });
}
