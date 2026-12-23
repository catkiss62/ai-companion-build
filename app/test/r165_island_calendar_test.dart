import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_calendar.dart';
import 'package:ai_companion_localfirst/features/fishbowl/fishbowl_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final at = DateTime.utc(2026,12,24,10);
  final event = IslandEvent('冬季游园','北山','自由参加',at,DateTime.utc(2026,12,25,3,59));
  final later = IslandEvent('新年','港口','',at.add(const Duration(days:7)),at.add(const Duration(days:8)));
  test('Beijing schedule is independent of the six-hour session timer', () {
    expect(const FishbowlPage().settings,isFalse);
    expect(event.interval,'2026-12-24 18:00 至 2026-12-25 11:59');
    expect(IslandEvent.rules([event],at.subtract(const Duration(hours:25))),isEmpty);
    expect(IslandEvent.rules([event],at.subtract(const Duration(hours:24))),contains('即将开始'));
    expect(IslandEvent.rules([event,later],at),contains('进行中'));
    expect(IslandEvent.rules([event,later],at),isNot(contains('新年')));
    expect(event.active(DateTime.utc(2026,12,25,3,59,59)),isTrue);
    expect(IslandEvent.rules([event],DateTime.utc(2026,12,25,4)),isEmpty);
    expect(IslandEvent('', '海边','',at,at).valid,isFalse);
  });
  test('portable save restores by fish and excludes expired rules; stale changes lose', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    await db.setSetting('active_brain','1');
    final book = IslandCalendar('fish-A',database:db);
    expect(await book.save('',[later,event]),isTrue);
    expect((await IslandCalendar('fish-B',database:db).read(at)).items,isEmpty);
    final saved = await book.read(at);
    expect(saved.items.first.name,event.name);
    final snapshot = await db.exportPortableState();
    expect(await book.save(saved.raw,[later]),isTrue);
    expect(await book.save(saved.raw,[event]),isFalse);
    expect((await book.read(at)).items.single.name,later.name);
    await db.importAll(jsonDecode(jsonEncode(snapshot)) as Map<String,dynamic>);
    expect((await book.read(at)).items.length,2);
    final after = await book.read(event.expires);
    expect(after.items.single.place,'港口');
    expect(await db.getSetting(book.key),isNot(contains('北山')));
    expect(await book.save(after.raw,[]),isTrue);
    expect((await book.read(at)).items,isEmpty);
  });
}
