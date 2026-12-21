import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/memory/memory_browse_repository.dart';
import 'package:ai_companion_localfirst/core/memory/memory_galaxy_projection.dart';
import 'package:ai_companion_localfirst/core/memory/memory_revision.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/memory_item.dart';
import 'package:ai_companion_localfirst/features/memory/memory_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late MemoryBrowseRepository browser;
  const body = '用户喜欢紫色珊瑚';
  const edited = '用户喜欢蓝色水母';
  final now = DateTime(2026, 12, 20, 10);

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    browser = MemoryBrowseRepository(db);
  });
  tearDown(() => db.closeForTesting());

  Future<String> seed({bool pinned = false, bool independent = false}) async {
    if (independent) {
      expect(await db.insertMemory(kind: 'preference', content: body,
          importance: .8, source: 'independent', sourceObservedAt: now), isTrue);
    }
    final job = await db.createGenerationTurn(
        user: ChatMessage(id: 'u', role: 'user', content: body, createdAt: now),
        assistantMessageId: 'a', model: 'deepseek-flash', reasoningEffort: 'high');
    expect(await db.insertMemory(kind: 'preference', content: body,
        importance: .8, confidence: .9, pinned: pinned, tags: ['旧档别名'],
        subjectKey: 'user.coral', objectKey: 'coral', source: 'conversation_turn:a@r0',
        sourceUserMessageId: 'u', sourceObservedAt: now.add(const Duration(minutes: 1)),
        sourceContextJson: jsonEncode({'dependency': 'user_basis'})), isTrue);
    return job.id;
  }

  Future<MemoryItem> current() async => (await browser.page()).items.single;
  Future<List<Object?>> states(String id) async => [
    for (final row in await db.memoryEvidenceFor(id, withStatus: true)) row['evidence_state']
  ];
  Future<List<String>> search(String q) async => [
    for (final item in await db.relevantMemories(q,
        retrievalMode: 'explicitRecall', recordRecall: false)) item.id
  ];
  Future<List> stars() async =>
      MemoryGalaxyProjection.fromItems(await browser.allActive())['stars'] as List;
  Future<void> edit(MemoryItem item, {String? text, bool confirm = false, bool? pinned}) =>
      db.updateMemoryItem(id: item.id, content: text ?? item.content, importance: .8,
          confidence: .9, tags: item.tags, subjectKey: item.subjectKey,
          pinned: pinned ?? item.pinned, confirmAsNew: confirm,
          expected: MemoryRevisionSnapshot.capture(item));

  for (final legacy in [false, true]) {
    test('R12 details separate surviving and withdrawn votes, legacy=$legacy', () async {
      final job = await seed(independent: true);
      if (legacy) {
        final sql = await db.database;
        await sql.update('generation_jobs', {'status': 'cancelled_by_user'},
            where: 'id=?', whereArgs: [job]);
        await sql.delete('messages', where: 'id=?', whereArgs: ['u']);
      } else {
        expect(await db.cancelGenerationJobByUser(job), isTrue);
      }
      final item = await current();
      expect(item.evidenceCount, 1);
      expect(await states(item.id), unorderedEquals(['withdrawn', 'valid']));
      expect(await search('紫色珊瑚'), [item.id]);
      expect(await stars(), hasLength(1));
      if (legacy) {
        expect((await db.memoryEvidenceFor(item.id)).every((e) => e['source_valid'] == 1), isTrue);
      }
    });
  }

  test('R12 editing unsupported history never manufactures a vote or revives an old label', () async {
    final job = await seed();
    final stale = await current();
    expect(await db.cancelGenerationJobByUser(job), isTrue);
    await expectLater(edit(stale, text: edited), throwsStateError);
    await edit(await current(), text: edited, pinned: true);
    final history = await current();
    expect(history.content, edited);
    expect(history.pinned, isFalse);
    expect(history.evidenceCount, 0);
    expect(history.sourceValid, isFalse);
    expect(await states(history.id), unorderedEquals(['history', 'withdrawn']));
    expect(await stars(), isEmpty);
    expect(await search('蓝色水母'), isEmpty);
    expect(await search('旧档别名'), isEmpty);
    // A pre-fix build may already have added a nominal vote to this invalid row.
    final sql = await db.database;
    await sql.update('memory_items', {'evidence_count': 1});
    await sql.update('memory_evidence', {'source_valid': 1}, where: "relation='manual_edit'");
    expect((await current()).evidenceCount, 0);
    expect(await states(history.id), unorderedEquals(['history', 'withdrawn']));
  });

  for (final same in [false, true]) {
    test('R12 explicit confirmation isolates old evidence across backup, same=$same', () async {
      expect(await db.cancelGenerationJobByUser(await seed(pinned: same)), isTrue);
      final old = await current();
      await edit(old, confirm: true, text: same ? body : edited, pinned: true);
      await expectLater(edit(old, confirm: true), throwsStateError);
      final fresh = await current();
      expect(fresh.id, isNot(old.id));
      expect(fresh.sourceUserMessageId, isEmpty);
      expect(fresh.sourceAssistantMessageId, isEmpty);
      expect(fresh.sourceContextJson, isEmpty);
      expect(fresh.tags, isEmpty);
      expect(fresh.objectKey, isEmpty);
      expect(fresh.subjectKey, isEmpty);
      expect(fresh.pinned, isTrue);
      await edit(fresh, pinned: false);
      await db.setMemoryStatus(fresh.id, 'archived');
      expect(await stars(), isEmpty);
      await db.setMemoryStatus(fresh.id, 'active');
      await db.importAll(jsonDecode(jsonEncode(await db.exportAll())) as Map<String, dynamic>);
      expect((await current()).evidenceCount, 1);
      expect((await current()).pinned, isFalse);
      expect(await states(fresh.id), ['confirmed']);
      expect(await states(old.id), ['withdrawn']);
      expect((await browser.page(status: 'archived')).items.single.sourceValid, isFalse);
      expect(await stars(), hasLength(1));
      expect(await search(same ? '紫色珊瑚' : '蓝色水母'), [fresh.id]);
      expect(await search('旧档别名'), isEmpty);
    });
  }

  test('R12 unlock without evidence keeps history out of the galaxy and recall', () async {
    expect(await db.cancelGenerationJobByUser(await seed(pinned: true)), isTrue);
    final locked = await current();
    expect(locked.evidenceCount, 0);
    expect(await stars(), hasLength(1));
    await edit(locked, pinned: false);
    expect((await current()).sourceValid, isFalse);
    expect(await stars(), isEmpty);
    expect(await search('紫色珊瑚'), isEmpty);
    final sql = await db.database;
    await sql.update('memory_items', {'source_valid': 1}); // legacy unlock
    expect((await current()).sourceValid, isFalse);
    expect(await db.listMemories(), isEmpty);
    expect(await stars(), isEmpty);
  });

  test('R12 live manual edit survives the original withdrawal', () async {
    final job = await seed();
    await edit(await current(), text: edited);
    expect(await db.cancelGenerationJobByUser(job), isTrue);
    final kept = await current();
    expect(kept.evidenceCount, 1);
    expect(await states(kept.id), unorderedEquals(['manual', 'withdrawn']));
    expect(await search('蓝色水母'), [kept.id]);
    expect(await stars(), hasLength(1));
  });

  test('R12 duplicate manual confirmation does not archive or reinforce either item', () async {
    expect(await db.cancelGenerationJobByUser(await seed()), isTrue);
    final old = await current();
    await db.insertMemory(kind: 'preference', content: edited, importance: .8);
    await expectLater(edit(old, text: edited, confirm: true), throwsStateError);
    expect((await browser.page()).items, hasLength(2));
    expect((await db.listMemories()).single.evidenceCount, 1);
    expect(await states(old.id), ['withdrawn']);
  });

  testWidgets('R12 withdrawn history requires an explicit choice in the editor', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(960, 1400);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.runAsync(() async {
      Future<void> waitFor(Finder target) async {
        for (var tries = 0; tries < 150 && target.evaluate().isEmpty; tries++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
        }
        await tester.pump(const Duration(milliseconds: 500));
        expect(target, findsOneWidget);
      }
      expect(await db.cancelGenerationJobByUser(await seed()), isTrue);
      await tester.pumpWidget(MaterialApp(home: MemoryPage(database: db)));
      await waitFor(find.text(body));
      await tester.tap(find.text(body));
      await waitFor(find.text('仅保存历史'));
      await tester.tap(find.text('最近证据'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.textContaining('已撤销 · 来源'), findsOneWidget);
      await tester.tap(find.text('确认为新记忆'));
      await tester.pump();
      expect(find.text('保存为新记忆'), findsOneWidget);
      expect(await db.listMemories(), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
