import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_runner.dart';
import 'package:ai_companion_localfirst/core/agent/commission_workspace.dart';
import 'package:ai_companion_localfirst/core/agent/semantic_tool_route.dart';
import 'package:ai_companion_localfirst/core/agent/turn_task_intent.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/durable_generation_runner.dart';
import 'package:ai_companion_localfirst/core/ai/jev_decision_gateway.dart';
import 'package:ai_companion_localfirst/core/ai/nsfw_context_router.dart';
import 'package:ai_companion_localfirst/core/ai/playful_self_judge.dart';
import 'package:ai_companion_localfirst/core/ai/prompt_builder.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/conversation_source_store.dart';
import 'package:ai_companion_localfirst/core/memory/local_semantic_index.dart';
import 'package:ai_companion_localfirst/core/memory/turn_recall_trace.dart';
import 'package:ai_companion_localfirst/core/models/memory_item.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/desire_state.dart';
import 'package:ai_companion_localfirst/core/models/thought.dart';
import 'package:ai_companion_localfirst/core/phone/simulated_phone_repository.dart';
import 'package:ai_companion_localfirst/core/platform/android_bridge.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _SearchProbe extends LocalSemanticIndex {
  int calls = 0;

  @override
  Future<Map<String, double>> search(
    String query,
    List<MemoryItem> items, {
    void Function(SemanticQueryTiming)? onTiming,
    Duration? queryBudget,
  }) async {
    calls++;
    return {};
  }
}

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  const none = SemanticToolRoute(available: true);
  const unavailable = SemanticToolRoute();
  const phoneHint = SemanticToolRoute(
    kind: 'phone',
    available: true,
    singleRead: true,
    phoneSection: 'diary',
  );
  const wrong = SemanticToolRoute(kind: 'memory', available: true, singleRead: true);
  const decline = '不要检索我的长期记忆，只聊紫藤花架';
  const memoryCode = 'WISTERIA-LTM-7788';
  const thoughtCode = 'RECALL-THOUGHT-102';
  const recentCode = 'RECENT-813';
  const oldCode = 'OLD-CHAT-337';
  const diaryCode = 'DIARY-4841';
  const noteCode = 'NOTES-9003';
  for (final (question, route, allow, second) in const [
    (decline, none, false, false),
    ('请读报告-春游.md，如果有错再告诉我', none, true, false),
    ('如果方便，请读报告-春游.md', unavailable, true, false),
    ('如果我明天同意，再读报告-春游.md', none, true, false),
    (decline, wrong, false, true),
    (decline, unavailable, false, false),
    ('不要检索我的长期记忆，只解释一下长期记忆检索是怎么工作的', wrong, false, false),
    ('不要检索我的长期记忆，还是查一下长期记忆里的紫藤花架吧', none, true, false),
    ('别翻旧聊天，聊聊紫藤花架', none, true, false),
    ('还记得紫藤花架吗', none, true, false),
    ('这次不要查你的日记，只解释什么是日记', unavailable, true, false),
    ('不看日记，读一下便签', unavailable, true, false),
    ('这次不要查你的日记，只解释什么是日记', phoneHint, true, false),
    ('不看日记，读一下便签', phoneHint, true, false),
    ('不看日记，读一下便签里的清晨', phoneHint, true, false),
  ]) {
    test('R30.2 $question / ${route.kind} available=${route.available}', () async {
      final root = await Directory.systemTemp.createTemp('read-route-');
      final previousPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(root.path);
      const channel = MethodChannel('ai_companion/system');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (_) async => null);
      addTearDown(() async {
        messenger.setMockMethodCallHandler(channel, null);
        PathProviderPlatform.instance = previousPaths;
        await root.delete(recursive: true);
      });
      final queries = <String>[];
      // Test-only SQL observer. No global logger or production instrumentation.
      // ignore: experimental_member_use
      final logged = SqfliteDatabaseFactoryLogger(
        databaseFactoryFfi,
        options: SqfliteLoggerOptions(
          log: (event) {
            if (event is SqfliteLoggerSqlEvent &&
                RegExp(r'\bmemory_items\b', caseSensitive: false).hasMatch(event.sql)) {
              queries.add(event.sql);
            }
          },
        ),
      );
      final index = _SearchProbe();
      final db = await AppDatabase.createForTesting(logged, index: index);
      addTearDown(db.closeForTesting);
      FlutterSecureStorage.setMockInitialValues({
        'deepseek_api_key': 'fixture',
        'chat_api_provider': second ? 'aiwangyou_gemini' : 'deepseek',
        if (second) ...{
          'aiwangyou_gemini_api_key': 'fixture-second',
          'aiwangyou_final_reply_endpoint': 'https://relay.invalid/v1/chat/completions',
          'aiwangyou_final_reply_model': 'fixture-second',
        },
      });
      final secure = SecureConfig.forTesting(const FlutterSecureStorage());
      final menus = <List<String>>[];
      final texts = <String>[];
      final hosts = <String>[];
      await db.setSetting(SimulatedPhoneRepository.enabledKey, '1');
      for (final kind in ['diary', 'note']) {
        await db.setSetting(
          kind == 'diary' ? 'simulated_phone_diary_json' : 'simulated_phone_notes_json',
          jsonEncode([
            SimulatedPhoneEntry(
              id: kind,
              kind: kind,
              title: '清晨',
              body: kind == 'diary' ? diaryCode : noteCode,
              localDay: '2027-01-02',
              createdAt: DateTime.now(),
              provenance: 'self_written',
              state: 'active',
            ).toJson(),
          ]),
        );
      }
      final stamp = DateTime.now().subtract(const Duration(minutes: 2));
      await db.insertMessage(
        ChatMessage(
          id: 'old',
          role: 'user',
          content: '紫藤花架 $oldCode',
          createdAt: stamp.subtract(const Duration(days: 7)),
        ),
      );
      // The old line falls outside the recent window even though it matches.
      for (var i = 0; i < 65; i++) {
        await db.insertMessage(
          ChatMessage(
            id: 'near$i',
            role: 'user',
            content: i == 64 ? recentCode : '早呀',
            createdAt: stamp.add(Duration(seconds: i)),
          ),
        );
      }
      await db.insertMemory(
        kind: 'shared_experience',
        content: '我们一起在花园设计了紫藤花架，编号是$memoryCode',
        importance: .9,
      );
      final sql = await db.database;
      final id = (await sql.query('memory_items', columns: ['id'])).single['id'] as String;
      await db.upsertThought(
        text: '紫藤花架 $thoughtCode',
        drive: DriveKey.curiosity,
        kind: 'reflection',
        strength: .98,
        source: 'self_drive/memory:$id',
      );

      if (question.contains('春游.md')) {
        final workspace = await CommissionWorkspace.open();
        await workspace.write('报告-春游.md', 'REPORT589');
      }
      final revoke = question.endsWith('清晨');
      var switched = false;
      var usedPhone = false;
      final sections = <String>[];
      final client = DeepSeekClient(
        secureConfig: secure,
        client: MockClient((_) async => http.Response('{}', 503)),
        streamClientFactory: () => MockClient((request) async {
          final body = jsonDecode(request.body) as Map;
          final names = [
            for (final tool in body['tools'] as List? ?? const []) tool['function']['name'] as String,
          ];
          if (names.isNotEmpty) menus.add(names);
          texts.add(jsonEncode(body['messages']));
          hosts.add(request.url.host);
          if (revoke && texts.last.contains(noteCode)) {
            expect(switched, isFalse, reason: '撤权后旧正文不得再次发送');
            switched = true;
            final phone = SimulatedPhoneRepository(db);
            await phone.setEnabled(false);
            await phone.setEnabled(true);
          }
          final helper =
              names.isEmpty && (body.containsKey('max_tokens') || body.containsKey('max_completion_tokens'));
          final readNote = !usedPhone && question.contains('便签') && names.contains('phone_read');
          if (readNote) {
            usedPhone = true;
            final schema = (body['tools'] as List).firstWhere(
              (d) => d['function']['name'] == 'phone_read',
            )['function'];
            sections.addAll((schema['parameters']['properties']['section']['enum'] as List).cast<String>());
          }
          final delta = readNote
              ? {
                  'tool_calls': [
                    {
                      'index': 0,
                      'id': 'note',
                      'type': 'function',
                      'function': {
                        'name': 'phone_read',
                        'arguments': jsonEncode({'section': 'note'}),
                      },
                    },
                  ],
                }
              : {'content': helper ? '{}' : '「好呀。」'};
          final frame = jsonEncode({
            'choices': [
              {'delta': delta, 'finish_reason': readNote ? 'tool_calls' : 'stop'},
            ],
          });
          return http.Response.bytes(
            utf8.encode('data: $frame\n\ndata: [DONE]\n\n'),
            200,
            headers: {'content-type': 'text/event-stream; charset=utf-8'},
          );
        }),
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
      await db.tryAcquireLocalLease('chat_turn_lease');
      addTearDown(() async {
        await db.releaseLocalLease('chat_turn_lease');
      });

      final now = DateTime.now();
      final job = await db.createGenerationTurn(
        user: ChatMessage(id: 'u', role: 'user', content: question, createdAt: now),
        assistantMessageId: 'a',
        model: 'fixture-first',
        reasoningEffort: 'high',
      );
      final source = (await ConversationSourceStore.captureMessage(await db.database, 'u'))!;
      final identity = {'turn_id': 'u', 'source_key': '${source.contentHash}:${source.revision}'};
      await db.setSettingsAtomically({
        'nsfw_route_turn_id': 'u',
        'nsfw_route_source_key_v2': identity['source_key']!,
        'route_tool_intent_v1': jsonEncode({...identity, 'route': route.toJson()}),
        'route_task_intent_v1': jsonEncode({
          ...identity,
          'intent': const TurnTaskIntent(available: true).toJson(),
        }),
      });
      final offline = JevDecisionGateway(enabledReader: () async => false);
      queries.clear();
      index.calls = 0;
      final result = await DurableGenerationRunner(
        db: db,
        client: client,
        secureConfig: secure,
        nsfwRouter: NsfwContextRouter(db: db, client: client, jevGateway: offline),
        selfJudge: PlayfulSelfJudge(
          client: client,
          jevGateway: offline,
          fallbackClassifier: (_, _) async => null,
        ),
      ).run(job).timeout(const Duration(seconds: 25));
      if (revoke) {
        expect(switched, isTrue);
        expect(result.error.toString(), contains('读取授权'));
        expect(result.status, isNot('completed'));
        expect(await sql.query('messages', where: "id='a'"), isEmpty);
        return;
      }
      expect(result.status, 'completed', reason: result.error?.toString());

      final beforeStats = queries.toList();
      final item = (await sql.query('memory_items', where: 'id=?', whereArgs: [id])).single;
      final evidence = jsonEncode(await TurnRecallTrace.read(sql));
      expect(texts, isNotEmpty);
      expect(texts.last, contains(recentCode));
      if (!allow) {
        expect(
          texts.every((m) => !m.contains(memoryCode) && !m.contains(thoughtCode) && !m.contains(oldCode)),
          isTrue,
        );
        expect(menus.expand((m) => m), isNot(contains('memory_search')));
        expect(evidence, isNot(contains(memoryCode)));
        expect(item['recall_count'], 0);
        expect(beforeStats, isEmpty);
        expect(item['last_recalled_at'] ?? 0, 0);
        // Stale data passed by a caller must not be able to reopen a refusal.
        queries.clear();
        const originalOnly = '不要检索长期记忆，查昨天的聊天记录';
        final runner = AgentToolRunner(db: db, android: AndroidBridge.instance);
        for (final tool in ['chat_history.search', 'chat_history.read']) {
          final results = await runner.runPlan(
            AgentToolPlan(
              calls: [
                AgentToolCall(toolId: tool, reasonTag: 'test', arguments: {'memory_id': id}),
              ],
            ),
            latestUserText: originalOnly,
            userMessageId: 'u',
          );
          expect(results.single.status, AgentToolStatus.blocked);
        }
        final prebuilt = await PromptBuilder(db).buildChatPrompt(
          latestUserText: originalOnly,
          retrievalQuery: '紫藤花架',
          recent: [ChatMessage(id: 'u', role: 'user', content: question, createdAt: now)],
          desire: await db.loadDesire(),
          thoughts: [
            CompanionThought(
              id: 't',
              text: thoughtCode,
              driveKey: 'curiosity',
              kind: 'reflection',
              strength: .95,
              source: 'self_drive/memory:$id',
              bornAt: now,
              updatedAt: now,
            ),
          ],
          agentToolResults: [
            for (final tool in ['memory.search', 'chat_history.read'])
              AgentToolResult(
                toolId: tool,
                status: AgentToolStatus.succeeded,
                displayText: 'ok',
                promptData: memoryCode,
                fromMemoryEvidence: tool == 'chat_history.read',
              ),
          ],
        );
        expect(jsonEncode(prebuilt.messages), isNot(contains(memoryCode)));
        expect(jsonEncode(prebuilt.messages), isNot(contains(thoughtCode)));
        expect(queries, isEmpty);
        expect(index.calls, 0);
      } else if (question.contains('紫藤')) {
        expect(texts.last, contains(memoryCode));
        expect(beforeStats, isNotEmpty);
        expect(index.calls, greaterThan(0));
        expect(item['recall_count'], 1);
        if (question.contains('别翻')) expect(texts.last, isNot(contains(oldCode)));
      }
      if (second) expect(hosts, contains('relay.invalid'));
      if (question.contains('春游.md')) {
        final nowAllowed = !question.contains('明天');
        expect(texts.last.contains('REPORT589'), nowAllowed);
        final reads = await sql.query('agent_tool_outcomes', where: "tool_id='workspace.lookup'");
        expect(reads, hasLength(nowAllowed ? 1 : 0));
      }
      if (question.contains('日记')) {
        expect(texts.any((m) => m.contains(diaryCode)), isFalse);
        if (question.contains('便签')) {
          if (route.available) {
            expect(usedPhone, isTrue);
            expect(sections, contains('note'));
            expect(sections, isNot(contains('diary')));
          }
          expect(texts.last.contains(noteCode), isTrue);
        } else {
          expect(
            await sql.query('agent_tool_outcomes', where: "tool_id IN ('phone.read','phone.search')"),
            isEmpty,
          );
        }
      }
    });
  }
}
