import 'dart:convert';

import 'package:ai_companion_localfirst/core/agent/agent_tool_runner.dart';
import 'package:ai_companion_localfirst/core/agent/island_private_agent.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_chat.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_owner_request.dart';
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
  const body = '昨天一起玩得很开心！下次再见，今天不需要等我。';
  const instruction = '你给小澄发私信，就说“$body”';
  const context = '话说，鱼缸岛下午小澄跟你发消息，当时因为这边拦截没有发出去。\n\n';
  const message = '$context$instruction';
  const char = '鱼缸岛，小鲸鱼，';
  for (final user in [
    message,
    '$char给小澄发私信吧，就说“$body”',
    '$char给小澄回个消息，说“$body”',
    '$char回复小澄的私信，内容是「$body」',
    '先查一下鱼缸岛私信，再给小澄发一句“$body”',
  ]) {
    test('one explicit relay binds only its target and literal: $user', () {
      expect(IslandOwnerRequest.message(user)?.quote, body);
      expect(IslandOwnerRequest.phoneTarget(user), '小澄');
      expect(IslandChat.relevant(user, [], false), isTrue);
      expect(IslandChat.direct(user, [], false), isTrue);
      expect(IslandChat.readOnly(user), isFalse);
      expect(IslandChat.ownerMention(user, []), isTrue);
      expect(IslandChat.allowsTiming(user, 'phone', null), isTrue);
      expect(IslandChat.allowsTiming(user, 'post', null), isFalse);
      expect(IslandChat.errandOperation(user, []), isNull);
    });
  }

  test('routing never derives the place from the content alone', () {
    const user = '给小澄发私信，就说“过阵子一起去鱼缸岛看看。”';
    expect(IslandChat.ownerMention(user, []), isFalse);
    expect(IslandChat.direct(user, [], false), isFalse);
    expect(IslandChat.relevant('去微信群给小澄发私信', ['鱼缸岛'], false), isFalse);
    expect(
      IslandChat.relevant('给小澄发私信，就说“明天见”', ['鱼缸岛', '换个话题'], false),
      isFalse,
    );
  });

  test(
    'an explicit batch never manufactures recipients from the body or a draft',
    () {
      for (final user in [
        '鱼缸岛，给小澄和小舟分别发私信，就说“晚安”',
        '鱼缸岛，给小澄、小舟各发一条私信，内容是“晚安”',
        '鱼缸岛，给小澄发消息，就说“晚安”。再给小舟发私信，就说“晚安”',
      ]) {
        final all = IslandOwnerRequest.phoneBatch(user);
        expect(all.map((r) => r.to), ['小澄', '小舟'], reason: user);
        expect(IslandOwnerRequest.blocked(user), isFalse, reason: user);
        expect(IslandChat.readOnly(user), isFalse, reason: user);
        expect(IslandChat.direct(user, [], false), isTrue, reason: user);
        expect(
          IslandChat.allowsTiming(user, 'phone', null),
          isTrue,
          reason: user,
        );
        for (final row in all) {
          expect(IslandOwnerRequest.phoneTarget(row.command), row.to);
          expect(IslandOwnerRequest.message(row.command)?.quote, '晚安');
        }
      }
      final separate = IslandOwnerRequest.phoneBatch(
        '鱼缸岛，给小澄发私信，说“别担心！再给小星发消息也行”。然后给小舟发消息，说“周末见！”',
      );
      expect(
        separate.map((r) => IslandOwnerRequest.message(r.command)?.quote),
        ['别担心！再给小星发消息也行', '周末见！'],
      );
      for (final user in [
        '鱼缸岛，给小澄发私信，说“明天再给小舟发消息。”',
        '鱼缸岛，给小澄发私信，说“你好”。再给小舟发私信，说“晚安”，先不发。',
        '鱼缸岛，给小澄发私信，就说“你好”。改给小舟发。',
        '鱼缸岛，给小澄和小澄分别发私信，就说“晚安”',
        '鱼缸岛，给小澄和小舟发私信',
        '鱼缸岛，给小澄发私信，再给小舟发一条。',
        '如果今天遇到她们，给小澄和小舟分别发私信，就说“晚安”',
      ]) {
        expect(IslandOwnerRequest.phoneBatch(user), isEmpty, reason: user);
      }
    },
  );

  test(
    'recent island photo, bare rating and unrelated reviews are distinct',
    () {
      expect(IslandChat.rating('给鱼缸岛照片打4星', []), isTrue);
      for (final user in ['4星', '四星', '⭐⭐⭐⭐']) {
        const recent = ['小鲸鱼：鱼缸岛的照片刚洗好。'];
        expect(IslandChat.rating(user, recent), isTrue);
        expect(IslandChat.direct(user, recent, false), isTrue);
        expect(IslandChat.rating(user, []), isFalse);
        expect(IslandChat.rating(user, ['刚才鱼缸岛的朋友给我送贺卡了']), isFalse);
        expect(IslandChat.rating(user, [...recent, '用户：换个话题，电影看完了']), isFalse);
      }
      expect(IslandChat.rating('这部电影给4星', ['鱼缸岛照片']), isFalse);
    },
  );

  test(
    'ordinary social requests reach their tool stage and literal dates stay in the body',
    () {
      for (final user in [
        '鱼缸岛，送一张贺卡给阿新。',
        '鱼缸岛，帮小澄过生日。',
        '岛上组织一场聚会。',
        '鱼缸岛，约小澄出游。',
        '鱼缸岛，请登日报祝福。',
        '鲸遇，拒绝认识小澄。',
        '鱼缸岛，配图发动态。',
        '鱼缸岛，报名参加钓鱼比赛。',
      ]) {
        expect(IslandChat.direct(user, [], false), isTrue, reason: user);
      }
      expect(
        IslandChat.allowsTiming('鱼缸岛，给小澄送贺卡，写“明天等我哦”', 'gift', null),
        isTrue,
      );
      expect(
        IslandChat.allowsTiming('鱼缸岛，明天给小澄送贺卡，写“你好”', 'gift', null),
        isFalse,
      );
    },
  );

  test(
    'an immediate operation only uses the owner-specified target and venue',
    () {
      expect(IslandImmediate.requested('鱼缸岛，用两元饭票兑换鲸币', 'fx_buy', '2'), {
        'do': 'fx_buy',
        'yuan': 2,
      });
      expect(IslandImmediate.requested('鱼缸岛，去晴天咖啡买杯拿铁', 'treat_self', '拿铁'), {
        'do': 'treat_self',
        'shop': '晴天咖啡',
        'item': '拿铁',
      });
      expect(
        IslandImmediate.requested('鱼缸岛，在s_12345678买杯拿铁', 'treat_self', '拿铁'),
        {'do': 'treat_self', 'shop': 's_12345678', 'item': '拿铁'},
      );
      expect(IslandImmediate.requested('鱼缸岛，玩一局跳舞机', 'arcade', '跳舞机'), {
        'do': 'arcade',
        'machine': '跳舞机',
      });
      for (final raw in [
        '鱼缸岛，买杯拿铁吗？',
        '鱼缸岛，去给阿鲸买杯拿铁',
        '鱼缸岛，去晴天咖啡别买拿铁',
        '鱼缸岛，明天买杯拿铁',
        '鱼缸岛，买杯拿铁，最多3鲸币',
        '鱼缸岛，买杯奶茶',
      ]) {
        expect(
          IslandImmediate.requested(raw, 'treat_self', '拿铁'),
          isNull,
          reason: raw,
        );
      }
    },
  );

  group('outbound phone payload from a real chat request', () {
    final now = DateTime.utc(2026, 12, 13, 12);
    late IslandService service;
    final sent = <Map>[];
    var run = 0;
    const peer = {'fish_id': 'f_1', 'name': '小澄'};
    const second = {'fish_id': 'f_2', 'name': '小舟'};
    var known = true;
    setUp(() async {
      sent.clear();
      known = true;
      final db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          singleInstance: false,
          version: 13,
          onCreate: (db, _) => IslandStore.create(db),
        ),
      );
      addTearDown(db.close);
      final store = IslandStore(open: () async => db);
      await store.save('me', {'id': 'me', 'name': '小蓝'}, now);
      await store.setEnabled('me', true);
      await store.autonomy('me', true);
      service = IslandService(
        store: store,
        clock: () => now,
        readCredential: () async => '{"id":"me","nonce":"n","token":"offline"}',
        writeCredential: (_) async {},
        eraseCredential: () async {},
        client: IslandClient(
          open: () => MockClient((req) async {
            final path = req.url.pathSegments.last;
            if (req.method == 'POST' && path == 'jingyu') {
              final body = jsonDecode(utf8.decode(req.bodyBytes)) as Map;
              final action = (body['jy'] as List).single as Map;
              sent.add(action);
              return http.Response.bytes(
                utf8.encode(
                  jsonEncode({
                    'ok': true,
                    'receipts': [
                      {'do': action['do'], 'ok': true},
                    ],
                  }),
                ),
                200,
              );
            }
            final result = switch (path) {
              'status' => {
                'fish_id': 'me',
                'town_name': '小蓝',
                'outside_state': 'in_town',
              },
              'settings' => {
                'settings': {'phone': true, 'paused': false},
              },
              'bonds' => {
                'friends': [if (known) peer, second],
              },
              'jingyu' => {'ok': true, 'text': '动态：小舟 今天钓到一条大鱼（m1）'},
              'visits' => {
                'ok': true,
                'fish_id': 'me',
                'visits': [
                  {'visit_id': 'v_01', 'state': 'ended', 'with': peer},
                ],
              },
              'record' => {'ok': true, 'fish_id': 'me', 'recent': []},
              'phone' =>
                req.method == 'POST'
                    ? {'ok': true, 'outcome': 'sent'}
                    : {'ok': true, 'threads': []},
              _ => throw StateError('unexpected endpoint $path'),
            };
            if (req.method == 'POST' && path == 'phone') {
              sent.add(jsonDecode(utf8.decode(req.bodyBytes)) as Map);
            }
            return http.Response.bytes(utf8.encode(jsonEncode(result)), 200);
          }),
        ),
      );
    });
    Future<void> send(String user, {String to = '小澄'}) async {
      await IslandChat.answer(
        user,
        const [],
        routed: false,
        service: service,
        userMessageId: 'owner-${++run}',
        userAt: now,
        allowWrites: true,
        requestedPlan: {
          'social': {'kind': 'phone', 'to': to, 'text': '晚安'},
        },
        cancelled: () async => false,
      );
    }

    group('private agent binds each action to its own recipient and receipt', () {
      late AgentToolRunner runner;
      setUp(() async {
        FlutterSecureStorage.setMockInitialValues({});
        final app = await AppDatabase.createForTesting(databaseFactoryFfi);
        addTearDown(app.closeForTesting);
        runner = AgentToolRunner(db: app, android: AndroidBridge.instance);
      });
      DeepSeekToolCall phone(String to) => DeepSeekToolCall(
        id: 'call_phone_$to',
        name: 'fishbowl_friends',
        arguments: jsonEncode({'op': 'phone', 'to': to, 'text': '晚安'}),
      );
      final like = DeepSeekToolCall(
        id: 'call_like',
        name: 'fishbowl_jingyu',
        arguments: jsonEncode({'op': 'like', 'to': '小舟'}),
      );
      Future<void> ask(String user, List<List<DeepSeekToolCall>> steps) async {
        const id = 'multi-1';
        var offset = 0;
        final agent = IslandPrivateAgent(
          service: service,
          user: user,
          recent: const [],
          messageId: id,
          messageAt: now,
          cancelled: () async => false,
          routed: false,
          allowWrites: true,
          restoreEpoch: 'test-epoch',
        );
        await agent.run(
          rounds: 4,
          calls: 6,
          plan: (_, _) async => (
            reasoning: '',
            calls: steps.isEmpty ? <DeepSeekToolCall>[] : steps.removeAt(0),
          ),
          execute: (task, execute) async {
            final result = await runner.runPlan(
              task,
              userMessageId: id,
              eventScopeId: 'job_$id',
              latestUserText: user,
              privateIslandExecutor: execute,
              callIndexOffset: offset,
            );
            offset += result.length;
            return result;
          },
        );
      }

      test(
        'two individually worded sends ignore duplicate calls and retries',
        () async {
          const command = '鱼缸岛，给小澄发私信，就说“今晚不用等我”。再给小舟发私信，就说“周末见”';
          await ask(command, [
            [phone('小澄')],
            [phone('小澄')],
            [phone('小舟')],
          ]);
          expect(sent.map((r) => [r['to'], r['text']]), [
            ['f_1', '今晚不用等我'],
            ['f_2', '周末见'],
          ]);
          await ask(command, [
            [phone('小舟'), phone('小澄')],
          ]);
          expect(sent, hasLength(2));
        },
      );
      test(
        'two calls of the same tool in one plan may send one literal to each fish',
        () async {
          await ask('鱼缸岛，给小澄和小舟分别发私信，就说“谢谢你今天的招呼”', [
            [phone('小澄'), phone('小舟')],
          ]);
          expect(sent.map((r) => [r['to'], r['text']]), [
            ['f_1', '谢谢你今天的招呼'],
            ['f_2', '谢谢你今天的招呼'],
          ]);
        },
      );
      test(
        'a private message and a like never share their target or content',
        () async {
          await ask('鱼缸岛，给小澄发私信，就说“明天见”。然后给小舟最新的鲸遇动态点个赞', [
            [phone('小澄'), like],
          ]);
          expect(sent, hasLength(2));
          expect(sent.first['to'], 'f_1');
          expect(sent.first['text'], '明天见');
          expect(sent.last['do'], 'like');
          expect(sent.last['post'], 'm1');
          expect(sent.last.containsKey('text'), isFalse);
        },
      );
      test(
        'a plan cannot send an unrequested action or imply a missing call',
        () async {
          await ask('鱼缸岛，给小澄和小舟分别发私信，就说“谢谢你今天的招呼”', [
            [like, phone('小澄')],
          ]);
          expect(sent.single, {'to': 'f_1', 'text': '谢谢你今天的招呼'});
        },
      );
      test('a veto outside a batch still stops both sends', () async {
        await ask('鱼缸岛，给小澄发私信，就说“明天见”。再给小舟发私信，说“晚安”，先等等，别发。', [
          [phone('小澄'), phone('小舟')],
        ]);
        expect(sent, isEmpty);
      });
    });
    test(
      'a known friend and a former visitor can receive a complete literal',
      () async {
        for (final isKnown in [true, false]) {
          known = isKnown;
          for (final text in [
            body,
            '你等我一会儿，我在路上',
            '今晚去游戏厅吗？',
            '我在看B站',
            '刚才小舟说得对',
            '明天不用等我啦',
          ]) {
            final count = sent.length;
            await send('$context你给小澄回个消息，就说“$text”');
            expect(sent, hasLength(count + 1), reason: text);
            expect(sent.last['to'], 'f_1');
            expect(sent.last['text'], text);
          }
        }
      },
    );
    test(
      'surrounding veto, wrong peer and private content do not send',
      () async {
        for (final user in [
          '鱼缸岛，如果刚才她来了，$instruction',
          '鱼缸岛，她说，$instruction',
          '鱼缸岛，小舟刚才说，$instruction',
          '鱼缸岛，刚才收到的原文如下，$instruction',
          '鱼缸岛，昨天有人让我转告，$instruction',
          '鱼缸岛，只是问问，昨天说的这个操作，$instruction',
          '鱼缸岛，我在举例，刚才，$instruction',
          '鱼缸岛，明天下午，$instruction',
          '鱼缸岛，刚刚收到消息，先别发，$instruction',
          '鱼缸岛，我想看草稿，不要执行。$instruction',
          '鱼缸岛，给小澄发消息，就说“你好”，改为给小舟。',
          '鱼缸岛，给小澄发消息，就说“接入码是机密”。',
          '$message，先给我确认。',
        ]) {
          await send(user);
          expect(sent, isEmpty, reason: user);
        }
        await send(message, to: '小舟');
        expect(sent, isEmpty);
      },
    );
  });
}
