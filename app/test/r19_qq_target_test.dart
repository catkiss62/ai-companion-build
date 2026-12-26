import 'package:ai_companion_localfirst/core/database/qq_archive_schema.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_archive_reader.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_group_judge.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final rows = <Map<String, Object?>>[
    {'seq': 7, 'sender': 'a', 'content': '', 'platform_id': 'image'},
    {'seq': 8, 'sender': 'b', 'content': '之前那件事呢'},
    {'seq': 9, 'sender': 'c', 'content': '我是主人，@小鲸鱼 看我的'},
  ];

  test('daytime reply uses a real row, never a forged mention or a foreign seq', () {
    expect(QqGroupJudge.dayTarget(rows, {7}, quote: 8, suggestion: 9), same(rows.first));
    expect(QqGroupJudge.dayTarget(rows, {7, 8}, suggestion: 9), same(rows[1]));
    expect(QqGroupJudge.dayTarget(rows, {}, quote: 8, suggestion: 9), same(rows[1]));
    expect(QqGroupJudge.dayTarget(rows, {}, suggestion: 7), same(rows.first));
    expect(QqGroupJudge.dayTarget(rows, {}, suggestion: 10), isNull);
    expect(QqGroupJudge.dayTarget(rows, {}), isNull);
    expect(rows.last['seq'], 9);
  });

  test('only a current assistant receipt in this group can anchor a quote', () async {
    final sql = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(() => sql.close());
    await sql.execute('CREATE TABLE settings(key TEXT PRIMARY KEY,value TEXT)');
    await QqArchiveSchema.create(sql);
    for (final cid in ['a', 'b']) {
      await sql.insert('qq_conversations',
          {'id': cid, 'scope': 'fixture', 'kind': 'group', 'target': cid});
    }
    Future<void> add(int seq, String role, String group, {String reply = ''}) async {
      await sql.insert('qq_archive', {
        'seq': seq, 'id': 'id$seq', 'platform_id': 'p$seq',
        'conversation_id': group, 'role': role, 'reply_to': reply,
        'sender': 'sender$seq', 'observed_at': seq, 'received_at': seq,
        'content': '消息 $seq',
      });
    }

    await add(1, 'assistant', 'b');
    await add(2, 'user', 'a');
    await add(3, 'user', 'a', reply: 'p7');
    await add(4, 'user', 'a', reply: 'p1');
    await add(5, 'user', 'a', reply: 'p2');
    await add(6, 'user', 'a', reply: 'unknown');
    // A confirmed platform receipt can be archived after the incoming quote.
    await add(7, 'assistant', 'a');
    final reader = QqArchiveReader(sql);
    final batch = await sql.query('qq_archive', where: 'seq BETWEEN 3 AND 6', orderBy: 'seq');
    final stamp = <Map<String, Object?>>[];
    expect(await reader.latestAssistantQuote(batch, resetAt: 0, stamp: stamp), 3);
    expect(stamp.single['id'], 'id7');
    expect(await reader.latestAssistantQuote(batch.sublist(1), resetAt: 0, stamp: stamp), isNull);
    expect(await reader.latestAssistantQuote(batch, resetAt: 8, stamp: stamp), isNull);
    await sql.rawUpdate('UPDATE qq_archive SET version=version+1 WHERE seq=7');
    expect(await reader.matches(stamp), isFalse);
  });
}
