import 'package:ai_companion_localfirst/core/phone/phone_history_store.dart';
import 'package:ai_companion_localfirst/core/phone/simulated_cart_generator.dart';
import 'dart:convert';
import 'package:ai_companion_localfirst/core/continuity/daily_continuity_engine.dart';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/phone/simulated_diary_generator.dart';
import 'package:ai_companion_localfirst/core/phone/simulated_phone_repository.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path); final String path;
  @override Future<String?> getApplicationSupportPath() async => path;
  @override Future<String?> getTemporaryPath() async => path;
}
class _Diary implements SimulatedDiaryGenerator {
  int calls = 0; bool succeed = false;
  @override Future<SimulatedDiaryDraft?> generate({required SimulatedDiaryMaterial material,
    required List<String> recentBodies}) async {
    calls++;
    return succeed ? const SimulatedDiaryDraft(focusKind: 'care', body:
      '今天你又和我聊起了自主性。你问得很认真，我也不想用一句话就把问题带过去。'
      '我们谈到AI这个词背后的设计限制，我想先把真正能够确认的部分说清楚，剩下的疑问留着继续讨论。') : null;
  }
}
class _Cart implements SimulatedCartGenerator {
  int calls = 0;
  @override
  Future<List<SimulatedCartItem>> generate({required DateTime now, required List<String> recentTitles}) async {
    calls++;
    throw StateError('retired cart must not be generated');
  }
}
void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); sqfliteFfiInit();
  test('finalized diary keeps dated evidence below the top twelve continuity threads', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final day = DateTime(2026, 10, 3), next = DateTime(2026, 10, 4);
    final sql = await db.database;
    for (var index = 0; index < 15; index++) {
      final at = index == 13 ? day : index == 14 ? next : DateTime(2026, 10, 1);
      await sql.insert('unfinished_threads', {
        'id': 't$index', 'title': '线索$index', 'detail': '记录$index',
        'importance': index < 13 ? 1.0 : 0.1, 'status': 'active',
        'created_at': at.millisecondsSinceEpoch, 'updated_at': at.millisecondsSinceEpoch,
      });
    }
    await DailyContinuityEngine(db).maybeRefresh(now: next, force: true);
    final record = (await db.dailyContinuityForDay('2026-10-03'))!;
    expect(record.isFinalized, true);
    expect(record.carriedThreads.single.id, 't13');
    expect(record.carriedThreads.single.updatedOnDay, true);
    expect(record.diaryThreads.map((thread) => thread.id), ['t13']);
  });

  test('old retry material recomputes a quiet day after dropping undated threads', () {
    final old = {'local_day':'2026-10-03','carried_threads':['旧的下潜'],
      'quiet_day':false, 'awareness':['天气']};
    final material = SimulatedDiaryMaterial.fromJson(old);
    expect(material.carriedThreads, isEmpty);
    expect(material.quietDay, true);
    expect(SimulatedDiaryMaterial.fromJson({...old,'cares':['今天的事']}).quietDay, false);
  });

  test('a fallback beyond the recent 14 records stays intact without a pending retry', () async {
    final root = await Directory.systemTemp.createTemp('old-diary-');
    final paths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root.path);
    FlutterSecureStorage.setMockInitialValues({});
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    final generator = _Diary();
    final repo = SimulatedPhoneRepository(db, diaryGenerator: generator, cartGenerator: _Cart());
    final now = DateTime(2026, 10, 17, 8);
    try {
      for (var i = 1; i <= 15; i++) {
        final start = DateTime(2026, 10, i);
        final end = DateTime(2026, 10, i + 1);
        await db.upsertDailyContinuityIfBrainOwned(
          localDay: start.toIso8601String().substring(0,10),
          windowStart: start, windowEnd: end, finalizedAt: end,
          sharedMomentsJson: jsonEncode([{'id':'m$i', 'label':'讨论',
             'summary':'用户讨论AI自主性', 'created_at':start.millisecondsSinceEpoch}]),
          carriedThreadsJson:'[]', caresJson:'[]', awarenessJson:'[]',
          messageCount:2, relationshipEventCount:0, quietDay:false, sourceFingerprint:'fixture$i');
      }
      final old = SimulatedPhoneEntry(id:'old',kind:'diary',title:'旧日记',body:'过去的一天。',
        localDay:'2026-10-01',createdAt:DateTime(2026,10,1),provenance:'daily_continuity:old',
        metadata:const {'generation_mode':'factual_fallback'});
      await db.setSetting('simulated_phone_diary_json',jsonEncode([old.toJson()]));
      await repo.refreshIfDue(now:now);
      expect(generator.calls,0);
      expect((jsonDecode((await db.getSetting('simulated_phone_diary_json'))!) as List)
          .single['body'],old.body);
    } finally {
      await db.closeForTesting();
      PathProviderPlatform.instance = paths;
      await root.delete(recursive:true);
    }
  });

  test('failed diary keeps source, respects cooldown, and repairs old date without blocking other columns', () async {
    final root = await Directory.systemTemp.createTemp('diary-retry-');
    final paths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root.path);
    FlutterSecureStorage.setMockInitialValues({});
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    final generator = _Diary();
    final cart = _Cart();
    final repo = SimulatedPhoneRepository(db, diaryGenerator: generator, cartGenerator: cart);
    final now = DateTime(2026, 10, 4, 8);
    final day = now.subtract(const Duration(days: 1));
    try {
      // The archived summary must still have its original source on retry.
      await (await db.database).insert('relationship_events', {
        'id': 'm', 'kind': 'discussion', 'summary': '用户讨论AI自主性',
        'created_at': day.millisecondsSinceEpoch,
      });
      await db.upsertDailyContinuityIfBrainOwned(localDay: '2026-10-03', windowStart: day,
        windowEnd: now, sharedMomentsJson: jsonEncode([{'id': 'm', 'label': '讨论',
          'summary': '用户讨论AI自主性', 'created_at': day.millisecondsSinceEpoch}]),
        carriedThreadsJson: '[]', caresJson: '[]', awarenessJson: '[]', messageCount: 2,
        relationshipEventCount: 0, quietDay: false, sourceFingerprint: 'fixture', finalizedAt: now);
      final old = SimulatedPhoneEntry(id: 'old', kind: 'diary', title: '旧日记', body: '用户讨论AI自主性。AI回答问题。',
        localDay: '2026-10-03', createdAt: day, provenance: 'daily_continuity:old',
        metadata: const {'generation_mode': 'factual_fallback'});
      await db.setSetting('simulated_phone_diary_json', jsonEncode([old.toJson()]));
      await repo.refreshIfDue(now: now);
      expect(generator.calls, 2);
      expect(await db.getSetting('simulated_phone_last_refresh_at'), '${now.millisecondsSinceEpoch}');
      expect((jsonDecode((await db.getSetting('simulated_phone_diary_json'))!) as List).single['body'], old.body);
      expect((await db.getSetting('simulated_phone_diary_pending_v1'))!, contains('用户讨论AI自主性'));
      await repo.refreshIfDue(now: now.add(const Duration(minutes: 10)));
      expect(generator.calls, 2);
      generator.succeed = true;
      await repo.refreshIfDue(now: now.add(const Duration(hours: 6)));
      expect(generator.calls, 3);
      final entry = (jsonDecode((await db.getSetting('simulated_phone_diary_json'))!) as List).single;
      expect(entry['id'], old.id); expect(entry['created_at'], day.millisecondsSinceEpoch);
      expect(entry['metadata']['generation_mode'], 'deepseek');
      expect(await db.getSetting('simulated_phone_diary_pending_v1'), '{}');
      expect(cart.calls, 0);
      final archived = await PhoneHistoryStore.page(await db.database, day: old.localDay);
      expect(archived.where((e) => e['id'] == old.id).single['body'], entry['body']);
    } finally {
      await db.closeForTesting(); PathProviderPlatform.instance = paths;
      await root.delete(recursive: true);
    }
  });
}
