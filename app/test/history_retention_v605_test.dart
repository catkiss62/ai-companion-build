import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/maintenance/cedar_thought_retention.dart';
import 'package:ai_companion_localfirst/core/memory/unfinished_thread_policy.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  final now = DateTime.now().toUtc();
  int ago(int days) => now.subtract(Duration(days: days)).millisecondsSinceEpoch;

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
  });
  tearDown(() async => db.closeForTesting());

  Future<void> open({String? id, String title = '一起修理天文望远镜',
      String topic = 'observatory', String detail = '用户决定试一下新镜片'}) =>
      db.upsertUnfinishedThread(id: id, title: title, detail: detail,
          topicKey: topic, importance: 0.61);

  test('concurrent opens, legacy twins, captions and same-topic siblings', () async {
    await Future.wait(List.generate(8, (_) => open()));
    expect(await db.activeUnfinishedThreads(), hasLength(1));
    await open(id: 'old');
    await open(id: 'other', title: '购买备用电池');
    expect(await db.relevantActiveUnfinishedThreads('望远镜'), hasLength(1));
    expect(await db.relevantActiveUnfinishedThreads(
        '[用户发送了一张表情包；索引说明：望远镜和电池]\n附言：回来了'), isEmpty);
    expect((await db.relevantActiveUnfinishedThreads(
        '[用户发送了一张表情包；索引说明：望远镜]\n附言：电池买了没')).single.id, 'other');
    await (await db.database).update('unfinished_threads', {
      'updated_at': ago(150), 'followup_due_at': ago(-2),
    }, where: 'id=?', whereArgs: ['old']);
    await db.retireStaleUnfinishedThreads(now: now);
    expect((await db.unfinishedThreadById('old'))!.followupDueAt, isNotNull);
    expect(await db.activeUnfinishedThreads(), hasLength(2));
    await db.resolveUnfinishedThreadById('other');
    await open(id: 'other');
    expect((await db.unfinishedThreadById('other'))!.status, 'resolved');
  });

  test('a fresh promise cannot consume a different task, replay or an unknown update', () async {
    await open(id: 'first');
    await db.upsertUnfinishedThread(opening: true, title: '买电池', detail: '两节',
        importance: .6, topicKey: 'observatory');
    await db.upsertUnfinishedThread(requireExisting: true, id: 'invented',
        title: '未授权', detail: '无匹配', importance: .6, topicKey: 'observatory');
    expect(await db.activeUnfinishedThreads(), hasLength(2));
    expect((await db.unfinishedThreadById('first'))!.title, contains('望远镜'));
    expect(await db.relevantActiveUnfinishedThreads('镜片'), hasLength(1));
    expect(await db.unfinishedThreadById('invented'), isNull);
  });

  test('old ambient suggestions retire without closing concrete plans', () async {
    const title = '有空在鱼缸岛多走走';
    expect(UnfinishedThreadPolicy.ambientIsland('island', title, '熟悉街道',
        userText: '明天帮我拍照'), isFalse);
    await open(id: 'ambient', title: title, detail: '熟悉街道');
    await open(id: 'task', title: '去鱼缸岛港口碰面', detail: '约好去港口拍照');
    await (await db.database).update('unfinished_threads', {'updated_at': ago(2)});
    expect((await db.retireStaleUnfinishedThreads(now: now)).single.id, 'ambient');
    expect((await db.activeUnfinishedThreads()).single.id, 'task');
  });

  test('game cleanup honors queue, reports, dormancy, source and ownership', () async {
    final sql = await db.database;
    for (final name in ['old', 'active', 'fixation', 'queued', 'pending', 'new',
        'late', 'terminal', 'other', 'held', 'report', 'strong', 'delivered']) {
      final id = name == 'report' ? 'cedar-report:x' : 'cedar-play-$name';
      await sql.insert('thoughts', {
        'id': id, 'text': 'test', 'drive_key': 'curiosity',
        'born_at': ago(70), 'updated_at': ago(name == 'new' ? 29 : 30),
        'kind': name == 'fixation' ? 'fixation' : 'flit',
        'strength': name == 'strong' ? .9 : .11,
        'lifecycle_state': name == 'active' ? 'active' : 'dormant',
        'source': name == 'other' ? 'other' :
            'mcp/cedar_game:maze:play-$name${name == 'terminal' ? ':terminal:end' : ''}',
        'topic_key': 'cedar_game:maze',
        if (name == 'late') 'last_fed_at': ago(5),
        if (name == 'held') 'snoozed_until': ago(-1),
        if (name == 'delivered') 'last_outbound_message_id': 'sent',
      });
    }
    await db.setSetting('cedar_toy_pending_direct_shares_v1', jsonEncode(['cedar-play-queued']));
    await db.setSetting('cedar_live_share_v1', '{"maze":{"pending":"cedar-play-pending"}}');
    final fence = (await db.captureBrainWorkFence())!;
    await db.setSetting('transfer_lock', '1');
    expect(await CedarThoughtRetention.prune(db, fence, now), 0);
    await db.setSetting('transfer_lock', '0');
    expect(await CedarThoughtRetention.prune(db, fence, now), 1);
    expect(await db.thoughtById('cedar-play-old'), isNull);
    expect(await CedarThoughtRetention.prune(db, fence, now), 0);
    expect(await sql.query('thoughts'), hasLength(12));
  });

  test('split long breaks without consuming the next group or losing pending rows', () async {
    for (final days in [45, 4]) {
      for (var i = 0; i < 16; i++) {
        await db.insertMessage(ChatMessage(
          id: '$days-$i', role: 'user', content: '第 $i 条普通对话',
          createdAt: DateTime.fromMillisecondsSinceEpoch(ago(days) + i),
        ));
      }
    }
    final fence = (await db.captureBrainWorkFence(settingKeys: const [
      'conversation_context_reset_at', 'conversation_context_reset_count']))!;
    for (final days in [45, 4]) {
      final work = (await db.prepareConversationSummary(workFence: fence))!;
      expect(work.materials, hasLength(16));
      expect(work.materials.first.message.id, '$days-0');
      expect(await db.commitConversationSummaryIfCurrent(work: work, summary: '摘要 $days'), isTrue);
    }
    expect(await db.prepareConversationSummary(workFence: fence), isNull);
  });

  test('device sweep keeps receipts needed for money, binding and ongoing work', () async {
    final local = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false, version: 9,
          onCreate: (d, _) => IslandStore.create(d)));
    addTearDown(local.close);
    final store = IslandStore(open: () async => local);
    Future<void> profile(bool active) async {
      await store.save('fish', {
        'id': 'fish', 'bondsOwner': 'current', 'bondsAt': ago(0),
        'promises': [if (active) {'due': ago(-1), 'what': '赴约'}],
      }, now);
    }
    await profile(true);
    await store.setEnabled('fish', true);
    final epoch = (await store.profile('fish', withBudget: false))['epoch'] as int;
    Future<int> sweep(int day, {bool stale = false}) => IslandHistoryRetention.sweep(local,
        fish: 'fish', epoch: stale ? epoch + 1 : epoch, lineage: '',
        now: now.add(Duration(days: day)));
    Future<void> receipt(String id, int days, {String fish = 'fish',
        String label = '已完成', String action = '岛上社交', String spent = ''}) async {
      await local.insert('receipts', {'fish': fish, 'rid': 'event:$id', 'at': ago(days),
        'label': label, 'action': action, 'detail': 'test', 'spent': spent},
        conflictAlgorithm: ConflictAlgorithm.replace);
    }
    Future<void> story(String id, int days, {String kind = 'social'}) async {
      await local.insert('island_stories', {'fish': 'fish', 'rid': 'event:$id',
          'at': ago(days), 'kind': kind, 'detail': 'test'},
          conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    await story('old', 7);
    await story('fresh', 2);
    await story('picture', 16, kind: 'media');
    await receipt('old', 14);
    await receipt('old', 15, fish: 'second');
    await receipt('money', 40, spent: '1');
    await receipt('trip', 40, action: 'isle:drive');
    await receipt('job', 40, label: '进行中');
    await receipt('reminder', 3, action: '约定提醒', label: '约定提醒');
    await receipt('fresh', 2);
    expect(await sweep(0, stale: true), 0);
    expect(await sweep(0), 2);
    final keys = await local.query('island_history_keys');
    expect(keys.single['lane'], 3);
    await story('old', 0);
    await receipt('old', 0);
    expect(await local.query('island_stories'), hasLength(2));
    expect(await local.query('receipts'), hasLength(6));
    await profile(false);
    expect(await sweep(0), 0);
    await local.insert('island_meeting_checks',
        {'fish': 'fish', 'ref': 'past', 'due': ago(4)});
    await local.insert('island_meeting_checks',
        {'fish': 'fish', 'ref': 'future', 'due': ago(-5)});
    await local.insert('island_meeting_checks',
        {'fish': 'second', 'ref': 'past', 'due': ago(4)});
    expect(await sweep(1), 1);
    expect(await local.query('island_meeting_checks'), hasLength(2));
    expect(await local.query('receipts'), hasLength(5));
    await receipt('old', 0, spent: '2');
    expect(await local.query('receipts'), hasLength(6));
  });
}
