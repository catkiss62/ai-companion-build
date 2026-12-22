import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/desire/deferred_followup_engine.dart';
import 'package:ai_companion_localfirst/core/desire/thought_consolidation_engine.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/desire_state.dart';
import 'package:ai_companion_localfirst/core/models/thought.dart';
import 'package:ai_companion_localfirst/core/models/unfinished_thread.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late DeferredFollowupEngine engine;
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    engine = DeferredFollowupEngine(db: db);
  });
  tearDown(() async => db.closeForTesting());

  Future<void> add(String id, String title, double importance, {bool later = false}) async {
    await db.upsertUnfinishedThread(id: id, topicKey: 'shopping',
        title: title, detail: '等用户确认$title', importance: importance);
    await db.scheduleUnfinishedThreadFollowup(id, dueAt: later
        ? DateTime.now().add(const Duration(days: 2))
        : DateTime.now().subtract(const Duration(minutes: 5)));
  }

  Future<List<CompanionThought>> ready() async => (await db.activeThoughts())
      .where((t) => t.source == 'deferred_followup').toList();

  Future<UnfinishedThread> link(CompanionThought t) async =>
      (await db.activeThreadForThought(t, now: DateTime.now()))!;

  Future<String?> send(CompanionThought t, UnfinishedThread u, String id) {
    final now = DateTime.now();
    return db.commitProactiveMessageIfCurrent(
      message: ChatMessage(id: id, role: 'assistant', content: '${u.title}怎么样了',
          createdAt: now, isProactive: true),
      evaluationStartedAt: now,
      proactiveTriggerReason: 'test',
      actedThoughtId: t.id,
      deferredThread: u,
      feedback: {'thought_id': t.id, 'thread_id': u.id, 'topic_key': u.topicKey},
    );
  }

  test('only the due textbook can follow up despite a higher priority ticket', () async {
    await add('ticket', '买车票', .95, later: true);
    await add('book', '买教材', .5);
    expect(await engine.seedDue(), 1);
    expect(await engine.seedDue(), 0);
    final book = (await ready()).single;
    expect((await link(book)).id, 'book');
    expect(await db.applyPostTurnThoughtEvidenceAtomic(
      sourceMessageId: 'user', evidenceKey: 'normal', text: '其他购物打算',
      drive: DriveKey.duty, incomingStrength: .45, topicKey: 'shopping',
    ), isTrue);
    expect((await ready()).single.id, book.id);
    final ordinary = (await db.activeThoughts()).singleWhere((t) => t.id != book.id);
    expect(await db.activeThreadForThought(ordinary, now: DateTime.now()), isNull);
    expect(await send(book, await link(book), 'sent'), isNull);
    expect((await db.latestPendingProactiveFeedback())!.threadId, 'book');
    expect((await db.thoughtById(book.id))!.actionCount, 1);
    expect(await ready(), isEmpty);
    expect((await db.unfinishedThreadById('book'))!.followupCount, 1);
    expect((await db.unfinishedThreadById('ticket'))!.followupScheduled, isTrue);
  });

  test('two due tasks survive consolidation and JSON restore as separate actions', () async {
    await add('ticket', '买车票', .95);
    await add('book', '买教材', .5);
    expect(await engine.seedDue(), 2);
    final before = (await ready()).map((t) => t.id).toSet();
    expect(before, hasLength(2));
    await ThoughtConsolidationEngine(db).maybeRun(force: true);
    await db.importAll(jsonDecode(jsonEncode(await db.exportAll())) as Map<String, dynamic>);
    expect(await engine.seedDue(), 0);
    final both = await ready();
    expect(both.map((t) => t.id).toSet(), before);
    expect(both.every((t) => t.fedCount == 1), isTrue);
    final book = both.singleWhere((t) => t.text.contains('教材'));
    final ticket = both.singleWhere((t) => t.text.contains('车票'));
    final u = await link(book);
    final v = await link(ticket);
    expect(await send(book, v, 'wrong'), 'deferred_thread_changed');
    expect(await send(book, u, 'first'), isNull);
    expect(await send(book, u, 'duplicate'), 'deferred_thread_changed');
    expect((await ready()).single.id, ticket.id);
    expect((await db.unfinishedThreadById('ticket'))!.followupCount, 0);
    expect(await send(ticket, v, 'second'), isNull);
    expect(await ready(), isEmpty);
    expect(await engine.seedDue(), 0);
  });

  test('same-date reschedule and completion reject stale sends without losing a sibling', () async {
    await add('book', '买教材', .6);
    await add('ticket', '买车票', .8);
    expect(await engine.seedDue(), 2);
    final old = (await ready()).singleWhere((t) => t.text.contains('教材'));
    final u = await link(old);
    await db.scheduleUnfinishedThreadFollowup('book', dueAt: u.followupDueAt!);
    expect(await engine.seedDue(), 1);
    expect(await send(old, u, 'stale'), 'deferred_thread_changed');
    final fresh = (await ready()).singleWhere((t) => t.text.contains('教材'));
    expect(fresh.id, isNot(old.id));
    final current = await link(fresh);
    expect(await db.finishReviewedThread(current), isTrue);
    expect(await send(fresh, current, 'closed'), 'deferred_thread_changed');
    expect((await link((await ready()).single)).id, 'ticket');
    expect(await (await db.database).query('messages'), isEmpty);
  });

  test('a failed message transaction can retry the exact same seed', () async {
    await add('book', '买教材', .7);
    expect(await engine.seedDue(), 1);
    final item = (await ready()).single;
    final u = await link(item);
    final sql = await db.database;
    await sql.execute("CREATE TRIGGER refuse_feedback BEFORE INSERT ON proactive_feedback BEGIN SELECT RAISE(ABORT, 'interruption'); END");
    await expectLater(send(item, u, 'retry'), throwsA(anything));
    expect(await sql.query('messages'), isEmpty);
    expect((await ready()).single.id, item.id);
    expect((await db.unfinishedThreadById('book'))!.followupCount, 0);
    await sql.execute('DROP TRIGGER refuse_feedback');
    expect(await send(item, u, 'retry'), isNull);
  });

  test('legacy seeds regain an owner once without a second drive pulse', () async {
    await add('book', '买教材', .7);
    expect(await engine.seedDue(), 1);
    final old = (await ready()).single;
    final sql = await db.database;
    final state = (await sql.query('desire_state')).single['json'];
    await sql.update('unfinished_threads', {'followup_run_token': ''});
    expect(await ready(), isEmpty);
    expect(await engine.seedDue(), 1);
    expect(await engine.seedDue(), 0);
    final fresh = (await ready()).single;
    expect(fresh.id, isNot(old.id));
    expect((await link(fresh)).id, 'book');
    expect((await sql.query('desire_state')).single['json'], state);
  });
}
