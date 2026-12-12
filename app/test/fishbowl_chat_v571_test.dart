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
  var phoneOutcome = 'sent';
  var meetings = <Map<String, Object?>>[];
  final planningInputs = <String>[];
  Map<String, Object?>? phoneAck;
  var locationFails = false;
  final now = DateTime.utc(2026, 12, 13, 12);
  final requests = <http.Request>[];
  final results = <AgentToolResult>[];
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
  }) async {
    agent = IslandPrivateAgent(
      service: service,
      user: user,
      recent: recent,
      messageId: id,
      messageAt: now,
      cancelled: () async => false,
      routed: false,
      allowWrites: true,
      restoreEpoch: 'e',
    );
    final runner = AgentToolRunner(db: app, android: AndroidBridge.instance);
    return agent.run(
      rounds: 4,
      calls: 6,
      plan: (messages, tools) async {
        manifests.add(jsonEncode(tools));
        planningInputs.add(jsonEncode(messages));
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
          maxCalls: 2,
          requireExplicitRoomTarget: true,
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
        version: 9,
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
          if (locationFails && r.url.path.endsWith('/look')) {
            return http.Response('{"error":"TOWN_OFF"}', 503);
          }
          final body = switch (r.url.pathSegments.last) {
            'act' => {'ok': true, 'code': 'queued', 'do': 'walk'},
            'agency' => {'ok': true},
            'receipts' => {'receipts': []},

            'status' => {
              'fish_id': 'f0',
              'outside_state': 'ready',
              'town_name': '丶浅浅',
              'piggy_yuan': '1.50',
              'today_town_spend_yuan': '0.00',
              'isle': {'open': true, 'here': true},
            },
            'spending' => {'currency': 'CNY', 'today': '0.00'},
            'album' => {
              'items': [],
              'making': [],
              'given_back': [],
              'fish_id': 'f0',
            },
            'social' => {
              '今天还能花': '2.45',
              '普通照': '0.25',
              '艺术照': '0.45',
              '点歌': '1.00',
            },
            'photo' => {
              'order_id': 'sm_test',
              'state': 'making',
              'price_yuan': '0.25',
            },
            'song' => {'order_id': 'sm_test', 'state': 'finding'},
            'look' => {
              'ok': true,
              'text': switch (jsonDecode(
                utf8.decode(r.bodyBytes),
              )['read']['topic']) {
                '我的' => '位置在民宿，名下的店在镜湖。',
                '玩的' => '镜湖 B-0421',
                _ => '普通照 ¥0.25',
              },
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
            'phone' =>
              r.method == 'POST'
                  ? phoneAck ?? {'ok': true, 'outcome': phoneOutcome}
                  : {'ok': true, 'threads': [], 'meets': meetings},
            'bonds' => {
              'ok': true,
              'friends': [_a, _b],
            },
            'settings' => {
              'ok': true,
              'settings': {
                'paused': false,
                'phone': true,
                'day_cap_cents': null,
              },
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
    locationFails = false;
    phoneOutcome = 'sent';
    phoneAck = null;
    meetings = [];
    planningInputs.clear();
    requests.clear();
    results.clear();
    manifests.clear();
  });
  tearDown(() async {
    await app.closeForTesting();
    await db.close();
  });

  List<http.Request> posts(String op) => requests
      .where((r) => r.method == 'POST' && r.url.pathSegments.last == op)
      .toList();

  final walk = call('walk', tool: 'outing', args: {'plan': '去镜湖', 'to': '镜湖'});
  final go = call('go', tool: 'outing', args: {'plan': '出门散步'});

  test(
    'departure checks never authorize travel, even for named places',
    () async {
      for (final user in [
        '你在鱼缸岛出门了吗？',
        '你在鱼缸岛出发了吗？',
        '鱼缸岛，禁止出门。',
        '鱼缸岛，别出发！',
        '鱼缸岛，这句 "你出门逛逛吧" 是什么意思？',
        '鱼缸岛，你去镜湖了吗？',
        '鱼缸岛，你去镜湖了没？',
        '鱼缸岛，你去镜湖吗？',
        '鱼缸岛去镜湖？',
        '鱼缸岛，禁止你去镜湖。',
        '鱼缸岛，先规划去镜湖，等我确认。',
      ]) {
        await chat(user, [
          [user.contains('镜湖') ? walk : go],
        ], id: user);
        expect([...posts('agency'), ...posts('act')], isEmpty, reason: user);
      }
      expect(results.first.toolId, FishbowlTools.status);
      await chat('鱼缸岛，你去镜湖吧。', [
        [walk],
      ]);
      expect(posts('act'), hasLength(1));
    },
  );

  test(
    'a topic switch stops old island authority without losing a fresh follow-up',
    () async {
      const recent = ['用户：鱼缸岛近况如何', '小鲸鱼：一切顺利'];
      for (final (question, thread) in [
        ('你现在在哪个微信群？', [...recent, '用户：谈谈QQ联系人', '小鲸鱼：好啊']),
        ('去书店看看', [...recent, '用户：说回现实，我想买书', '小鲸鱼：一般去哪里买？']),
        ('我在涠洲岛上，附近有什么好玩的？', <String>[]),
      ]) {
        expect(
          await chat(question, [
            [go],
          ], recent: thread),
          isNull,
          reason: question,
        );
      }
      expect(manifests, isEmpty);
      await chat('去书店看看', [
        [go],
      ], recent: recent);
      expect(posts('agency'), hasLength(1));
    },
  );

  test(
    'current position, area listings and completed trip locations are distinct evidence',
    () async {
      await chat('鱼缸岛，你现在在哪，附近有什么店？', []);
      expect(results.map((r) => r.toolId), contains(FishbowlTools.explore));
      expect(agent.ungrounded('我现在就在民宿。'), isFalse);
      expect(agent.ungrounded('我现在就在镜湖。'), isTrue);
      locationFails = true;
      await chat('鱼缸岛你现在在哪？', [], id: 'location');
      expect(agent.ungrounded('我现在就在镜湖。'), isTrue);
      locationFails = false;
      await chat('上鱼缸岛出门看看', [
        [go],
      ], id: 'go');
      await db.update('island_wishes', {
        'phase': 'closed',
        'result_at': now.millisecondsSinceEpoch,
        'result': '已到达镜湖，下一站花店。',
        'report': 'pending',
      });
      await chat('鱼缸岛你到哪了', [], id: 'check');
      expect(agent.ungrounded('我已经到了花店啦。'), isTrue);
      expect(agent.ungrounded('我已经到了镜湖啦。'), isFalse);
    },
  );

  test('a read repeated with an authorized write does not hide it', () async {
    final status = call('我的', tool: 'status');
    await chat('去鱼缸岛出门逛逛', [
      [status, go],
      [status, go],
      [status, go],
    ]);
    expect(posts('look'), hasLength(1));
    expect(posts('agency'), hasLength(1));
    expect(manifests, hasLength(2));
  });

  test('owner read filters survive the native planner and executor', () async {
    for (final (tool, op, key, value, field, expected) in [
      ('status', '样子', 'spot', 'B-0421', 'spot', 'B-0421'),
      ('status', '统计', 'more', '{"panel":"我的店"}', 'panel', '我的店'),
      ('guide', '价', 'good', 'milk', 'good', 'milk'),
    ]) {
      await chat('查鱼缸岛的资料', [
        [
          call(op, tool: tool, args: {key: value}),
        ],
      ], id: op);
      final body = jsonDecode(utf8.decode(posts('look').last.bodyBytes));
      expect(body['read'][field], expected, reason: op);
    }
  });

  test(
    'media queries, drafts, prohibitions and delayed requests do not purchase',
    () async {
      for (final user in [
        '鱼缸岛，你拍照了吗？',
        '鱼缸岛，拍照的功能坏了吗？',
        '鱼缸岛，先设计一下拍照场景，等我确认。',
        '鱼缸岛，一小时后去拍张普通照。',
        '你在鱼缸岛可以拍照吗？',
        '鱼缸岛，别拍照片。',
        '鱼缸岛，点歌了吗？',
      ]) {
        final song = user.contains('点歌');
        await chat(user, [
          [
            call(
              song ? 'song' : 'photo',
              tool: 'media',
              args: song ? {'to': 'owner', 'title': '蓝色的大海'} : {},
            ),
          ],
        ], id: user);
        expect([...posts('photo'), ...posts('song')], isEmpty, reason: user);
      }
      await chat('鱼缸岛，去拍照，拍一张普通照吧。', [
        [call('photo', tool: 'media')],
      ]);
      expect(posts('photo'), hasLength(1));
    },
  );

  const peer = {'to': '阿鲸', 'text': '海风把云吹到了这边。'};
  for (final out in ['sent', 'sent:meet_bad', 'meet']) {
    test(
      'an invitation response ($out) cannot confirm mutual agreement',
      () async {
        phoneOutcome = out;
        await chat('鱼缸岛约阿鲸今晚22:00去码头散步', [
          [
            call(
              'meet',
              args: {...peer, 'place': '码头', 'what': '散步', 'at': '22:00'},
            ),
          ],
        ]);
        expect(posts('phone'), hasLength(1));
        expect(results.single.goalSatisfied, isFalse);
        expect(agent.ungrounded('我还在等她答应。'), isFalse);
        expect(agent.ungrounded('我已经约好了，阿鲸答应晚上十点去码头逛逛。'), isTrue);
      },
    );
  }

  test('meeting delay stays numeric and ordinary sent is not read', () async {
    phoneOutcome = 'meet';
    await chat('鱼缸岛现在约阿鲸去码头散步，半小时后见', [
      [
        call(
          'meet',
          args: {...peer, 'place': '码头', 'what': '散步', 'in_hours': 0.5},
        ),
      ],
    ]);
    final body = jsonDecode(utf8.decode(posts('phone').single.bodyBytes));
    expect(body['meet']['in_hours'], 0.5);
    phoneOutcome = 'sent';
    final facts = await chat('鱼缸岛给阿鲸发私信。', [
      [call('phone', args: peer)],
    ], id: 'phone');
    expect(facts, contains('岛服确认已提交私信'));
    expect(agent.ungrounded('阿鲸收到了，她说谢谢。'), isTrue);
    expect(agent.ungrounded('我已提交私信，还不知道她看到没有。'), isFalse);
  });
  test('native partial errand status cannot become all sent', () async {
    final setup = await chat('鱼缸岛明天回复阿鲸和阿岚', [
      [
        call(
          'defer',
          args: {
            'with': ['阿鲸', '阿岚'],
          },
        ),
      ],
    ]);
    expect(await db.query('island_errand_people'), hasLength(2), reason: setup);
    await db.update('island_errands', {
      'result': '回应委托。\n阿鲸：岛服确认已发出私信。\n阿岚：发送结果待核实，未重复发送。',
      'result_at': now.millisecondsSinceEpoch,
      'phase': 'closed',
      'report': 'pending',
    });
    const user = '鱼缸岛之前的回复委托进度怎么样了？';
    expect(IslandChat.errandOperation(user, const []), '委托');
    final facts = await chat(user, [], id: 'status');
    expect(facts, contains('待核实'));
    expect(agent.ungrounded('我都回复了。'), isTrue);
    expect(agent.ungrounded('我回复了阿岚。'), isTrue);
    expect(agent.ungrounded('我回复了阿鲸，阿岚的还待核实。'), isFalse);
    const falsehood = '我都回复了，阿鲸和阿岚都收到了。';
    expect(agent.verifiedBody(falsehood), isNot(falsehood), reason: facts);
  });

  test(
    'A lookup never authorizes publication, movement or a new outing',
    () async {
      final wrongPost = call('post', tool: 'jingyu', args: {'text': '海边的风很大。'});
      for (final (user, action) in [
        ('鱼缸岛，查一下你发过的动态。', wrongPost),
        ('你在鲸遇发的动态我看到了。', wrongPost),
        ('鱼缸岛，出门之前告诉我一声。', go),
        ('鱼缸岛，你出门时遇到谁了？说说看。', go),
        ('鱼缸岛，查询出门记录。', go),
        ('鱼缸岛，你去镜湖的计划我看见了。', walk),
        ('鱼缸岛，你去镜湖还是民宿，先说说。', walk),
        ('鱼缸岛，从镜湖出发，去民宿。', walk),
      ]) {
        await chat(user, [
          [action],
        ], id: user);
        expect(
          [...posts('act'), ...posts('agency'), ...posts('jingyu')],
          isEmpty,
          reason: user,
        );
      }
      await chat(
        '鲸遇，发一条动态吧。',
        [
          [wrongPost],
        ],
        recent: ['用户：今晚我发烧要请假。'],
      );
      expect(planningInputs.last, isNot(contains('发烧')));
      expect(posts('jingyu'), hasLength(1));
    },
  );

  test(
    'Question marks, dates and quoted words in an immediate DM are its body',
    () async {
      for (final (instruction, supplied, expected) in [
        ('鱼缸岛，帮我向阿鲸问好。', '阿鲸，今天过得怎么样？', '阿鲸，今天过得怎么样？'),
        ('鱼缸岛，给阿鲸发私信说“你好”。', '别的消息', '你好'),
        ('鱼缸岛，给阿鲸发私信，问她明天有空吗。', '明天有空吗？', '明天有空吗？'),
        ('鱼缸岛，给阿鲸发私信，告诉她明天见。', '明天见。', '明天见。'),
        ('鱼缸岛，给阿鲸发私信说“我明天下午就回来”。', '我明天下午就回来', '我明天下午就回来'),
      ]) {
        final n = posts('phone').length;
        await chat(instruction, [
          [
            call('phone', args: {'to': '阿鲸', 'text': supplied}),
          ],
        ], id: instruction);
        expect(posts('phone'), hasLength(n + 1), reason: instruction);
        final body = jsonDecode(utf8.decode(posts('phone').last.bodyBytes));
        expect(body['text'], expected);
        expect(body['to'], 'f1');
      }
      for (final q in [
        '鱼缸岛，明天给阿鲸发私信说“你好”。',
        '鱼缸岛，给阿鲸发私信，先写草稿。',
        '鱼缸岛，给阿鲸发私信，每次都要先告诉我。',
        '鱼缸岛，给阿鲸发私信说“你好”，先别发。',
      ]) {
        await chat(q, [
          [call('phone', args: peer)],
        ], id: q);
      }
      expect(posts('phone'), hasLength(5));
    },
  );

  test(
    'A meeting requires the actual requested venue, not another local place',
    () async {
      const q = '鱼缸岛现在约阿鲸去码头散步，半小时后见。';
      await chat(q, [
        [
          call(
            'meet',
            args: {...peer, 'place': '公园', 'what': '散步', 'in_hours': 0.5},
          ),
        ],
      ]);
      expect(posts('phone'), isEmpty);
      await chat(q, [
        [
          call(
            'meet',
            args: {...peer, 'place': '码头', 'what': '散步', 'in_hours': 0.5},
          ),
        ],
      ], id: 'correct');
      expect(posts('phone'), hasLength(1));
    },
  );

  test(
    'Refused direct messages honor the peer cooldown and cannot sound sent',
    () async {
      phoneAck = {
        'ok': false,
        'outcome': 'unanswered',
        'retry_at':
            now.add(const Duration(hours: 1)).millisecondsSinceEpoch ~/ 1000,
      };
      const q = '鱼缸岛给阿鲸发私信。';
      await chat(q, [
        [call('phone', args: peer)],
      ]);
      for (final claim in [
        '私信已经给阿鲸发过去了。',
        '给阿鲸发了。',
        '消息发出去了。',
        '发了，等她回吧。',
        '发好了。',
      ]) {
        expect(agent.verifiedBody(claim), isNot(claim), reason: claim);
      }
      phoneAck = null;
      await chat(q, [
        [call('phone', args: peer)],
      ], id: 'retry');
      expect(posts('phone'), hasLength(1));
      await chat('鱼缸岛给阿岚发私信。', [
        [
          call('phone', args: {...peer, 'to': '阿岚'}),
        ],
      ], id: 'other');
      expect(posts('phone'), hasLength(2));
    },
  );

  Map<String, Object?> meeting([String id = 'm_1']) => {
    'meet_id': id,
    'state': 'accepted',
    'from': 'f1',
    'to': 'f0',
    'with': '阿鲸',
    'at': now.add(const Duration(hours: 1)).millisecondsSinceEpoch ~/ 1000,
    'place': 'pier',
    'place_name': '码头',
    'what': '看日落',
  };

  test(
    'Cancel only a unique active appointment from this fish’s live phone',
    () async {
      meetings = [meeting()];
      phoneOutcome = 'cancelled';
      final cancel = call('cancel_meet', args: {'to': '阿鲸'});
      for (final q in ['取消鱼缸岛上和阿鲸的见面', '鱼缸岛，取消和阿鲸的见面。', '鱼缸岛，帮我把和阿鲸的约定取消。']) {
        final result = await chat(q, [
          [cancel],
        ], id: q);
        expect(result, contains('岛服确认已取消'), reason: q);
        expect(jsonDecode(utf8.decode(posts('phone').last.bodyBytes)), {
          'to': 'f1',
          'cancel_meet': 'm_1',
        });
      }
      expect(posts('phone'), hasLength(3));
      expect(posts('agency'), isEmpty);
      expect(manifests.last, contains('cancel_meet'));
    },
  );
  test(
    'Cancel never uses another fish, stale meetings, guesses or extra commands',
    () async {
      final cancel = call('cancel_meet', args: {'to': '阿鲸'});
      const q = '鱼缸岛，取消和阿鲸的见面。';
      var serial = 0;
      for (final choices in [
        [meeting(), meeting('m_2')],
        [
          {...meeting(), 'to': 'f2'},
        ],
        [
          {...meeting(), 'state': 'started'},
        ],
        [
          {...meeting(), 'state': 'proposed'},
        ],
        [
          {...meeting(), 'at': now.millisecondsSinceEpoch ~/ 1000},
        ],
        [
          {...meeting(), 'with': '丶阿鲸'},
        ],
        [
          {...meeting(), 'meet_id': 'unknown'},
        ],
      ]) {
        meetings = choices;
        await chat(q, [
          [cancel],
        ], id: 'bad${++serial}');
      }
      meetings = [meeting()];
      for (final line in [
        '鱼缸岛不要取消和阿鲸的约见。',
        '鱼缸岛，取消和阿鲸的见面了吗？',
        '鱼缸岛，取消和阿岚的见面。',
        '鱼缸岛，取消和和阿鲸的见面。',
        '鱼缸岛，帮我取消见面。',
        '鱼缸岛，假如取消和阿鲸的见面。',
        '明天鱼缸岛，取消和阿鲸的约见。',
      ]) {
        await chat(line, [
          [cancel],
        ], id: line);
      }
      expect(posts('phone'), isEmpty);
      phoneAck = {'ok': true, 'outcome': 'sent'};
      final unknown = await chat(q, [
        [cancel],
      ], id: 'wrong-ack');
      expect(posts('phone'), hasLength(1));
      expect(unknown, isNot(contains('岛服确认已取消')));
      expect(agent.verifiedBody('已取消和阿鲸的约定。'), isNot('已取消和阿鲸的约定。'));
    },
  );
}
