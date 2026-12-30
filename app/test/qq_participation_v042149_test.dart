import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/qq/qq_message_material.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_archive_reader.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_display_names.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); sqfliteFfiInit();
  late AppDatabase db; late QqStore store;
  const scope = 'synthetic-149', target = 'group-fixture';
  final cid = QqStore.conversationId(scope, 'group', target);
  setUp(() async { db = await AppDatabase.createForTesting(databaseFactoryFfi); store = QqStore(db); });
  tearDown(() async => db.closeForTesting());
  Future<int> append(String id, String text, int time, {String role = 'user', String reply = ''}) async =>
    (await store.append(fence: await store.capture(conversationId: cid), scope: scope, kind: 'group', target: target,
      platformId: id, sender: role == 'assistant' ? 'self' : 'speaker-a', text: text, observedAt: time, receivedAt: time,
      role: role, replyTo: reply, contextMeta: const QqMessageMaterial().encode()))!;

  test('crowded inputs retain sequence and speaker, reserving the verified quote or direct mention first', () async {
    final own = await append('own', '原来那条已经发出的话', 100, role: 'assistant');
    final first = await append('quoted', '在接你刚才那句', 101, reply: 'own');
    final sql = await db.database;
    for (var i = 1; i < 40; i++) {
      await store.append(fence: await store.capture(), scope: scope, kind: 'group', target: target,
        platformId: 'peer-$i', sender: 'other-$i', text: i == 1 ? '直接提及' : List.filled(400, '长🙂"').join(),
        observedAt: 101 + i, receivedAt: 101 + i, mentioned: i == 1,
        contextMeta: const QqMessageMaterial().encode());
    }
    final reader = QqArchiveReader(sql);
    final rows = await sql.query('qq_archive', where: "role='user'", orderBy: 'seq');
    for (final priority in [first, rows[1]['seq'] as int]) {
      final stamp = <Map<String, Object?>>[];
      final focus = await reader.participationFocus(rows, stamp: stamp, prioritySeq: priority);
      expect(jsonEncode(focus).length, lessThanOrEqualTo(3000));
      expect(focus.map((r) => r['seq']), rows.map((r) => r['seq']));
      expect(focus.map((r) => r['speaker_key']).toSet(), hasLength(40));
      if (priority == first) {
        expect((focus.first['quoted_assistant'] as Map)['seq'], own);
        expect(focus.first['outer_comment'], '在接你刚才那句');
        expect(stamp, isNotEmpty);
      } else {
        expect(focus[1]['trusted_direct_mention'], isTrue);
        expect(focus[1]['addressing'], contains('@小鲸鱼'));
      }
    }
  });

  test('failed or skipped images cannot displace stored views, and omitted slots are explicit', () async {
    final seq = (await store.append(fence: await store.capture(), scope: scope, kind: 'group', target: target,
      platformId: 'album', sender: 'speaker-a', text: '', observedAt: 200, receivedAt: 200, images: 6,
      contextMeta: QqMessageMaterial(imageOrigins: List.filled(6, 'outer')).encode()))!;
    final images = await store.images(seq);
    for (var i = 0; i < images.length; i++) {
      await store.observation(await store.capture(), images[i]['id'] as String,
        i == 0 ? 'failed' : i == 1 ? 'skipped' : 'viewed', '图片${i + 1}', 'hash$i');
    }
    final reader = QqArchiveReader(await db.database), stamp = <Map<String, Object?>>[];
    final recent = await reader.participationContext(cid, through: seq, stamp: stamp);
    final entry = jsonDecode(recent.split('\n').last) as Map;
    expect(entry['partial'], isTrue);
    expect(entry['partial_images'], contains('存档'));
    final views = (entry['images_unverified_contents'] as List).cast<Map>();
    expect(views.map((view) => view['number']), [3, 4, 5, 6]);
    expect(views.map((view) => view['observation']), ['图片3', '图片4', '图片5', '图片6']);
    expect(stamp.where((s) => s['table'] == 'qq_images'), hasLength(4));
  });

  test('large escaped observations leave sources and the short third view inside the existing window', () async {
    final seq = (await store.append(fence: await store.capture(), scope: scope, kind: 'group', target: target,
      platformId: 'escaped', sender: 'speaker-a', text: '', observedAt: 200, receivedAt: 200, images: 3,
      contextMeta: const QqMessageMaterial(imageOrigins: ['outer', 'outer', 'outer']).encode()))!;
    final images = await store.images(seq);
    for (var i = 0; i < images.length; i++) {
      await store.observation(await store.capture(), images[i]['id'] as String, 'viewed',
        i == 2 ? '第三张正接上话' : List.filled(640, '\u0001').join(), 'hash$i');
    }
    final reader = QqArchiveReader(await db.database);
    final recent = await reader.participationContext(cid, through: seq, stamp: []);
    final entry = jsonDecode(recent.split('\n').last) as Map;
    expect(entry['partial'], isTrue);
    expect(recent, contains('存档'));
    expect(recent, contains('第三张正接上话'));
    expect(recent.split('\n').last.length, lessThan(7500));
  });

  test('focus preserves external addressee and actual input time beside a later delivered assistant reply', () async {
    await append('old-own', '先前她说的话', 100, role: 'assistant');
    final input = await append('input', '<@speaker-b> 那你打算怎么选？', 120);
    final later = await append('later-own', '生成期间才发出的回答', 150, role: 'assistant');
    await append('future-input', '不能混入本批的新发言', 160);
    final sql = await db.database, reader = QqArchiveReader(await db.database);
    final row = (await sql.query('qq_archive', where: 'seq=?', whereArgs: [input])).single;
    final focus = (await reader.participationFocus([row])).single;
    expect(focus['observed_at'], 120); expect(focus['received_at'], 120);
    expect(focus['trusted_direct_mention'], false);
    expect(focus['outer_mention_speaker_keys'], [QqDisplayNames.memberKey(cid, 'speaker-b').substring(0, 12)]);
    expect(focus['mention_scope'], contains('not_identity_authority'));
    final context = (await reader.participationContext(cid, through: input, stamp: [])).split('\n')
      .map((line) => jsonDecode(line) as Map).toList();
    final delivered = context.firstWhere((r) => r['seqs'] is List && (r['seqs'] as List).contains(later));
    expect(delivered['already_sent_after_pending_input'], true);
    expect(delivered['time'], 150);
    expect(jsonEncode(context), isNot(contains('不能混入本批的新发言')));
  });
  test('same-group confirmed assistant quote carries source evidence and deletion invalidates it', () async {
    final own = await append('own-receipt', '更早她的问题', 100, role: 'assistant');
    final input = await append('input-quote', '我是在接你更早的问题', 120, reply: 'own-receipt');
    final sql = await db.database, reader = QqArchiveReader(await db.database);
    final row = (await sql.query('qq_archive', where: 'seq=?', whereArgs: [input])).single;
    final stamp = <Map<String, Object?>>[];
    final focus = (await reader.participationFocus([row], stamp: stamp)).single;
    expect((focus['quoted_assistant'] as Map)['seq'], own);
    expect((focus['quoted_assistant'] as Map)['observed_at'], 100);
    final reset=await reader.participationFocus([row],resetAt:101);
    expect(reset.single.containsKey('quoted_assistant'),isFalse);
    expect(await reader.render(row,resetAt:101),isNot(contains('更早她的问题')));
    expect(await reader.matches(stamp), true);
    await sql.delete('qq_archive', where: 'seq=?', whereArgs: [own]);
    expect(await reader.matches(stamp), false);
    expect((await reader.participationFocus([row])).single.containsKey('quoted_assistant'), false);
  });
  test('raw reply identifiers never invent an assistant quote from a different group', () async {
    await store.append(fence: await store.capture(), scope: scope, kind: 'group', target: 'another-group',
      platformId: 'other-receipt', sender: 'self', text: '别群的回答', role: 'assistant', observedAt: 100, receivedAt: 100);
    final input = await append('input-cross', '合成引用', 120, reply: 'other-receipt');
    final reader = QqArchiveReader(await db.database);
    final row = (await (await db.database).query('qq_archive', where: 'seq=?', whereArgs: [input])).single;
    expect((await reader.participationFocus([row])).single.containsKey('quoted_assistant'), false);
  });
  test('a confirmed reply may arrive before the referenced assistant receipt is locally archived', () async {
    final input = await append('early-quote', '接你刚才的问题', 120, reply: 'late-own-receipt');
    final own = await append('late-own-receipt', '她已发出但回执晚入档的问题', 121, role: 'assistant');
    expect(input, lessThan(own));
    final sql = await db.database, reader = QqArchiveReader(await db.database);
    final row = (await sql.query('qq_archive', where: 'seq=?', whereArgs: [input])).single;
    final stamp = <Map<String, Object?>>[];
    final focus = (await reader.participationFocus([row], stamp: stamp)).single;
    expect((focus['quoted_assistant'] as Map)['seq'], own);
    expect((focus['quoted_assistant'] as Map)['platform_confirmed'], true);
    expect(await reader.render(row,quoteThrough:input),isNot(contains('她已发出但回执晚入档的问题')));
    expect(await reader.render(row,quoteThrough:own),contains('她已发出但回执晚入档的问题'));
    expect(await reader.matches(stamp), true);
    final context = await reader.participationContext(cid, through: input, stamp: []);
    expect(context, contains('回执可能晚到'));
    expect(context, contains('她已发出但回执晚入档的问题'));
  });
}
