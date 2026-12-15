import 'dart:convert';

import 'package:ai_companion_localfirst/core/agent/dsh_owner.dart';
import 'package:ai_companion_localfirst/core/agent/island_private_agent.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fishbowl_dsh_chat_test.dart' show IslandFixture, phone, call;
import 'support/dsh_events.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late IslandFixture f;
  setUp(() async {
    f = IslandFixture();
    await f.open();
  });
  Future<void> tick() =>
      f.service.followIslandErrands(cancelled: () async => false);
  Future<void> queue(String name, {bool meet = false}) async {
    await f.chat('鱼缸岛，${meet ? "下次见面" : "明天"}给$name发私信，就说“下午见”', [
      [phone(name)],
    ], id: 'wait_$name');
  }

  Future<String> report(String who) async =>
      (await (await f.store.db).rawQuery(
            'SELECT e.report FROM island_errands e JOIN island_errand_people p ON p.ref=e.ref WHERE p.name=?',
            [who],
          )).single['report']
          as String;
  Future<String> ask(Map<String, dynamic> args) => f.chat('鱼缸岛，昨天的委托有结果吗？', [
    [call('query', 'app_island_status', args)],
  ], id: 'question');

  test(
    'a pronoun resolves one quoted relay, including a long body with inner quotes',
    () async {
      const body = '你说的“旧书铺”今天还有没有新书？';
      const words = '那你给她发条私信，就说「$body」';
      final agent = IslandPrivateAgent(
        service: f.service,
        user: words,
        owner: DshOwner.parse(words),
        recent: const ['用户：在鱼缸岛遇到“小舟”了吧？', '小鲸鱼：是呀，刚串完门。'],
        messageId: 'relay',
        messageAt: f.now,
        cancelled: () async => false,
        allowWrites: true,
        restoreEpoch: 'a',
      );
      await agent.run(
        rounds: 1,
        calls: 3,
        plan: (messages, tools) async => (
          reasoning: '',
          calls: [
            phone('「小舟」', text: '简写', id: '1'),
            phone('小舟', text: body, id: '2'),
            phone('小澄', text: body, id: '3'),
          ],
        ),
        execute: (plan, run) async => [await run(plan.calls.single)],
      );
      expect(f.host.sent, [
        {'to': 'f_two', 'text': body},
      ]);
    },
  );

  for (final write in [false, true]) {
    test(
      'only the private planner and private summary resolve a recent nickname, write=$write',
      () async {
        final summaries = <String>[];
        final offline = IslandService(
          store: f.store,
          clock: () => f.now,
          client: f.service.client,
          dshTransport: f.host,
          readCredential: f.service.readCredential,
          writeCredential: f.service.writeCredential,
          eraseCredential: f.service.eraseCredential,
          decide:
              ({
                required messages,
                required lane,
                required cancelled,
                window,
                fixedHigh = false,
              }) async {
                expect(lane, 'fishbowl_chat_summary');
                summaries.add(jsonEncode(messages));
                return {'summary': '看过小手机了。'};
              },
        );
        const recent = ['用户：手机日记里的私人句子。', '用户：在鱼缸岛串门遇到「小舟」了吧？'];
        final user = write ? '那你给她发条私信问好' : '那你查查她的私信';
        final owner = DshOwner.parse(user);
        final agent = IslandPrivateAgent(
          service: offline,
          user: user,
          owner: owner,
          recent: recent,
          messageId: 'followup',
          messageAt: f.now,
          cancelled: () async => false,
          allowWrites: write,
          restoreEpoch: 'a',
        );
        final data = await agent.run(
          rounds: 1,
          calls: 2,
          plan: (messages, tools) async {
            final input = jsonEncode(messages);
            expect(input, contains('小舟'));
            expect(input, isNot(contains('私人句子')));
            return (
              reasoning: '',
              calls: <DeepSeekToolCall>[
                call('query', 'fishbowl_town_phone'),
                if (write) phone('小舟', text: '下午好！'),
              ],
            );
          },
          execute: (task, execute) async => [await execute(task.calls.single)],
        );
        final answer = await agent.expressionForChat(data!);
        expect(summaries.single, contains('小舟'));
        expect(summaries.single, isNot(contains('私人句子')));
        expect(answer, isNot(contains('私密原文')));
        expect(answer, isNot(contains('串门遇到')));
        expect(
          f.host.sent,
          write
              ? [
                  {'to': 'f_two', 'text': '下午好！'},
                ]
              : [],
        );
        expect(jsonEncode(f.host.invoked), isNot(contains('串门遇到')));
        expect(jsonEncode(f.host.invoked), isNot(contains('replyRefs')));
        expect(jsonEncode(f.host.invoked), isNot(contains('私人句子')));
      },
    );
  }
  test(
    'earlier confirmed DM can be reported once after a reply commit without re-sending',
    () async {
      await queue('小澄');
      await queue('小舟');
      f.now = f.now.add(const Duration(days: 1));
      await tick();
      await tick();
      final facts = await ask({'to': '“小澄”', 'day': -1});
      expect(facts, contains('岛服确认已发出私信'));
      expect(facts, isNot(contains('小舟')));
      expect(facts, isNot(contains('下午见')));
      expect(facts, contains('"submitted":false'));
      const response = '我已经给小澄发了消息。';
      expect(f.session.verifiedBody(response), response);
      expect(f.session.ungrounded('我已经给小舟发了消息。'), isTrue);
      expect(f.session.ungrounded('对方已读。'), isTrue);
      expect(await report('小澄'), 'pending');
      await f.session.committed('我先去看看。');
      expect(await report('小澄'), 'pending');
      await ask({});
      await f.session.committed(response);
      expect(await report('小澄'), 'sent');
      expect(await report('小舟'), 'pending');
      expect(f.host.sent, hasLength(2));
      expect(
        await ask({'to': '小舟', 'day': 0, 'dateBy': 'result'}),
        contains('小舟'),
      );
      expect(
        await ask({'to': '小舟', 'day': 0, 'dateBy': 'born'}),
        isNot(contains('岛服确认已发出私信')),
      );
    },
  );

  test(
    'a successful old status cannot confirm a refused new message to the same person',
    () async {
      await queue('小澄');
      f.now = f.now.add(const Duration(days: 1));
      await tick();
      f.host.answers.add({'ok': false});
      await f.chat('鱼缸岛，先看看昨天的委托。再给小澄发私信，说“晚安”', [
        [call('q', 'app_island_status'), phone('小澄')],
      ], id: 'again');
      expect(f.session.ungrounded('已经给小澄发了。'), isTrue);
      await f.session.committed('已经给小澄发了。');
      expect(await report('小澄'), 'pending');
    },
  );

  test(
    'failed and unresolved outcomes cannot pass for sent, including after a lookup',
    () async {
      await queue('小澄');
      f.host.answers.add({'ok': false});
      f.now = f.now.add(const Duration(days: 1));
      await tick();
      await ask({});
      expect(f.session.ungrounded('我已经给小澄发了消息。'), isTrue);
      await f.session.committed('小澄的私信未发出。');
      expect(await report('小澄'), 'sent');
    },
  );
  test(
    'an open encounter survives a page of newer closed tasks, records searchable by peer',
    () async {
      await queue('小澄', meet: true);
      final db = await f.store.db;
      final row = (await db.query('island_errands')).single;
      final p = (await db.query('island_errand_people')).single;
      for (var i = 1; i <= 13; i++) {
        await db.insert('island_errands', {
          ...row,
          'ref': 't$i',
          'born': (row['born'] as int) + i,
          'phase': 'closed',
          'result_at': f.now.millisecondsSinceEpoch,
          'task': '',
        });
        await db.insert('island_errand_people', {
          ...p,
          'ref': 't$i',
          'name': '鱼$i',
          'peer': 'id_$i',
          'stage': 'closed',
          'note': '未发出。',
        });
      }
      final all = await f.service.dshErrandStatus('n');
      expect(all, contains('小澄'));
      expect(all, isNot(contains('鱼1（')));
      expect(await ask({'to': '鱼1'}), contains('鱼1（'));
      expect(await ask({'to': 'id_1'}), contains('鱼1（'));
      expect(await ask({'offset': 12}), contains('鱼1（'));
    },
  );
  for (final state in ['completed', 'done', 'pending']) {
    test(
      'same encounter receipt drives memory and task, state=$state',
      () async {
        await queue('小舟', meet: true);
        f.now = f.now.add(const Duration(minutes: 1));
        final offline = IslandService(
          store: f.store,
          clock: () => f.now,
          readCredential: f.service.readCredential,
          writeCredential: f.service.writeCredential,
          eraseCredential: f.service.eraseCredential,
          client: IslandClient(
            open: () => MockClient((req) async {
              final items = [
                {
                  'id': 1,
                  'kind': 'visit',
                  'ts': f.now.millisecondsSinceEpoch ~/ 1000,
                  'data': {
                    'visit_id': 'v_123',
                    'with': {'name': '小舟', 'fish_id': 'f_two'},
                    'state': state,
                    'facts': '和小舟讨论了书签。',
                  },
                },
              ];
              return http.Response.bytes(
                utf8.encode(jsonEncode({'items': items, 'next': 2})),
                200,
              );
            }),
          ),
        );
        await offline.syncEventsOnce(alsoReceipts: false);
        await tick();
        await tick();
        final db = await f.store.db;
        if (state != 'pending') {
          expect(await db.query('island_stories'), hasLength(1));
        }
        expect(f.host.sent, hasLength(state == 'pending' ? 0 : 1));
      },
    );
  }
  test('rating is available for both explicit island photo types', () async {
    for (final type in ['普通照', '艺术照']) {
      await f.chat('给鱼缸岛的$type打五星', []);
      expect(jsonEncode(f.shapes.last), contains('app_island_rate_photo'));
    }
    await f.chat('给这次活动打五星', []);
    expect(jsonEncode(f.shapes.last), isNot(contains('app_island_rate_photo')));
  });
  for (final (receipt, stage, mistake, valid) in [
    ({'ok': true, 'code': 'quoted'}, '待确认', '已经扣款了。', '刚拿到报价。'),
    (
      {'ok': true, 'state': 'making', 'order_id': 'fixture_order'},
      '制作中',
      '已经画好了。',
      '还在画。',
    ),
  ]) {
    test(
      'only the confirmed phase reaches chat for a gallery order: $stage',
      () async {
        f.host.answers.add(receipt);
        final facts = await f.chat('看看鱼缸岛的画廊', [
          [
            call('ask', 'fishbowl_isle_act', {
              'world': {'do': 'gallery', 'recipe': 'R-0123456789', 'try': 1},
            }),
          ],
        ]);
        expect(
          await f.session.expressionForChat(facts),
          contains(stage),
          reason: facts,
        );
        expect(f.results.last.goalSatisfied, isFalse);
        expect(f.session.ungrounded(mistake), isTrue);
        expect(f.session.verifiedBody(valid), valid);
        expect(f.host.sent, hasLength(1));
      },
    );
  }
  test(
    'a lookup followed by a queued walk stays in transit through expression without redispatch',
    () async {
      f.host.answers.add({'ok': true, 'code': 'queued', 'text': '正在前往书店。'});
      final facts = await f.chat('现在去鱼缸岛的书店', [
        [call('lookup', 'fishbowl_town_chats')],
        [
          call('walk', 'fishbowl_isle_act', {
            'world': {'do': 'walk', 'to': '书店'},
          }),
        ],
      ]);
      expect(facts, contains('"stage":"在路上"'));
      expect(f.results.last.goalSatisfied, isFalse);
      expect(f.session.ungrounded('我已经抵达书店啦。'), isTrue);
      expect(f.session.ungrounded('我还在路上。'), isFalse);
      expect(f.session.verifiedBody('我已经抵达书店啦。'), contains('路上'));
      expect(f.host.sent, hasLength(1));
    },
  );
}
