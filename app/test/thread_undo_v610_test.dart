import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/thread_undo.dart';
import 'package:ai_companion_localfirst/core/database/turn_context_source.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late Database sql;
  late String jobId;
  final at = DateTime.now().subtract(const Duration(minutes: 5));
  final due = DateTime.now().add(const Duration(days: 1));
  final first = ChatMessage(id:'first', role:'user', content:'我周六去看展', createdAt:at);
  final user = ChatMessage(id:'next', role:'user',
      content:'改到周日，别再问了', createdAt:at.add(const Duration(minutes:1)));
  final reply = ChatMessage(id:'reply', role:'assistant',
      content:'知道了', createdAt:at.add(const Duration(minutes:2)));
  final own = TurnContextSource(user, null);
  final joint = TurnContextSource(user, reply);

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    sql = await db.database;
    await db.insertMessage(first);
    await db.upsertUnfinishedThread(id:'plan', title:'看展', detail:'周六出发',
        importance:.7, topicKey:'day.exhibit', sourceMessageId:first.id,
        evidenceSource:TurnContextSource(first, null));
    await db.scheduleUnfinishedThreadFollowup('plan',dueAt:due);
    final job = await db.createGenerationTurn(user:user, assistantMessageId:reply.id,
        model:'deepseek-v4-flash',reasoningEffort:'high');
    jobId = job.id;
    final run = (await db.claimGenerationJob(jobId))!;
    expect(await db.completeGenerationJobIfCurrent(jobId:jobId,
        runToken:run.runToken,assistant:reply),isTrue);
  });
  tearDown(() => db.closeForTesting());

  Future<void> update(TurnContextSource source) => db.upsertUnfinishedThread(
      id:'plan',requireExisting:true,title:'看展',detail:'周日出发',importance:.8,
      sourceMessageId:user.id,evidenceSource:source);

  Future<void> verifyRestored({bool scheduled = true}) async {
    final thread = (await db.unfinishedThreadById('plan'))!;
    expect(thread.isActive,isTrue);
    expect(thread.detail,'周六出发');
    expect(thread.sourceMessageId,first.id);
    expect(thread.followupDueAt?.millisecondsSinceEpoch,
        scheduled ? due.millisecondsSinceEpoch : null);
    expect((await ThreadUndo.links(sql,'plan')).single['source_id'],first.id);
    expect(await db.getSetting(ThreadUndo.key),isNull);
  }

  test('a user amendment survives a reroll but stopping the turn restores its predecessor', () async {
    await update(own);
    expect(await db.restartLatestCompletedReply(reply.id),isNotNull);
    expect((await db.activeUnfinishedThreads()).single.detail,'周日出发');
    expect(await db.cancelGenerationJobByUser(jobId),isTrue);
    await verifyRestored();
  });

  test('joint amendment rolls back at reroll and cannot be applied twice', () async {
    await update(joint);
    expect(await db.restartLatestCompletedReply(reply.id),isNotNull);
    await verifyRestored();
    expect(await db.cancelGenerationJobByUser(jobId),isTrue);
    await verifyRestored();
  });

  test('a joint closure rolls back before an independent user amendment', () async {
    await update(own);
    expect(await db.applyProactiveThreadOutcomeOnce(
        threadId:'plan', outcome:'resolved', responseMessageId:user.id,
        evidenceSource:joint),isTrue);
    expect(await db.activeUnfinishedThreads(),isEmpty);
    expect(await db.restartLatestCompletedReply(reply.id),isNotNull);
    expect((await db.activeUnfinishedThreads()).single.detail,'周日出发');
    expect(await db.cancelGenerationJobByUser(jobId),isTrue);
    await verifyRestored();
  });

  for (final resolve in [true, false]) {
    test('withdraw a later ${resolve ? "completion" : "dismissal"} after restart', () async {
      if (resolve) {
        await db.resolveUnfinishedThreadById('plan',evidenceSource:own);
      } else {
        await db.closeUnfinishedThreadById('plan',status:'dismissed',evidenceSource:own);
      }
      final backup = jsonDecode(jsonEncode(await db.exportAll())) as Map<String,dynamic>;
      await db.importAll(backup);
      expect(await db.restartLatestCompletedReply(reply.id),isNotNull);
      expect(await db.activeUnfinishedThreads(),isEmpty);
      final run = (await db.claimGenerationJob(jobId))!;
      expect(await db.interruptGenerationJob(jobId,
          runToken:run.runToken,reason:'offline'),isTrue);
      await verifyRestored();
    });
  }

  test('a later explicit close cannot be undone by an older reply', () async {
    await update(own);
    await db.closeUnfinishedThreadById('plan');
    expect(await db.restartLatestCompletedReply(reply.id),isNotNull);
    expect(await db.cancelGenerationJobByUser(jobId),isTrue);
    expect((await sql.query('unfinished_threads')).single['status'],'closed');
    expect(await db.activeUnfinishedThreads(),isEmpty);
    expect(await db.getSetting(ThreadUndo.key),isNull);
  });

  test('an overdue followup is not dispatched again', () async {
    await db.scheduleUnfinishedThreadFollowup('plan',dueAt:at);
    await db.resolveUnfinishedThreadById('plan',evidenceSource:joint);
    expect(await db.restartLatestCompletedReply(reply.id),isNotNull);
    await verifyRestored(scheduled:false);
    expect(await db.dueUnfinishedThreadFollowups(),isEmpty);
  });

  test('withdrawal never restores a superseded source revision', () async {
    await update(own);
    await sql.update('messages',{'source_revision':1},where:"id='first'");
    expect(await db.restartLatestCompletedReply(reply.id),isNotNull);
    expect(await db.cancelGenerationJobByUser(jobId),isTrue);
    expect(await db.activeUnfinishedThreads(),isEmpty);
    expect(await db.getSetting(ThreadUndo.key),isNull);
  });
}
