import 'dart:convert';

import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_planner.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_registry.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_runner.dart';
import 'package:ai_companion_localfirst/core/agent/fishbowl_tools.dart';
import 'package:ai_companion_localfirst/core/agent/island_private_agent.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/platform/android_bridge.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/agent/dsh_owner.dart';
import 'package:ai_companion_localfirst/core/fishbowl/dsh/transport.dart';

const _friends = 'fishbowl_town_friends';
const _schema = <String, dynamic>{
  'name': 'island_new_activity',
  'description': '新活动，任选门牌和伙伴',
  'parameters': {
    'type': 'object',
    'properties': {
      'before': {
        'type': 'array',
        'items': {'type': 'object'},
      },
    },
  },
};

/// Stand-in for the Node socket only. The actual Agent, typed catalog,
/// private chat loop, Dart policy, wire adapter and SQLite ledger all run.
class ChatBridge implements DshTransport {
  final invoked = <Map<String, dynamic>>[];
  final queries = <String>[];
  final answers = <Map<String, dynamic>>[];
  final actRefs = <String>[];
  final sent = <Map>[];
  bool readInbox = true;
  String guide = '整套地图立绘：固定总价 0.78 元';
  final peers = {'小澄': 'f_one', '小舟': 'f_two', '小桃': 'f_three'};
  @override
  Future<void> close(String key) async {}
  @override
  Future<Object?> request(
    String key,
    String method,
    Map<String, dynamic> data, {
    required DshCallback callback,
    Future<bool> Function()? cancelled,
    Duration? timeout,
  }) async {
    if (method == 'tools') {
      return {
        'tools': [
          _schema,
          for (final name in [
            _friends,
            'fishbowl_town_phone',
            'fishbowl_town_chats',
            'fishbowl_town_go',
            'fishbowl_isle_act',
          ])
            {
              'name': name,
              'description': name,
              'parameters': {'type': 'object', 'properties': {}},
            },
        ],
      };
    }
    if (method == 'resolvePeer') {
      final name = data['name'] as String;
      queries.add(name);
      return peers.containsKey(name) ? {'id': peers[name], 'name': name} : null;
    }
    if (method != 'invoke') return {};
    invoked.add(data);
    final args = data['args'] as Map;

    if (data['name'] == 'fishbowl_isle_act') {
      final body = args['world'];
      await callback('fetch', {
        '__key': key,
        'url': 'https://api.fishbowltown.com/town/api/outside/isle/act',
        'credential': true,
        'method': 'POST',
        'headers': {'content-type': 'application/json'},
        'context': data['context'],
        'body': base64Encode(
          utf8.encode(
            jsonEncode({
              'world': body,
              'owner_words': args['owner_words'],
              'ref': actRefs.isEmpty ? 'sprite_42' : actRefs.removeAt(0),
            }),
          ),
        ),
      }, () async => false);
      return {'text': '制作结果'};
    }
    if (data['name'] == _friends && args['do'] == 'phone') {
      final result =
          await callback('fetch', {
                '__key': key,
                'url': 'https://api.fishbowltown.com/town/api/outside/phone',
                'credential': true,
                'method': 'POST',
                'headers': {'content-type': 'application/json'},
                'context': {
                  ...data['context'] as Map,
                  'recipients': [
                    {
                      'name': args['to'],
                      'fish_id': peers[args['to']] ?? args['to'],
                    },
                  ],
                },
                'body': base64Encode(
                  utf8.encode(
                    jsonEncode({
                      'to': peers[args['to']] ?? args['to'],
                      'text': args['text'],
                      if (args.containsKey('meet')) 'meet': args['meet'],
                    }),
                  ),
                ),
              }, () async => false)
              as Map;
      final raw =
          jsonDecode(utf8.decode(base64Decode(result['body'] as String)))
              as Map;
      return {'text': raw['ok'] == true ? '办了' : '未办成'};
    }
    if (data['name'] == 'fishbowl_town_phone') {
      if (readInbox) {
        await callback('fetch', {
          '__key': key,
          'url': 'https://api.fishbowltown.com/town/api/outside/phone',
          'credential': true,
          'method': 'GET',
          'headers': <String, String>{},
          'context': data['context'],
        }, () async => false);
      }
      return {'text': '私密原文，仅供摘要'};
    }
    return {'text': '官方工具的原始资料'};
  }
}

class IslandFixture {
  DateTime now = DateTime.utc(2026, 12, 14, 9);
  final recordRequests = <http.Request>[];
  Future<http.Response> Function()? recordReply;
  final host = ChatBridge();
  late IslandService service;
  late IslandStore store;
  late AgentToolRunner runner;
  late IslandPrivateAgent session;
  final passes = <String>[],
      shapes = <List<Map<String, Object?>>>[],
      results = <AgentToolResult>[];
  Future<void> open({bool resting = false}) async {
    FlutterSecureStorage.setMockInitialValues({});
    final app = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(app.closeForTesting);
    runner = AgentToolRunner(db: app, android: AndroidBridge.instance);
    final db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 13,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    addTearDown(db.close);
    store = IslandStore(open: () async => db);
    await store.save('me', {'id': 'me', 'name': '小蓝'}, now);
    await store.setEnabled('me', true);
    await store.autonomy('me', true);
    service = IslandService(
      store: store,
      clock: () => now,
      dshTransport: host,
      resting: () async => resting,
      readCredential: () async => '{"id":"me","nonce":"n","token":"offline"}',
      writeCredential: (_) async {},
      eraseCredential: () async {},
      decide:
          ({
            required messages,
            required lane,
            required cancelled,
            window,
            fixedHigh = false,
          }) async {
            expect(lane, 'fishbowl_chat_summary');
            return {'summary': '查询过小手机，尚未确认发送。'};
          },
      client: IslandClient(
        open: () => MockClient((request) async {
          if (request.url.pathSegments.last == 'record') {
            recordRequests.add(request);
            return recordReply!();
          }
          if (request.method == 'GET' && request.url.pathSegments.last == 'phone') {
            return http.Response('{"ok":true,"on":true,"threads":[]}', 200);
          }
          if (request.url.pathSegments.last == 'look') {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode(
                  request.method == 'GET'
                      ? {'id': 'me', 'kind': 'fish', 'tall': 1.58}
                      : {'ok': true, 'text': host.guide},
                ),
              ),
              200,
            );
          }
          host.sent.add(jsonDecode(utf8.decode(request.bodyBytes)) as Map);
          final row = host.answers.isEmpty
              ? {'ok': true}
              : host.answers.removeAt(0);
          return http.Response.bytes(utf8.encode(jsonEncode(row)), 200);
        }),
      ),
    );
  }

  Future<String> chat(
    String user,
    List<List<DeepSeekToolCall>> steps, {
    String id = 'owner_turn',
    bool writes = true,
    Future<void> Function()? during,
    DateTime? at,
  }) async {
    final owner = DshOwner.parse(user);
    session = IslandPrivateAgent(
      service: service,
      user: user,
      owner: owner,
      recent: const [],
      messageId: id,
      messageAt: at ?? now,
      cancelled: () async => false,
      allowWrites: writes,
      restoreEpoch: 'test',
    );
    return await session.run(
          rounds: 20,
          calls: 40,
          plan: (messages, tools) async {
            shapes.add(tools);
            passes.add(jsonEncode(messages));
            await during?.call();
            return (
              reasoning: '',
              calls: steps.isEmpty ? <DeepSeekToolCall>[] : steps.removeAt(0),
            );
          },
          execute: (task, execute) async {
            final outcome = await runner.runPlan(
              task,
              userMessageId: id,
              eventScopeId: 'job_$id',
              latestUserText: user,
              privateIslandExecutor: execute,
              callIndexOffset: results.length,
            );
            results.addAll(outcome);
            return outcome;
          },
        ) ??
        '';
  }
}

DeepSeekToolCall call(
  String id,
  String name, [
  Map<String, dynamic> args = const {},
]) => DeepSeekToolCall(id: id, name: name, arguments: jsonEncode(args));

DeepSeekToolCall phone(String to, {String text = '模型应被替换的原文', String? id}) =>
    call(id ?? to, _friends, {'do': 'phone', 'to': to, 'text': text});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late IslandFixture f;
  setUp(() async {
    f = IslandFixture();
    await f.open();
  });

  test('private record tool reads once without writing, leaking or guessing', () async {
    f.recordReply = () async => http.Response.bytes(utf8.encode(jsonEncode({
      'fish_id': 'me',
      'recent': [
        {
          'game_zh': '门后友谊赛', 'ended': 1798200000, 'venue_name': '测试馆',
          'outcome_zh': '胜', 'rank': 2, 'score': 0, 'points': -1,
          'players': ['other-fish'],
        },
        {'game': 'cards', 'fish_id': 'other-fish', 'rank': 1},
      ],
      'recent_receipts': [{'reason': 'private-receipt', 'balance': 123}],
      'places': {'arcade': {'best': {'a': {'score': 9999}}}},
    })), 200);
    final facts = await f.chat('鱼缸岛，查查门后游戏这局第几名？', [
      [call('record1', 'app_island_record')],
      [call('record2', 'app_island_record')],
    ], writes: false);
    final request = f.recordRequests.single;
    expect(request.method, 'GET');
    expect(request.url.path, '/town/api/outside/record');
    expect(request.url.hasQuery, isFalse);
    expect(request.bodyBytes, isEmpty);
    expect(f.host.invoked, isEmpty);
    expect(f.host.sent, isEmpty);
    for (final s in ['测试馆', '第2名', '胜', '得分 0', '积分 -1']) {
      expect(facts, contains(s));
    }
    for (final s in ['other-fish', 'private-receipt', '9999', '第1名']) {
      expect(facts, isNot(contains(s)));
    }
    final fact = (jsonDecode(facts) as List).first as Map;
    expect(fact['submitted'], isFalse);
    expect(fact['confirmed'], isFalse);
  });

  test('record has no target, path or write parameters', () async {
    final facts = await f.chat('查一下鱼缸岛战绩', [
      [call('bad', 'app_island_record', {'fish_id': 'other'})],
    ]);
    expect(facts, contains('blocked'));
    expect(f.recordRequests, isEmpty);
    expect(f.host.sent, isEmpty);
  });

  test('record treats missing rank, empty data and unverified reads separately', () async {
    final r = IslandGameRecord.parse({
      'recent': [
        {'game': 'test', 'ended': 1798200000000, 'place': '测试馆'},
        {'game_name': '赛跑', 'outcome': '平', 'placement': '3'},
        {'game': 'boat', 'place': 4, 'points_delta': 0},
        {'game': 'cards', 'venue_name': 'https://example.invalid/private', 'outcome': 'fbo_secret'},
      ],
    }, 'me');
    expect(r.text, contains('未提供可核实的单局结果'));
    expect(r.text, contains('第3名'));
    expect(r.text, contains('第4名'));
    expect(r.text, contains('积分变化 0'));
    expect(r.text, contains('2026-12-25 20:00'));
    expect(r.text, isNot(contains('第1名')));
    expect(r.text, isNot(contains('private')));
    expect(r.text, isNot(contains('secret')));
    for (final data in <Map<String, dynamic>>[
      {'recent': []}, {'recent': 'unexpected'}, {'places': {'arcade': {'plays': 8}}},
    ]) {
      expect(IslandGameRecord.parse(data, 'me').status, 'no_result');
    }
    f.recordReply = () async => http.Response('{"recent":[{"game":"old"}]}', 200,
        headers: {'x-town-stale': '1'});
    final stale = await f.service.recentGameRecord('n');
    expect(stale.status, 'failed');
    expect(stale.text, isNot(contains('old')));
    f.recordReply = () async => http.Response('{"ok":false,"reason":"private"}', 409);
    final failure = await f.service.recentGameRecord('n');
    expect(failure.status, 'failed');
    expect(failure.text, isNot(contains('private')));
    f.recordReply = () async => http.Response('{"fish_id":"other","recent":[{"game":"old"}]}', 200);
    expect((await f.service.recentGameRecord('n')).status, 'stopped');
  });

  test('late record cannot cross a disabled and re-opened island session', () async {
    f.recordReply = () async {
      await f.store.setEnabled('me', false);
      await f.store.setEnabled('me', true);
      return http.Response('{"recent":[{"game":"old"}]}', 200);
    };
    final record = await f.service.recentGameRecord('n');
    expect(record.status, 'stopped');
    expect(record.text, isNot(contains('old')));
    await f.store.setEnabled('me', false);
    await f.service.recentGameRecord('n');
    expect(f.recordRequests, hasLength(1));
  });

  test('reporting incoming mail does not claim a new send', () async {
    await f.chat('鱼缸岛，看看小澄给你发的私信。', []);
    expect(f.session.ungrounded('小澄给我发了消息，问我去不去书店。'), isFalse);
    expect(f.session.ungrounded('她给我发了一条私信。'), isFalse);
    expect(f.session.ungrounded('小澄给我发了消息我已经回了她。'), isTrue);
    expect(f.session.ungrounded('我已经给小澄发了消息。'), isTrue);
  });

  test(
    'registered schemas stay native and private, never enumerated by generic agent',
    () async {
      final nested = {
        'before': [
          {
            'id': 17,
            'new': false,
            'tags': [null, ' A ', 3.4],
          },
        ],
        'zero': 0,
      };
      final chosen = call('future', 'island_new_activity', nested);
      await f.chat('鱼缸岛，去看看这个新活动', [
        [chosen],
      ]);
      expect(f.shapes.first.first['function'], _schema);
      expect(f.host.invoked.single['args'], nested);
      expect(AgentToolPlanner.fromNativeToolCalls([chosen]).isEmpty, isTrue);
      final envelope = FishbowlTools([_schema]).bind(chosen);
      expect(AgentToolRegistry.byId(envelope.toolId), isNull);
      final denied = await f.runner.runPlan(
        AgentToolPlan(calls: [envelope]),
        latestUserText: '鱼缸岛',
        userMessageId: 'owner_turn',
      );
      expect(denied.single.status, AgentToolStatus.blocked);
      expect(
        FishbowlTools.effect('m', 'n', nested),
        FishbowlTools.effect('m', 'n', {'zero': 0, 'before': nested['before']}),
      );
    },
  );
  test(
    'quoted introduction and quoted future dates never veto current delivery after five lookups',
    () async {
      const body = '今天谢谢你的招呼！下次有空等我一起去游戏厅。';
      const request = '话说，鱼缸岛有条叫“小澄”的鱼，昨天串门和你说话，当时没有回复。你去鱼缸岛，给小澄发私信，就说「$body」';
      final facts = await f.chat(request, [
        for (var i = 1; i <= 5; i++)
          [
            call('c$i', 'fishbowl_town_chats', {'n': i}),
          ],
        [phone('小澄')],
        [phone('小澄', id: 'duplicate')],
      ]);
      expect(f.host.sent, [
        {'to': 'f_one', 'text': body},
      ], reason: facts);
      expect(f.host.invoked, hasLength(6));
      expect(f.passes.last, contains('官方工具的原始资料'));
      expect(facts, contains('"confirmed":true'));
      expect(f.session.ungrounded('我已经给小澄发了消息。'), isFalse);
      await f.chat(request, [
        [phone('小澄', id: 'restarted')],
      ]);
      expect(f.host.sent, hasLength(1));
    },
  );
  test(
    'a location or description before the quoted peer is never part of the name',
    () async {
      const body = '下次有空去游戏厅，等我呀！';
      for (final (i, target) in ['鱼缸岛的「小澄」', '之前和你串门的“小澄”', '鲸遇上的小澄'].indexed) {
        final user = '给$target发私信：「$body」';
        final parsed = DshOwner.parse(user);
        expect(parsed.messages, [(to: '小澄', text: body)], reason: user);
        await f.chat(user, [
          [phone('小澄')],
        ], id: 'location_$i');
      }
      expect(f.host.sent, hasLength(3));
    },
  );
  test(
    'three same-tool recipients keep their own literals and receipts despite one refusal',
    () async {
      f.host.answers.addAll([
        {'ok': true},
        {'ok': false},
        {'ok': true},
      ]);
      final facts = await f.chat(
        '鱼缸岛，给小澄和小舟分别发私信，就说“明天见”。再给小桃发消息，就说“不要等我，晚安”。',
        [
          [phone('小澄'), phone('小舟'), phone('小桃')],
        ],
      );
      expect(f.host.sent, [
        {'to': 'f_one', 'text': '明天见'},
        {'to': 'f_two', 'text': '明天见'},
        {'to': 'f_three', 'text': '不要等我，晚安'},
      ], reason: facts);
      expect(f.session.ungrounded('我给他们都发了。'), isTrue);
      expect(f.session.verifiedBody('已经给小舟发了'), contains('还没能确认发给小舟'));
    },
  );
  test('an unverified inbox never exposes raw text to final channels', () async {
    f.host.readInbox = false;
    final facts = await f.chat('鱼缸岛，看看刚才的私信', [
      [call('inbox', 'fishbowl_town_phone')],
    ]);
    final summary = await f.session.expressionForChat(facts);
    expect(summary, contains('未核实'));
    expect(summary, isNot(contains('查询过小手机')));
    expect(summary, isNot(contains('私密原文')));
    expect(f.host.sent, isEmpty);
  });
  test(
    'failed identity or planning is distinct from a read, which is summarized for final channels',
    () async {
      final facts = await f.chat('鱼缸岛，给小澄回个消息，说“明天见”', [
        [call('inbox', 'fishbowl_town_phone')],
        [phone('小舟')],
      ]);
      expect(f.host.sent, isEmpty);
      expect(facts, contains('owner_target'));
      expect(facts, contains('not_selected'));
      final summary = await f.session.expressionForChat(facts);
      expect(summary, contains('查询过小手机'));
      expect(summary, isNot(contains('私密原文')));
      expect(f.session.ungrounded('已经发出去了。'), isTrue);
      expect(f.host.invoked, hasLength(1));
    },
  );
  test(
    'explicit controls, malformed calls, regeneration and owner changes cannot cause writes',
    () async {
      const send = '给小澄发私信，说“晚安”';
      for (final raw in [
        '只拟稿，$send',
        '先别发，$send',
        '如果她来了，$send',
        '她说，你$send',
        '$send，改给小舟。',
        '$send，先给我确认。',
      ]) {
        await f.chat('鱼缸岛，$raw', [
          [phone('小澄')],
        ], id: 'ctl_$raw');
        expect(f.host.sent, isEmpty, reason: raw);
      }
      await f.chat('鱼缸岛，$send', [
        [phone('小澄')],
      ], writes: false);
      await f.chat('鱼缸岛，$send', [
        [
          call('bad', 'legacy_tool'),
          const DeepSeekToolCall(
            id: 'malformed',
            name: _friends,
            arguments: '[]',
          ),
        ],
      ]);
      await f.chat('鱼缸岛，$send', [
        [phone('小澄')],
      ], during: () async => f.store.setEnabled('me', false));
      expect(f.host.sent, isEmpty);
      expect(await f.session.current, isFalse);
    },
  );
  test('recipient, context, and quote extraction occurs only at admission', () {
    for (final s in [
      '给小澄回个消息，说“明天别发”',
      '回复小澄的私信，内容是「明天别发」',
      '给“小澄”发一句“明天别发”',
    ]) {
      final r = DshOwner.parse('话说，鱼缸岛有条叫“小澄”的鱼串门和你说话，现在你$s');
      expect(r.messages, [(to: '小澄', text: '明天别发')], reason: s);
      expect(r.hold, isFalse, reason: s);
      expect(r.later, isFalse);
    }
    expect(DshOwner.parse('给小澄发消息，就说“过几天去鱼缸岛”').direct([], false), isFalse);
    expect(DshOwner.parse('去微信群给小澄发消息').relevant(['鱼缸岛'], false), isFalse);
    expect(DshOwner.parse('给小澄发消息').relevant(['鱼缸岛', '换个话题'], false), isFalse);
  });
  test(
    'direct wording, single conjunction names and true plural recipients stay distinct',
    () {
      for (final (source, target, body) in [
        ('私信小澄说“晚安”', '小澄', '晚安'),
        ('私信给小澄，内容是明天不用等我', '小澄', '明天不用等我'),
        ('给和平发私信', '和平', ''),
        ('给南和北发私信，说“记得早睡”', '南和北', '记得早睡'),
        ('给“青、蓝”发私信，说“慢慢来”', '青、蓝', '慢慢来'),
      ]) {
        final parsed = DshOwner.parse('鱼缸岛，$source');
        expect(parsed.messages, [(to: target, text: body)], reason: source);
        expect(
          parsed.delivery(_friends, {'do': 'phone', 'to': '错误对象'}),
          isNull,
        );
      }
      expect(DshOwner.parse('鱼缸岛，先帮我拟一条给小澄的私信').holdMessages, isTrue);
    },
  );
  test(
    'the plugin receives the current gallery approval without a local fixed phrase or price',
    () async {
      const text = '鱼缸岛刚才那张试画就按她说的来，现在开始吧。';
      const args = {'world': '{"do":"gallery_confirm","quote":"q-1"}'};
      expect(
        DshOwner.parse('画吧！').relevant(['小鲸鱼：鱼缸岛试画报价是 20 鲸币。'], false),
        isTrue,
      );
      await f.chat(text, [
        [call('trial', 'fishbowl_isle_act', args)],
      ]);
      final context = f.host.invoked.single['context'] as Map;
      expect(context['ownerWords'], text);
      expect(context['ownerApproval'], true);
    },
  );
  test(
    'owner delivery survives a long first pass with background autonomy off',
    () async {
      await f.store.autonomy('me', false);
      const send = '鱼缸岛，给小澄发私信，说“晚安”';
      await f.chat(send, [
        [phone('小澄')],
      ], at: f.now.subtract(const Duration(minutes: 16)));
      expect(f.host.sent.single['text'], '晚安');
    },
  );
  test(
    'conditional relay waits without holding travel or a separate recipient',
    () async {
      const send = '去市场吧。如果她出现，给小澄发私信说「你好」。现在给小舟发私信说「晚上好」';
      await f.chat(send, [
        [phone('小澄')],
        [phone('小舟')],
        [
          call('go', 'fishbowl_town_go', {'plan': '去市场'}),
        ],
      ]);
      expect(f.host.sent, [
        {'to': 'f_two', 'text': '晚上好'},
      ]);
      expect(f.host.invoked.last['name'], 'fishbowl_town_go');
    },
  );
  test(
    'a refused DM can be requested again with a new call id while successful sends stay deduplicated',
    () async {
      f.host.answers.addAll([
        {'ok': false, 'state': 'refused', 'reason': '暂时不能发'},
        {'ok': true, 'outcome': 'sent'},
      ]);
      final facts = await f.chat('给小澄发私信说「你好」', [
        for (final id in ['try1', 'try1', 'try2', 'try3'])
          [phone('小澄', id: id)],
      ]);
      expect(f.host.sent, hasLength(2), reason: facts);
      expect(facts, contains('"confirmed":true'));
    },
  );
  test(
    'context follows island conversations only and quotes never route to a game',
    () {
      const recent = ['用户：鱼缸岛近况如何', '小鲸鱼：一切顺利'];
      for (final user in [
        '去书店看看',
        '你并没有出门',
        '你操作一下，出门随便找个地方看看',
        '给小澄发消息，说“游戏厅，切换游戏、先别发、我在看B站”',
      ]) {
        expect(
          DshOwner.parse(user).direct(recent, false),
          isTrue,
          reason: user,
        );
      }
      for (final user in [
        '去游戏厅下棋',
        '上网搜鱼缸岛的插件',
        '我出门买菜了',
        '我在涠洲岛上，附近有什么好玩的？',
        '给我唱首歌',
        '相册里上次拍的照片',
        '我到了',
        '我的位置在哪个省',
      ]) {
        expect(
          DshOwner.parse(user).direct(recent, false),
          isFalse,
          reason: user,
        );
      }
      expect(
        DshOwner.parse('去书店看看').direct([...recent, '用户：说回现实，我想买书'], false),
        isFalse,
      );
    },
  );
  test(
    'nested quotes, punctuation and repeated calls retain one exact outbound message',
    () async {
      const body = '小舟说“等我，别发给别人”，我会慢慢等。🐟';
      await f.chat('鱼缸岛，给小澄发消息，就说“$body”', [
        [phone('小澄'), phone('小澄', id: 'once_more')],
      ]);
      expect(f.host.sent, [
        {'to': 'f_one', 'text': body},
      ]);
    },
  );
  test(
    'draft, changed addressee, conflicting copies, malformed quoted speech do not dispatch',
    () async {
      for (final (i, raw) in [
        '给小澄发私信，说“没有右引号',
        '给小澄发消息，发之前让我把把关',
        '给小澄发消息，写完给我看看再决定',
        '给小澄发私信，说“你好”，改为发给小舟。',
        '给小澄发私信，说“甲”。再给小澄发私信，说“乙”。',
      ].indexed) {
        await f.chat('鱼缸岛，$raw', [
          [phone('小澄')],
        ], id: 'ambiguous_$i');
        expect(f.host.sent, isEmpty, reason: raw);
      }
    },
  );
  test(
    'pending outcome blocks re-submission on restart without manufacturing success',
    () async {
      f.host.answers.add({});
      const user = '鱼缸岛，给小澄发私信，就说“谢谢你”';
      final facts = await f.chat(user, [
        [phone('小澄')],
        [phone('小澄', id: 'retry')],
      ]);
      expect(facts, contains('"status":"pending"'));
      expect(f.session.ungrounded('已经发出去了。'), isTrue);
      await f.chat(user, [
        [phone('小澄', id: 'reload')],
      ]);
      expect(f.host.sent, hasLength(1));
    },
  );
  test(
    'unsent read and approved nested invite remain independent; unknown fields are retained',
    () async {
      const meet = {'in_hours': 3, 'where': '旧书店', 'new_flag': true};
      await f.chat('鱼缸岛，给小澄发私信，就说“周末见”。再约她去书店。', [
        [
          call('look', 'fishbowl_town_phone'),
          call('invite', _friends, {
            'do': 'phone',
            'to': '小澄',
            'text': '草稿',
            'meet': meet,
          }),
        ],
      ]);
      expect(f.host.sent, [
        {'to': 'f_one', 'text': '周末见', 'meet': meet},
      ]);
    },
  );
  test(
    'a public caption can only authorize that post; unrelated likes and new flags survive',
    () async {
      const caption = '晚风吹到小镇了，明天有谁想去游戏厅？';
      final facts = await f.chat('鱼缸岛，发条鲸遇动态，只写“$caption”', [
        [
          call('post', _friends, {
            'do': 'jy',
            'jy': [
              {'do': 'post', 'text': '模型的草稿', 'extra': true},
              {'do': 'like', 'post': 'p_one'},
            ],
          }),
        ],
      ]);
      expect(f.host.invoked, hasLength(1), reason: facts);
      expect(f.host.invoked.single['args']['jy'], [
        {'do': 'post', 'text': caption, 'extra': true},
        {'do': 'like', 'post': 'p_one'},
      ]);
      expect(
        DshOwner.parse('鱼缸岛，给小澄发私信，说“$caption”').delivery(_friends, {
          'do': 'jy',
          'jy': [
            {'do': 'post', 'text': caption},
          ],
        })!.authorized,
        isEmpty,
      );
    },
  );
  test(
    'phone sent, meeting invitation, acceptance and read receipt remain distinct',
    () async {
      for (final outcome in ['sent', 'meet']) {
        f.host.answers.add({'ok': true, 'outcome': outcome});
        await f.chat('鱼缸岛，给小澄发私信，说“下午见”，再约她见面', [
          [
            call('ask', _friends, {
              'do': 'phone',
              'to': '小澄',
              'text': '下午见',
              'meet': {'in_hours': 3, 'where': '书店'},
            }),
          ],
        ], id: outcome);
        expect(f.session.ungrounded('我已经给小澄发了私信。'), isFalse);
        expect(f.session.ungrounded('我已发出见面邀请。'), outcome != 'meet');
        expect(f.session.ungrounded('我们已经约好了。'), isTrue);
        expect(f.session.ungrounded('对方已读。'), isTrue);
      }
    },
  );
}
