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
    'unverified recipients, withdrawals and pre-DSH queue rows stay inactive',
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
      final item = (await db.query('island_errands')).single;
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
