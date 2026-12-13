import 'dart:convert';

import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_planner.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_registry.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_runner.dart';
import 'package:ai_companion_localfirst/core/agent/fishbowl_tools.dart';
import 'package:ai_companion_localfirst/core/agent/island_private_agent.dart';
import 'package:ai_companion_localfirst/core/agent/on_demand_agent_entry.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_chat.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_coin_ledger.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/platform/android_bridge.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase app;
  late Database db;
  late AgentToolRunner runner;
  late String nonce;
  late IslandService service;
  late DateTime now;
  late List<http.Request> requests;
  late List<AgentToolResult> outcomes;
  late List<List<Map<String, Object?>>> shapes;
  late List<AgentToolActivity> activity;
  late List<String> passes;
  late int extraStatus;
  late IslandPrivateAgent session;
  int count(String key) =>
      requests.where((r) => r.url.pathSegments.last == key).length;
  DeepSeekToolCall call(
    String name,
    String op, {
    Map<String, Object?> args = const {},
    String? id,
  }) => DeepSeekToolCall(
    id: id ?? name,
    name: 'fishbowl_$name',
    arguments: jsonEncode({'op': op, ...args}),
  );
  Future<String?> chat(
    String user,
    List<List<DeepSeekToolCall>> steps, {
    String id = 'owner',
    List<String> recent = const ['我在鱼缸岛上。'],
    bool allow = true,
    DateTime? at,
    Future<void> Function()? afterPlan,
  }) async {
    session = IslandPrivateAgent(
      service: service,
      user: user,
      recent: recent,
      messageId: id,
      messageAt: at ?? now,
      cancelled: () async => false,
      routed: false,
      allowWrites: allow,
      restoreEpoch: 'e',
      sprite: IslandSprites.intent(user),
    );
    return session.run(
      rounds: 20,
      calls: 40,
      plan: (messages, tools) async {
        shapes.add(tools);
        passes.add(jsonEncode(messages));
        await afterPlan?.call();
        return (
          reasoning: '',
          calls: steps.isEmpty ? <DeepSeekToolCall>[] : steps.removeAt(0),
        );
      },
      execute: (task, execute) async {
        final res = await runner.runPlan(
          task,
          userMessageId: id,
          eventScopeId: 'job_${id}',
          latestUserText: user,
          onActivity: activity.add,
          privateIslandExecutor: execute,
          callIndexOffset: outcomes.length,
        );
        outcomes.addAll(res);
        return res;
      },
    );
  }

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    app = await AppDatabase.createForTesting(databaseFactoryFfi);
    runner = AgentToolRunner(db: app, android: AndroidBridge.instance);
    requests = [];
    outcomes = [];
    shapes = [];
    activity = [];
    passes = [];
    extraStatus = 200;
    now = DateTime.utc(2026, 12, 12, 10);
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 7,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    String? token;
    service = IslandService(
      clock: () => now,
      store: IslandStore(open: () async => db),
      readCredential: () async => token,
      writeCredential: (s) async {
        token = s;
      },
      eraseCredential: () async {
        token = null;
      },
      decide:
          ({
            required messages,
            required lane,
            required cancelled,
            window,
            fixedHigh = false,
          }) async {
            throw StateError('No second chat planner may run');
          },
      client: IslandClient(
        open: () => MockClient((r) async {
          requests.add(r);
          final path = r.url.pathSegments.last;
          if (path == 'week' && extraStatus != 200)
            return http.Response('{"error":"TOWN_OFF"}', extraStatus);
          final body = switch (path) {
            'status' => {
              'fish_id': 'f1',
              'outside_state': 'ready',
              'town_name': '丶浅浅',
              'piggy_yuan': '1.50',
              'isle': {'open': true, 'here': true},
            },
            'static' => {
              'version': 'abc123',
              'blocks': {
                'rules': ['先问好'],
                'verbs': '散步',
              },
            },
            'agency' => {'ok': true},
            'paint_look' => {
              'ok': true,
              'fish_id': 'f1',
              'works': [
                {
                  'work_id': 'w_1',
                  'title': '沙滩散步',
                  'price_coin': 12,
                  'buy': {'work_id': 'w_1'},
                },
              ],
            },
            'paint_buy' => {
              'ok': true,
              'work_id': 'w_1',
              'spent_coin': 12,
              'state': 'done',
            },
            'spending' => {'fish_id': 'f1', 'today': '0.00', 'currency': 'CNY'},

            'look' => {
              'ok': true,
              'text': jsonDecode(r.body)['read']['topic'] == '我的'
                  ? '位置在民宿'
                  : '镜湖 B-0421',
            },
            'receipts' => {'receipts': []},
            'week' => {
              'trips': ['镜湖'],
            },
            'bonds' => {
              'friends': [
                {'name': '浅浅', 'fish_id': 'f2'},
              ],
            },
            'jingyu' => {'text': '天气不错'},
            'album' => {'photos': []},
            _ => throw StateError(path),
          };
          return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
        }),
      ),
    );
    await service.bind('fbo_example');
    nonce = (await service.current())!['binding'] as String;
    await service.enable(nonce, true);
    await service.setAutonomous(nonce, true);
    requests.clear();
  });
  tearDown(() async {
    await app.closeForTesting();
    await db.close();
  });

  test(
    'gallery lookup never commits inferred purchases, even in a follow-up tool call',
    () async {
      final data = await chat('鱼缸岛画廊有哪些成品画？', [
        [call('media', '画廊')],
        [
          call('media', 'buy_art', args: {'work_id': 'w_1'}),
        ],
      ]);
      expect(count('paint_look'), 1);
      expect(count('paint_buy'), 0);
      expect(data, contains('沙滩散步'));
    },
  );
  test(
    'an explicit work in owner chat is rechecked before a single purchase',
    () async {
      await IslandCoinLedger.sync(db, 'f1', now, {
        'coinBalance': '100',
        'coinRate': '0.01',
      });
      final result = await chat('鱼缸岛，买下成品画《沙滩散步》', [
        [
          call('media', 'buy_art', args: {'work_id': 'w_1'}),
        ],
        [
          call('media', 'buy_art', args: {'work_id': 'w_1'}),
        ],
      ]);
      expect(count('paint_look'), 1, reason: result);
      expect(count('paint_buy'), 1, reason: result);
      expect(count('photo'), 0);
      expect(result, contains('受理成品画订单'));
    },
  );

  test(
    'nine real tools are isolated from ordinary requests and untrusted native calls',
    () async {
      final ids = FishbowlTools.definitions.map((d) => d.id).toSet();
      expect(ids, hasLength(9));
      for (final d in FishbowlTools.definitions) {
        expect(AgentToolRegistry.byId(d.id), same(d));
        expect(d.autonomousAvailable, isFalse);
        expect(
          AgentToolPlanner.nativeNameForToolId(d.id),
          FishbowlTools.native(d.id),
        );
      }
      expect(
        (const OnDemandAgentEntry('核实', {
          'system',
        })).toolIds().intersection(ids),
        isEmpty,
      );
      expect(
        jsonEncode(AgentToolPlanner.nativeToolDefinitionsFor('今天你真可爱')),
        isNot(contains('fishbowl')),
      );
      final native = [call('status', '我的')];
      expect(AgentToolPlanner.fromNativeToolCalls(native).isEmpty, isTrue);
      final task = AgentToolPlanner.fromNativeToolCalls(
        native,
        islandStageToolIds: ids,
      );
      expect(task.calls.single.toolId, 'fishbowl.status');
      expect(
        (await runner.runPlan(
          task,
          userMessageId: 'x',
          latestUserText: '查鱼缸岛',
        )).single.status,
        AgentToolStatus.blocked,
      );
      expect(
        AgentToolPlanner.fromNativeToolCalls(
          native,
          islandStageToolIds: ids,
          origin: AgentToolOrigin.autonomous,
        ).isEmpty,
        isTrue,
      );
      expect(await chat('今天心情不错', [], recent: []), isNull);
      expect(shapes, isEmpty);
      expect(requests, isEmpty);
    },
  );
  test(
    'actual private lookup feeds the next native call, then one request and no fictitious arrival',
    () async {
      final facts = await chat('弄好了，你上鱼缸岛出门看看', [
        [call('status', '我的'), call('explore', '玩的')],
        [
          call('outing', 'go', args: {'plan': '出门随便逛逛'}),
        ],
        [call('outing', 'go')],
      ]);
      expect(shapes.first, hasLength(9));
      expect(passes, hasLength(2));
      expect(passes.last, contains('民宿'));
      expect(passes.last, contains('镜湖'));
      expect(passes.last, isNot(contains('fbo_example')));
      expect(outcomes.map((r) => r.toolId), [
        'fishbowl.status',
        'fishbowl.explore',
        'fishbowl.outing',
      ]);
      expect(
        activity.where((a) => a.status == AgentToolStatus.running),
        hasLength(3),
      );
      expect(
        await app.getSetting('agent_tool_user_turn_last_tool'),
        'fishbowl.outing',
      );
      expect(outcomes.last.status, AgentToolStatus.succeeded);
      expect(outcomes.last.goalSatisfied, isFalse);
      expect(count('agency'), 1);
      expect(count('act'), 0);
      expect(facts, contains('申请'));
      expect(session.ungrounded('我已经到了镜湖啦'), isTrue);
      expect(session.ungrounded('我想去看看镜湖，在等岛上叫我呢'), isFalse);
      expect(
        await chat('再试试，出门逛逛', [
          [call('activity', 'go')],
        ]),
        contains('不重复'),
      );
      expect(count('agency'), 1);
    },
  );
  test(
    'questions about available actions and correction use real lookups without replay',
    () async {
      final capabilities = await chat('你能调用哪些鱼缸岛工具？', []);
      for (final tool in FishbowlTools.definitions) {
        expect(capabilities, contains(tool.id));
      }
      expect(shapes, isEmpty);
      final data = await chat('我看你在岛上根本没有动，一直在家里没出门', [
        [call('outing', 'go')],
      ]);
      expect(data, contains('民宿'));
      expect(count('receipts'), 1);
      expect(count('agency') + count('act'), 0);
      expect(shapes, isEmpty);
    },
  );
  test(
    'attempt to smuggle a second operation, stale aliases and private lines do not execute',
    () async {
      await chat('去鱼缸岛逛逛', [
        [
          call(
            'outing',
            'go',
            args: {
              'world': {'do': 'walk'},
            },
          ),
        ],
      ]);
      expect(outcomes.last.status, AgentToolStatus.blocked);
      await chat(
        '请发条鲸遇动态',
        [
          [
            call('jingyu', 'post', args: {'text': '昨天的快递还没到'}),
          ],
        ],
        id: 'post',
        recent: ['用户：昨天的快递还没到'],
      );
      expect(outcomes.last.status, AgentToolStatus.blocked);
      await chat('假如我让你去鱼缸岛出门看看', [
        [call('outing', 'go')],
      ], id: 'example');
      await chat(
        '鱼缸岛出门看看',
        [
          [call('outing', 'go')],
        ],
        id: 'old',
        at: now.subtract(const Duration(hours: 2)),
      );
      await chat(
        '鱼缸岛出门看看',
        [
          [call('outing', 'go')],
        ],
        id: 'edited',
        allow: false,
      );
      await chat(
        '鱼缸岛出门看看',
        [
          [call('outing', 'go')],
        ],
        id: 'disabled',
        afterPlan: () async => service.enable(nonce, false),
      );
      expect(count('agency') + count('act') + count('jingyu'), 0);
      shapes.clear();
      await chat('鱼缸岛出门看看', []);
      expect(shapes, isEmpty);
    },
  );
  test(
    'actual read-only capability families and day search require no writes',
    () async {
      await db.insert('receipts', {
        'fish': 'f1',
        'rid': 'r',
        'at': now.millisecondsSinceEpoch,
        'label': '已完成',
        'action': '漫步',
        'detail': '栈桥遇见白鹭',
        'spent': '',
      });
      for (final pair in [
        ('guide', '指南'),
        ('friends', '朋友'),
        ('jingyu', '鲸遇'),
        ('media', '相册'),
        ('status', '余额'),
        ('itinerary', '本机行程'),
      ]) {
        final data = await chat('查一下鱼缸岛的资料', [
          [call(pair.$1, pair.$2)],
        ]);
        expect(outcomes.last.succeeded, isTrue, reason: '$pair $data');
        if (pair.$2 == '本机行程') expect(data, contains('白鹭'));
        if (pair.$2 == '余额') expect(data, contains('1.50'));
      }
      expect(count('agency') + count('act'), 0);
    },
  );
  test(
    'DSH extras semantics distinguish 503 from missing, refresh on version or reconnect',
    () async {
      final epoch = (await service.current())!['epoch'] as int;
      Future<String> read() =>
          service.privateIslandRead(nonce, epoch, '一周', {});
      extraStatus = 503;
      await expectLater(read(), throwsA(isA<IslandError>()));
      extraStatus = 404;
      await expectLater(read(), throwsA(isA<IslandError>()));
      extraStatus = 200;
      await expectLater(read(), throwsA(isA<IslandError>()));
      expect(count('week'), 2);
      now = now.add(const Duration(minutes: 11));
      final replies = await Future.wait([read(), read()]);
      expect(replies.every((r) => r.contains('镜湖')), isTrue);
      expect(count('week'), 3);
      await read();
      expect(count('week'), 3);
      service.invalidateIslandExtras();
      await read();
      expect(count('week'), 4);
      await service.privateIslandRead(nonce, epoch, '我的', {});
      await service.privateIslandRead(nonce, epoch, '我的', {});
      expect(count('look'), 2);
    },
  );
  test(
    'owner can discover the actual island toolbox without a forced round',
    () async {
      for (final question in ['你能在岛上做什么？', '鱼缸岛有什么可以调用的？', '鱼缸岛有什么工具？']) {
        expect(IslandChat.direct(question, [], false), isTrue);
        final result = await chat(question, [], recent: []);
        expect(result, contains('fishbowl.itinerary'));
        expect(result, contains('fishbowl.activity'));
        expect(session.ungrounded('我已经到达了镜湖'), isTrue);
      }
      expect(requests, isEmpty);
      expect(shapes, isEmpty);
    },
  );
  test(
    'dangerous, ambiguous, cancelled or inactive private plans cannot announce acceptance',
    () async {
      await chat('鱼缸岛去买地盖楼', [
        [
          call('outing', 'go', args: {'plan': '买地'}),
        ],
      ]);
      expect(session.ungrounded('我已经申请了！'), isTrue);
      expect(session.ungrounded('我已经出发了'), isTrue);
      expect(session.verifiedBody('我已提交'), isNot(contains('我已提交')));
      await chat('请去岛上出门逛逛', [
        [call('outing', 'go', id: 'same'), call('status', '我的', id: 'same')],
      ], id: 'conflict');
      expect(count('agency'), 0);
      await service.setAutonomous(nonce, false);
      await chat('请去鱼缸岛出门看看', [
        [call('outing', 'go')],
      ], id: 'paused');
      expect(jsonEncode(shapes.last), isNot(contains('fishbowl_outing')));
      expect(jsonEncode(shapes.last), isNot(contains('"paint"')));
      expect(count('agency') + count('act'), 0);
      expect(session.ungrounded('我已经申请了岛上回合'), isTrue);
    },
  );
  test('lookup consumption is delayed until owner reply commits', () async {
    await chat('上鱼缸岛出门看看', [
      [
        call('outing', 'go', args: {'plan': '出门逛逛'}),
      ],
    ]);
    await db.update('island_wishes', {
      'phase': 'closed',
      'result_at': now.millisecondsSinceEpoch,
      'result': '已到达镜湖',
      'report': 'pending',
    });
    final data = await chat('你到哪了', [], id: 'check');
    expect(data, contains('已到达镜湖'));
    expect(data, isNot(contains('go_')));
    expect((await db.query('island_wishes')).single['report'], 'pending');
    expect(session.ungrounded('我已经到达了镜湖'), isFalse);
    expect(session.ungrounded('我已出发了'), isFalse);
    expect(session.ungrounded('我已下单'), isTrue);
    await session.committed();
    expect((await db.query('island_wishes')).single['report'], 'sent');
  });
  test(
    'capability questions stay read-only even with a mistaken write call',
    () async {
      const examples = <String, (String, String)>{
        '鱼缸岛什么时候可以上岛？': ('outing', 'go'),
        '你在鱼缸岛能给朋友发私信吗？': ('friends', 'phone'),
        '鱼缸岛现在可以拍艺术照吗？': ('media', 'art'),
        '鱼缸岛何时开放打工': ('activity', 'go'),
        '在岛上能否打工': ('activity', 'go'),
        '岛上能不能给朋友发私信': ('friends', 'phone'),
        '可不可以在岛上发动态': ('jingyu', 'post'),
        '鱼缸岛是否支持拍一张合照': ('media', 'photo'),
      };
      for (final example in examples.entries) {
        expect(islandOwnerReadOnly(example.key), isTrue, reason: example.key);
        await chat(example.key, [
          [call(example.value.$1, example.value.$2)],
        ], id: example.key);
        final defs = jsonEncode(shapes.last);
        expect(defs, isNot(contains('fishbowl_outing')));
        expect(defs, isNot(contains('"art"')));
        expect(defs, isNot(contains('"phone"')));
        expect(session.ungrounded('我已经提交了'), isTrue);
      }
      await IslandChat.answer(
        examples.keys.first,
        [],
        routed: true,
        service: service,
        userMessageId: 'direct',
        userAt: now,
        cancelled: () async => false,
        requestedPlan: {'action': 'go', 'plan': '出门逛逛'},
      );
      await service.islandSocial(
        nonce,
        'phone',
        {'to': '浅浅', 'text': '问好'},
        'direct',
        userText: '你在鱼缸岛能给朋友发私信吗？',
        cancelled: () async => false,
      );
      expect(
        await service.requestIslandMedia(
          nonce,
          'art',
          'direct',
          {'kind': 'art'},
          ownerRequest: '鱼缸岛现在可以拍艺术照吗？',
          cancelled: () async => false,
        ),
        contains('未提交'),
      );
      expect(await db.query('island_private_effects'), isEmpty);
      expect(requests, isEmpty);
      expect(islandOwnerReadOnly('帮我现在去鱼缸岛打工吧'), isFalse);
      await chat('帮我现在去鱼缸岛打工吧', [
        [
          call('activity', 'go', args: {'plan': '打工'}),
        ],
      ], id: 'now');
      expect(count('agency'), 1);
    },
  );
}
