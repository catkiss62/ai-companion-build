import 'dart:convert';

import 'package:ai_companion_localfirst/core/creative/creative_contract.dart';
import 'package:ai_companion_localfirst/core/creative/creative_release.dart';
import 'package:ai_companion_localfirst/core/creative/creative_share.dart';
import 'package:ai_companion_localfirst/core/creative/creative_workspace.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late Database sql;
  final clock = DateTime(2026, 12, 15, 20);
  const html = '<html><body>test</body></html>';
  final version = CreativeContract.hash(html);
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    sql = await db.database;
    await CreativeRelease.put(
      sql,
      '${CreativeContract.sourcePrefix}$version',
      html,
    );
  });
  Map<String, dynamic> ready(String id, {int age = 0, String? date}) => {
    'schema': 1,
    'origin': 'autonomous',
    'visibility': 'private',
    'id': id,
    'request_id': 'r$id',
    'updated': clock.millisecondsSinceEpoch,
    'status': 'ready',
    'current': version,
    'completed_at': clock.subtract(Duration(hours: age)).millisecondsSinceEpoch,
    'versions': [version],
    if (date != null) 'target_day': date,
  };
  Map<String, dynamic> draft(String id) => {
    'schema': 1,
    'origin': 'autonomous',
    'visibility': 'private',
    'id': id,
    'request_id': 'r$id',
    'updated': clock.millisecondsSinceEpoch,
    'status': 'paused',
    'preempt': 'import',
    'draft': version,
    'versions': <String>[],
  };
  String key(String id) => '${CreativeContract.metaPrefix}$id';
  Future<void> save(Map w) =>
      CreativeRelease.put(sql, key(w['id']), jsonEncode(w));
  Future<Map> read(String id) async =>
      CreativeContract.decode(await db.getSetting(key(id)));

  test(
    'a pre-upgrade archive retains paused drafts without creating fresh preview jobs',
    () async {
      final unfinished = draft('imported');
      await save(unfinished);
      await CreativeRelease.put(sql, CreativeWorkspace.key('imported'), '{}');
      await save(ready('recent'));
      expect(await CreativeRelease.shelveExpired(sql, clock), 0);
      expect(await read('imported'), unfinished);
      expect(await db.getSetting(CreativeWorkspace.key('imported')), '{}');
      expect(await read('recent'), ready('recent'));
      expect(await sql.query('messages'), isEmpty);
    },
  );

  test(
    'aging is measured from completion, capped at two choices and one ordinary delivery',
    () async {
      final rows = [
        ready('new'),
        ready('yesterday', age: 24),
        ready('older', age: 48),
        ready('oldest', age: 58),
        ready('late', age: 72),
        ready('early', date: '2026-12-16'),
        ready('gift', date: '2026-12-15', age: 120),
      ];
      expect(
        [for (final w in rows.take(3)) CreativeRelease.score(w, clock)],
        [.56, .66, .76],
      );
      expect(
        CreativeRelease.candidates(
          rows,
          clock,
          ordinarySent: false,
        ).map((w) => w['id']).toList(),
        ['gift', 'oldest'],
      );
      expect(
        CreativeRelease.candidates(
          rows,
          clock,
          ordinarySent: true,
        ).single['id'],
        'gift',
      );
      final first = CreativeShare(rows.first, 'epoch');
      final second = CreativeShare(rows[1], 'epoch');
      await db.setSettingsAtomically(first.expected);
      await save(rows[1]);
      expect(await first.permitsDelivery(sql, clock), isTrue);
      await sql.transaction((txn) => first.commit(txn, 'receipt', clock));
      expect(await second.permitsDelivery(sql, clock), isFalse);
      expect(await second.permitsDelivery(sql, DateTime(2026, 12, 16)), isTrue);
      expect(
        await CreativeShare(rows.last, 'epoch').permitsDelivery(sql, clock),
        isTrue,
      );
      expect(await first.current(sql), isFalse);
    },
  );

  test(
    'at 22 the reserved gift uses both sides of chat and ignores ordinary WAIT',
    () async {
      final gift = ready('gift', date: '2026-12-15')
        ..['share_after'] = DateTime(2026, 12, 15, 23).millisecondsSinceEpoch;
      final late = DateTime(2026, 12, 15, 22);
      final share = CreativeShare(gift, 'epoch', guaranteed: true);
      expect(CreativeRelease.eligible(gift, late), isFalse);
      expect(await share.permitsDelivery(sql, clock), isFalse);
      expect(
        await CreativeShare(gift, 'epoch').permitsDelivery(sql, late),
        isFalse,
      );
      for (final role in ['user', 'assistant']) {
        await sql.insert('messages', {
          'id': role,
          'role': role,
          'content': 'ok',
          'created_at': late.millisecondsSinceEpoch,
        });
        expect(
          await share.permitsDelivery(
            sql,
            late.add(const Duration(minutes: 9)),
          ),
          isFalse,
        );
        expect(
          await share.permitsDelivery(
            sql,
            late.add(const Duration(minutes: 10)),
          ),
          isTrue,
        );
        await sql.delete('messages');
      }
      expect(await share.permitsDelivery(sql, DateTime(2026, 12, 16)), isFalse);
    },
  );

  test(
    'expired private works are visible without messages or delivery receipts',
    () async {
      for (final w in [
        ready('late', age: 72),
        ready('fresh', age: 71),
        ready('yesterday', date: '2026-12-14'),
        ready('tomorrow', age: 96, date: '2026-12-16'),
        ready('today', age: 120, date: '2026-12-15'),
        ready('damaged', age: 100)..['versions'] = <String>[],
        draft('draft'),
      ]) {
        await save(w);
      }
      expect(await CreativeRelease.shelveExpired(sql, clock), 2);
      expect(await CreativeRelease.shelveExpired(sql, clock), 0);
      for (final id in ['late', 'yesterday']) {
        final w = await read(id);
        expect(w['visibility'], 'shared');
        expect(w['shared_at'], isNull);
        expect(w['completion_message_id'], isNull);
        expect(w['shelved_at'], clock.millisecondsSinceEpoch);
      }
      for (final id in ['fresh', 'tomorrow', 'today', 'damaged', 'draft']) {
        expect((await read(id))['visibility'], 'private');
      }
      expect(await sql.query('messages'), isEmpty);
      expect(
        await sql.query(
          'settings',
          where: 'key GLOB ?',
          whereArgs: ['${CreativeContract.receiptPrefix}*'],
        ),
        isEmpty,
      );
    },
  );
}
