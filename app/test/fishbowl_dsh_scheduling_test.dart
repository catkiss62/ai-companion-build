import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'fishbowl_dsh_chat_test.dart' show IslandFixture, phone, call;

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

  test(
    'timed attendance starts exactly one official plan, even on a concurrent wake',
    () async {
      final facts = await f.chat('去鱼缸岛玩两小时', [
        [
          call('timer', 'app_island_timer', {'aim': '去书店坐坐'}),
        ],
      ]);
      expect(facts, contains('已开启限时上岛'));
      final session = await f.service.readActiveSession();
      expect(session?.duration, const Duration(hours: 2).inMilliseconds);
      final epoch = (await f.service.current())!['epoch'] as int;
      await f.service.acquireDshLease('n', epoch, 'active');
      await f.service.recordDshPoll('me', epoch, status: 200);
      await f.service.tickIslandSession(online: true);
      Future<void> start() => f.service.startDshSession(
        sessionRef: session!.ref,
        cancelled: () async => false,
      );
      await Future.wait([start(), start()]);
      await start();
      expect(f.host.invoked.single['name'], 'fishbowl_town_go');
      expect(f.host.invoked.single['args'], {'plan': '去书店坐坐'});
      await f.chat('鱼缸岛，提前结束', [
        [call('end', 'app_island_timer')],
      ], id: 'end');
      expect(await f.service.readActiveSession(), isNull);
    },
  );

  test('an occupied timer cannot swallow an immediate official trip', () async {
    await f.chat('去鱼缸岛玩两小时', [
      [
        call('timer', 'app_island_timer', {'aim': '书店'}),
      ],
    ], id: 'timer');
    const walk = {
      'world': {'do': 'walk', 'to': '市场', 'how': '开车', 'extraField': 1},
    };
    final facts = await f.chat('现在去鱼缸岛玩一小时', [
      [call('walk', 'fishbowl_isle_act', walk)],
    ], id: 'now');
    expect(f.host.invoked.single['args'], walk, reason: facts);
    expect(f.host.sent.single['world'], walk['world']);
    expect(facts, contains('已有活动'));
  });
  test(
    'invalid future windows and overlapping reservations never run early',
    () async {
      const walk = {
        'world': {'do': 'walk', 'to': '市场', 'how': '开车', 'extraField': 1},
      };
      for (final (id, words) in [
        ('first', '明天上午10点去鱼缸岛市场玩两小时'),
        ('overlap', '明天上午11点去鱼缸岛市场逛一小时'),
        ('invalid', '明天上午9点去鱼缸岛玩八小时'),
      ]) {
        await f.chat(words, [
          [call(id, 'fishbowl_isle_act', walk)],
        ], id: id);
        expect(f.host.invoked, isEmpty, reason: words);
      }
      final db = await f.store.db;
      expect(
        (await db.query('island_sessions')).single['go_args'],
        contains('extraField'),
      );
    },
  );
  test(
    'a confirmed id supports a delayed relay without losing the time condition',
    () async {
      await f.chat('鱼缸岛，明天给小澄发私信说「晚安」', [
        [phone('f_one')],
      ]);
      expect(f.host.sent, isEmpty);
      f.now = f.now.add(const Duration(days: 1));
      await tick();
      expect(f.host.sent, [
        {'to': 'f_one', 'text': '晚安'},
      ]);
    },
  );
  for (final enabledAtSend in [false, true]) {
    test(
      'owner schedules delivery while autonomous play is off (later enabled: $enabledAtSend)',
      () async {
        await f.store.autonomy('me', false);
        final facts = await f.chat('鱼缸岛，明天给小澄发私信说「晚安」', [
          [phone('小澄')],
        ]);
        expect(facts, contains('"queued":true'));
        if (enabledAtSend) await f.store.autonomy('me', true);
        await tick();
        expect(f.host.sent, isEmpty);
        f.now = f.now.add(const Duration(days: 1));
        await tick();
        expect(f.host.sent, [
          {'to': 'f_one', 'text': '晚安'},
        ]);
        if (!enabledAtSend) {
          await f.store.autonomy('me', true, binding: 'n');
          expect(await f.service.dshErrandStatus('n'), contains('岛服确认已发出'));
          await tick();
          expect(f.host.sent, hasLength(1));
        }
      },
    );
  }
  test(
    'switching off cancels only waiting messages and keeps sent evidence',
    () async {
      await f.service.synchronizeLineage('before');
      await f.chat('鱼缸岛，明天给小澄发私信说「早安」', [
        [phone('小澄')],
      ], id: 'sent');
      f.now = f.now.add(const Duration(days: 1));
      await tick();
      expect(f.host.sent, hasLength(1));
      await f.chat('鱼缸岛，明天给小舟发私信说「晚安」', [
        [phone('小舟')],
      ], id: 'waiting');
      expect(await f.service.setAutonomous('n', false), 1);
      final facts = await f.service.dshErrandFacts('n');
      expect(facts.singleWhere((e) => e.name == '小澄').sent, isTrue);
      expect(facts.singleWhere((e) => e.name == '小舟').line, contains('已撤回'));
      await f.service.consumeErrandReports('n', facts.where((e) => e.sent));
      await f.store.autonomy('me', true, binding: 'n');
      f.now = f.now.add(const Duration(days: 1));
      await tick();
      expect(f.host.sent, hasLength(1));
      final sent = (await f.service.dshErrandFacts('n', to: '小澄')).single;
      expect(sent.sent, isTrue);
      expect(sent.pendingReport, isFalse);
      final db = await f.store.db;
      expect(await db.query('island_errands', where: "task<>''"), isEmpty);
      await f.service.synchronizeLineage('restored');
      await f.store.autonomy('me', false, binding: 'n');
      await f.store.autonomy('me', true, binding: 'n');
      expect(await f.service.dshErrandFacts('n'), isEmpty);
      await tick();
      expect(f.host.sent, hasLength(1));
    },
  );
  test(
    'scheduled retry observes the official retry_at and binds the original id',
    () async {
      await f.chat('鱼缸岛，明天给小澄发私信说「晚安」', [
        [phone('小澄')],
      ]);
      f.now = f.now.add(const Duration(days: 1));
      final retry = f.now.add(const Duration(minutes: 10));
      f.host.answers.add({
        'ok': false,
        'state': 'refused',
        'retry_at': retry.millisecondsSinceEpoch ~/ 1000,
      });
      await tick();
      expect(f.host.sent, hasLength(1));
      f.now = retry.subtract(const Duration(seconds: 1));
      await tick();
      expect(f.host.sent, hasLength(1));
      f.host.peers['小澄'] = 'other_fish';
      f.now = retry;
      await tick();
      expect(f.host.sent, hasLength(2));
      expect(f.host.sent.last['to'], 'f_one');
    },
  );
  test(
    'authorized future DM uses the bound ID even after a display-name change and cannot be replayed',
    () async {
      final facts = await f.chat('鱼缸岛，明天给小澄发私信，就说“周末再见”', [
        [phone('小澄')],
      ]);
      expect(facts, contains('"queued":true'));
      expect(f.host.queries, ['小澄']);
      expect(f.session.ungrounded('我已经发出去了。'), isTrue);
      await tick();
      expect(f.host.sent, isEmpty);
      f.host.peers['小澄'] = 'f_other';
      f.now = f.now.add(const Duration(days: 1));
      await Future.wait([tick(), tick()]);
      await tick();
      expect(f.host.sent, [
        {'to': 'f_one', 'text': '周末再见'},
      ]);
      expect(await f.service.dshErrandStatus('n'), contains('岛服确认已发出'));
      final db = await f.store.db;
      expect((await db.query('island_errands')).single['task'], '');
    },
  );

  test(
    'unknown names await a verified peer while withdrawals and pre-DSH rows stay inactive',
    () async {
      final facts = await f.chat('鱼缸岛，明天给小新发消息，就说“你好”', [
        [phone('小新')],
      ]);
      expect(facts, contains('未能唯一核实'));
      await f.chat('鱼缸岛，明天给小舟发消息，就说“你好”', [
        [phone('小舟')],
      ], id: 'new');
      await f.chat('鱼缸岛，撤回给小舟的委托', [], id: 'cancel');
      final db = await f.store.db;
      final item = (await db.query(
        'island_errands',
        where: "phase='cancelled'",
      )).single;
      expect(item['phase'], 'cancelled');
      await db.insert('island_errands', {
        ...item,
        'ref': 'legacy',
        'task': '旧待办',
        'phase': 'open',
      });
      await db.insert('island_errand_people', {
        'ref': 'legacy',
        'peer': 'f_two',
        'name': '小舟',
        'incoming': 0,
        'kind': 'phone',
      });
      f.now = f.now.add(const Duration(days: 1));
      await tick();
      expect(f.host.sent, isEmpty);
      expect(
        (await db.query(
          'island_errands',
          where: "phase='open' AND ref!='legacy'",
        )),
        hasLength(1),
      );
      f.host.peers['小新'] = 'f_new';
      f.now = f.now.add(const Duration(minutes: 2));
      await tick();
      await tick();
      expect(f.host.sent, [
        {'to': 'f_new', 'text': '你好'},
      ]);
    },
  );

  test(
    'uncertain or expired scheduled deliveries are never automatically repeated',
    () async {
      await f.chat('鱼缸岛，明天给小桃发消息，就说“你好”', [
        [phone('小桃')],
      ]);
      final db = await f.store.db;
      await db.rawUpdate(
        "UPDATE island_errand_people SET stage='sending',retry=0",
      );
      f.now = f.now.add(const Duration(days: 1));
      await tick();
      await tick();
      expect(f.host.sent, isEmpty);
      expect(await f.service.dshErrandStatus('n'), contains('待核实'));
    },
  );
  test(
    'next encounter waits for a verified visit, afternoon waits until Beijing 13:00',
    () async {
      await f.chat('鱼缸岛，下次见面再给小澄发私信，说“你好”', [
        [phone('小澄')],
      ], id: 'later');
      await f.chat('鱼缸岛，明天下午再给小舟发私信，说“下午好”', [
        [phone('小舟')],
      ], id: 'afternoon');
      await f.chat('鱼缸岛，先帮我拟一条给小桃的私信', [
        [phone('小桃')],
      ], id: 'draft');
      expect(f.host.sent, isEmpty);
      final db = await f.store.db;
      expect(await db.query('island_errands'), hasLength(2));
      f.now = DateTime.utc(2026, 12, 15, 4, 59);
      await tick();
      expect(f.host.sent, isEmpty);
      f.now = f.now.add(const Duration(minutes: 1));
      await tick();
      await tick();
      expect(f.host.sent, [
        {'to': 'f_two', 'text': '下午好'},
      ]);
    },
  );
  test(
    'explicit withdrawal selects owner recipient and day, and ignores a different model target',
    () async {
      await f.chat('鱼缸岛，明天给小澄和小舟分别发私信，说“明天见”', [
        [phone('小澄'), phone('小舟')],
      ]);
      await f.chat('鱼缸岛，今天先别发给小澄的回复了。', [], id: 'today');
      await f.chat('鱼缸岛，不要取消给小澄的回复。', [], id: 'keep');
      final db = await f.store.db;
      expect(
        await db.query('island_errands', where: "phase='open'"),
        hasLength(2),
      );
      await f.chat('鱼缸岛，给小澄的回复，先别发了，等我通知。', [
        [phone('小舟')],
      ], id: 'stop');
      expect(
        await db.query('island_errands', where: "phase='open'"),
        hasLength(1),
      );
      f.now = f.now.add(const Duration(days: 1));
      await tick();
      expect(f.host.sent, [
        {'to': 'f_two', 'text': '明天见'},
      ]);
    },
  );
  test(
    'one message can contain both an immediate delivery and a scheduled delivery',
    () async {
      await f.chat('鱼缸岛，明天下午三点半再给小澄发私信，说“下次见”。现在给小舟发消息，说“回头见”', [
        [phone('小澄'), phone('小舟')],
      ]);
      expect(f.host.sent, [
        {'to': 'f_two', 'text': '回头见'},
      ]);
      f.now = DateTime.utc(2026, 12, 15, 7, 29);
      await tick();
      expect(f.host.sent, hasLength(1));
      f.now = f.now.add(const Duration(minutes: 1));
      await tick();
      expect(f.host.sent.last, {'to': 'f_one', 'text': '下次见'});
    },
  );
}
