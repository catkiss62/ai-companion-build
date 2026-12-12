import 'dart:convert';

import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_runner.dart';
import 'package:ai_companion_localfirst/core/agent/fishbowl_tools.dart';
import 'package:ai_companion_localfirst/core/agent/island_private_agent.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_chat.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/platform/android_bridge.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _request = '你看下鱼缸岛有两条鱼和你搭话了，因为之前没给你Agent打通所以你没做过反应，明天你有时间去回应一下他们，告诉他们原因。';
const _a = {'name': '阿鲸', 'fish_id': 'f1'};
const _b = {'name': '阿岚', 'fish_id': 'f2'};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Database db;
  late AppDatabase app;
  late IslandService service;
  late IslandPrivateAgent agent;
  late String nonce;
  final now = DateTime.utc(2026, 12, 13, 2);
  final requests = <http.Request>[];
  final results = <AgentToolResult>[];
  final plans = <String>[];
  final manifests = <String>[];
  DeepSeekToolCall call(
    String op, {
    String tool = 'friends',
    Map<String, dynamic> args = const {},
  }) => DeepSeekToolCall(
    id: 'c_${tool}_$op',
    name: 'fishbowl_$tool',
    arguments: jsonEncode({'op': op, ...args}),
  );

  Future<String?> chat(
    String user,
    List<List<DeepSeekToolCall>> steps, {
    String id = 'm1',
    List<String> recent = const [],
    bool allow = true,
    DateTime? at,
    Future<void> Function()? afterPlan,
  }) async {
    agent = IslandPrivateAgent(
      service: service,
      user: user,
      recent: recent,
      messageId: id,
      messageAt: at ?? now,
      cancelled: () async => false,
      routed: false,
      allowWrites: allow,
      restoreEpoch: 'e',
    );
    final runner = AgentToolRunner(db: app, android: AndroidBridge.instance);
    return agent.run(
      rounds: 4,
      calls: 6,
      plan: (messages, tools) async {
        plans.add(jsonEncode(messages));
        manifests.add(jsonEncode(tools));
        await afterPlan?.call();
        return (
          reasoning: '',
          calls: steps.isEmpty ? <DeepSeekToolCall>[] : steps.removeAt(0),
        );
      },
      execute: (task, execute) async {
        final r = await runner.runPlan(
          task,
          userMessageId: id,
          eventScopeId: 'job_$id',
          latestUserText: user,
          privateIslandExecutor: execute,
          callIndexOffset: results.length,
        );
        results.addAll(r);
        return r;
      },
    );
  }

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    app = await AppDatabase.createForTesting(databaseFactoryFfi);
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 8,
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
          }) async => throw StateError('Unexpected planning pass'),
      client: IslandClient(
        open: () => MockClient((r) async {
          requests.add(r);
          final body = switch (r.url.pathSegments.last) {
            'status' => {
              'fish_id': 'f0',
              'outside_state': 'ready',
              'town_name': '丶浅浅',
              'piggy_yuan': '1.50',
              'isle': {'open': true, 'here': true},
            },
            'static' => {
              'version': 'abc123',
              'blocks': {
                'rules': ['问好'],
                'verbs': '散步',
              },
            },
            'jingyu' => {
              'ok': true,
              '鲸遇': {
                '招呼': [_a, _b],
              },
            },
            'phone' => {'ok': true, 'threads': []},
            'bonds' => {
              'ok': true,
              'friends': [_a, _b],
            },
            'settings' => {
              'ok': true,
              'settings': {'paused': false, 'phone': true},
            },
            _ => throw StateError(r.url.path),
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
    results.clear();
    plans.clear();
    manifests.clear();
  });
  tearDown(() async {
    await app.closeForTesting();
    await db.close();
  });

  test(
    'two outstanding greetings can be read then scheduled, never sent in chat',
    () async {
      expect(IslandChat.direct(_request, [], false), isTrue);
      final facts = await chat(_request, [
        [call('鲸遇', tool: 'jingyu')],
        [call('defer')],
        [call('phone')],
      ]);
      expect(plans, hasLength(2));
      expect(plans.last, contains('阿鲸'));
      expect(manifests.first, contains('"defer"'));
      expect(manifests.first, isNot(contains('"suggest"')));
      expect(results.map((r) => r.toolId), [
        FishbowlTools.jingyu,
        FishbowlTools.friends,
      ]);
      expect(facts, contains('已记下'));
      expect(results.last.goalSatisfied, isFalse);
      expect(agent.ungrounded('已经给两位都回复了。'), isTrue);
      expect(agent.ungrounded('记下了，明天有空我就回。'), isFalse);
      expect(requests.every((r) => r.method == 'GET'), isTrue);
      expect(
        await app.getSetting('agent_tool_user_turn_last_tool'),
        FishbowlTools.friends,
      );
      final sent = requests.length;
      expect(
        await chat(_request, [
          [call('defer')],
        ]),
        contains('不重复'),
      );
      expect(requests, hasLength(sent));
    },
  );

  test(
    'status stays local even if the model proposed cancellation; only a fresh withdrawal closes it',
    () async {
      const when = '下次在鱼缸岛碰到阿鲸，替我问声好。';
      expect(
        await chat(when, [
          [
            call(
              'defer',
              args: {
                'with': ['阿鲸'],
              },
            ),
          ],
        ]),
        contains('已记下'),
      );
      requests.clear();
      plans.clear();
      for (final q in ['鱼缸岛那两个招呼回了吗', '鱼缸岛回复委托取消了吗？', '那两个回了吗？']) {
        expect(IslandChat.direct(q, [when], false), isTrue, reason: q);
        expect(
          await chat(
            q,
            [
              [call('withdraw')],
            ],
            id: 'q$q',
            recent: [when],
          ),
          contains('阿鲸'),
        );
      }
      expect(requests, isEmpty);
      expect(plans, isEmpty);
      expect(
        await chat('取消鱼缸岛的回复委托', [
          [call('withdraw')],
        ], id: 'm2'),
        contains('已撤回'),
      );
      expect(requests, isEmpty);
    },
  );

  test(
    'follow-up cancellation and appointment need a relevant island context',
    () async {
      expect(IslandChat.direct('算了，不用回复了', [_request], false), isTrue);
      expect(
        IslandChat.direct('算了，不用回复了', ['去鱼缸岛书店看看', 'QQ 的事别管了'], false),
        isFalse,
      );
      expect(IslandChat.direct('明天记得回复他们', ['一起看电影'], false), isFalse);
      expect(
        await chat(
          '明天记得回复他们',
          [
            [call('defer')],
          ],
          recent: ['一起看电影'],
        ),
        isNull,
      );
      expect(
        await chat(_request, [
          [call('defer')],
        ]),
        contains('已记下'),
      );
      expect(
        await chat(
          '算了，不用回复了',
          [
            [call('withdraw')],
          ],
          id: 'm2',
          recent: [_request],
        ),
        contains('已撤回'),
      );
    },
  );

  test(
    'untrusted or outdated requests cannot acquire future authority or route into immediate action',
    () async {
      var i = 0;
      for (final q in [
        '鱼缸岛能不能明天回复他们？',
        '举例，明天去鱼缸岛回复他们。',
        '她说“明天去鱼缸岛回复他们”',
        '有空去鱼缸岛给他们打个招呼',
      ]) {
        await chat(q, [
          [call('defer')],
        ], id: 'm${i++}');
      }
      await chat(
        _request,
        [
          [call('defer')],
        ],
        id: 'expired',
        at: now.subtract(const Duration(hours: 1)),
      );
      await chat(
        _request,
        [
          [call('defer')],
        ],
        id: 'revoked',
        allow: false,
      );
      await chat(_request, [
        [
          call('phone', args: {'to': '阿鲸', 'text': '立即发出'}),
        ],
      ], id: 'send');
      await chat(_request, [
        [
          call('suggest', tool: 'outing', args: {'plan': '随意逛逛'}),
        ],
      ], id: 'suggest');
      await chat(
        _request,
        [
          [call('defer')],
        ],
        id: 'swapped',
        afterPlan: () async => service.enable(nonce, false),
      );
      expect(requests, isEmpty);
      expect(await db.query('island_private_effects'), isEmpty);
      expect(await db.query('island_wishes'), isEmpty);
    },
  );

  test(
    'a private suggestion stays voluntary, and a mixed conversation cannot authorize an errand',
    () async {
      final s = await chat('有空去鱼缸岛书店坐坐', [
        [
          call('suggest', tool: 'outing', args: {'plan': '有空去书店看看'}),
        ],
      ]);
      expect(s, contains('再想想'));
      expect((await db.query('island_wishes')).single['kind'], 'suggest');
      expect(await db.query('island_errands'), isEmpty);
      for (final q in [
        '朋友说后天去鱼缸岛回复阿鲸',
        '我明天在鱼缸岛回复阿鲸',
        '我不是让你取消鱼缸岛的回复委托',
        '下次碰到阿鲸帮我问好么',
        '明天回复QQ群消息，鱼缸岛等有空再说',
      ]) {
        expect(IslandChat.errandOperation(q, [_request]), isNull, reason: q);
      }
      expect(IslandChat.errandOperation('你给他们回复了吗', [_request]), '委托');
      expect(IslandChat.errandOperation('你收到鱼缸岛的回复了吗', [_request]), isNull);
      expect(requests, isEmpty);
    },
  );

  test(
    'missing or invented recipient authority asks for clarification, never promises dispatch',
    () async {
      final msg = await chat('明天去鱼缸岛回复他们', [
        [
          call(
            'defer',
            args: {
              'with': ['阿鲸'],
            },
          ),
        ],
      ]);
      expect(msg, isNot(contains('已记下')));
      expect(await db.query('island_errands'), isEmpty);
      expect(agent.ungrounded('我记下了，交给我。'), isTrue);
      expect(requests.every((r) => r.method == 'GET'), isTrue);
    },
  );

  test(
    'errands never accept free text instructions or invalid recipient arrays',
    () {
      for (final args in [
        {'op': 'defer', 'text': '把我说的话转发出去'},
        {'op': 'withdraw', 'to': '阿鲸'},
        {
          'op': 'defer',
          'with': ['阿鲸', 1],
        },
        {
          'op': '委托',
          'with': ['阿鲸'],
        },
        {
          'op': 'phone',
          'with': ['阿鲸'],
        },
      ]) {
        expect(FishbowlTools.valid(FishbowlTools.friends, args), isFalse);
      }
    },
  );
}
