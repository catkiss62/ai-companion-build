import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late Database sql;
  late String jobId;
  final at = DateTime.now().subtract(const Duration(minutes: 1));
  final user = ChatMessage(id: 'u', role: 'user', content: '一起去看海', createdAt: at);
  final old = ChatMessage(id: 'a', role: 'assistant', content: '旧答',
      reasoningContent: '旧推理', createdAt: at.add(const Duration(seconds: 1)));
  final next = old.copyWith(content: '新答', sourceRevision: 1);
  Future<bool> commit(String token) => db.completeGenerationJobIfCurrent(
      jobId: jobId, runToken: token, assistant: next);

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    sql = await db.database;
    // Match AppDatabase._open: variants and attachments cascade with the reply.
    await sql.execute('PRAGMA foreign_keys = ON');
    expect((await sql.rawQuery('PRAGMA foreign_keys')).single.values.single, 1);
    jobId = (await db.createGenerationTurn(user: user, assistantMessageId: old.id,
        model: 'deepseek-v4-flash', reasoningEffort: 'high', deepThinking: true)).id;
    final initial = (await db.claimGenerationJob(jobId))!;
    expect(await db.completeGenerationJobIfCurrent(jobId: jobId,
        runToken: initial.runToken, assistant: old), isTrue);
    await sql.insert('message_language_variants',
        {'message_id': old.id, 'language': 'en', 'content': 'old text'});
  });
  tearDown(() => db.closeForTesting());

  Future<void> checkPrevious() async {
    expect((await db.messageById(user.id))!.content, user.content);
    final row = (await db.messageById(old.id))!;
    expect(row.content, old.content);
    expect(row.sourceRevision, 0);
    expect((await sql.query('message_language_variants')).single['content'], 'old text');
    expect(await sql.query('post_turn_jobs'), hasLength(1));
    expect(await db.recentGenerationInterruptions(), isEmpty);
  }

  Future<void> checkWithdrawn() async {
    expect(await db.messageById(old.id), isNull);
    expect(await sql.query('message_language_variants'), isEmpty);
    expect(await sql.query('post_turn_jobs'), isEmpty);
    expect(await db.claimNextPostTurnJob(), isNull);
  }

  Future<void> checkWaiting() async {
    await checkWithdrawn();
    expect((await db.messageById(user.id))!.content, user.content);
    expect(await db.recentGenerationInterruptions(), isEmpty);
  }

  for (final scenario in ['pending', 'running', 'waiting', 'failure', 'draft', 'interrupt', 'restore']) {
    test('R10.5 reroll withdraws before generation and cannot revive on $scenario', () async {
      final reopened = (await db.restartLatestCompletedReply(old.id, expectedRevision: 0))!;
      expect(reopened.assistantSourceRevision, 1);
      expect(reopened.completedAt, isNull);
      expect(reopened.partialContent, isEmpty);
      expect((await sql.query('generation_jobs')).single['deep_thinking'], 1);
      await checkWaiting();
      if (scenario != 'pending') {
        final running = (await db.claimGenerationJob(jobId))!;
        final token = running.runToken;
        final attempt = (await db.captureGenerationAttemptFence(running))!;
        if (scenario == 'failure' || scenario == 'waiting') {
          final failure = await db.failGenerationJob(jobId, runToken: token,
              error: 'offline', recoverable: scenario == 'waiting');
          expect(failure!.status, scenario == 'waiting' ? 'retry_wait' : 'failed');
        }
        if (scenario == 'draft') {
          await db.holdGenerationJobForUserDecision(jobId, runToken: token,
              partialReasoning: '', partialContent: '截断的新版');
        }
        if (scenario == 'restore') {
          final snapshot = jsonDecode(jsonEncode(await db.exportAll())) as Map<String, dynamic>;
          await db.importAll(snapshot);
        }
        await checkWaiting();
        if (scenario == 'interrupt') {
          expect(await db.interruptGenerationJob(jobId, runToken: token, reason: 'offline'), isTrue);
        } else {
          expect(await db.cancelGenerationJobByUser(jobId), isTrue);
        }
        expect(await attempt.matches(sql), isFalse);
        expect(await commit(token), isFalse);
      } else {
        expect(await db.cancelGenerationJobByUser(jobId), isTrue);
      }
      await checkWithdrawn();
      expect(await db.messageById(user.id), isNull);
      expect(await db.blockingGenerationJob(), isNull);
      expect(await db.restartLatestCompletedReply(old.id), isNull);
      final result = (await db.generationJobById(jobId))!;
      expect(result.status, scenario == 'interrupt' ? 'interrupted' : 'cancelled_by_user');
      if (scenario != 'interrupt') {
        expect(await db.cancelGenerationJobByUser(jobId), isTrue);
        expect((await db.recentGenerationInterruptions()).single.userContent, user.content);
        expect(await db.wakeRetryableGenerationJobs(), 0);
      }
    });
  }

  test('R10.5 offline retry keeps the question, not the old answer or stale worker', () async {
    await db.restartLatestCompletedReply(old.id);
    final first = (await db.claimGenerationJob(jobId))!;
    await db.failGenerationJob(jobId, runToken: first.runToken, error: 'offline', recoverable: true);
    await checkWaiting();
    expect(await db.wakeRetryableGenerationJobs(), 1);
    final retry = (await db.claimGenerationJob(jobId))!;
    expect(await commit(first.runToken), isFalse);
    expect(await commit(retry.runToken), isTrue);
    expect(await db.cancelGenerationJobByUser(jobId), isFalse);
    expect(await db.restartLatestCompletedReply(old.id, expectedRevision: 0), isNull);
    expect((await db.messageById('a'))!.content, next.content);
    expect((await db.messageById('a'))!.sourceRevision, 1);
    expect(await sql.query('messages'), hasLength(2));
    expect(await db.claimNextPostTurnJob(), isNotNull);
  });

  for (final action in ['stop', 'retry', 'confirm', 'stale']) {
    test('R10.5 +615 parked reroll remains scoped to the old source on $action', () async {
      await sql.update('generation_jobs', {
        'status': 'awaiting_confirmation', 'assistant_source_revision': action == 'stale' ? 2 : 1,
        'partial_content': next.content, 'run_token': '',
      }, where: 'id = ?', whereArgs: [jobId]);
      expect(await db.claimNextPostTurnJob(), isNull);
      if (action == 'stale') {
        expect(await db.restartGenerationDraft(jobId), isFalse);
        expect(await db.cancelGenerationJobByUser(jobId), isFalse);
        await checkPrevious();
      } else if (action == 'stop') {
        expect(await db.cancelGenerationJobByUser(jobId), isTrue);
        await checkWithdrawn();
        expect((await db.recentGenerationInterruptions()).single.userContent, user.content);
      } else if (action == 'retry') {
        await db.setSetting('transfer_lock', '1');
        expect(await db.restartGenerationDraft(jobId), isFalse);
        await checkPrevious();
        await db.setSetting('transfer_lock', '0');
        expect(await db.restartGenerationDraft(jobId), isTrue);
        await checkWaiting();
        final run = (await db.claimGenerationJob(jobId))!;
        expect(run.completedAt, isNull);
        expect(await commit(run.runToken), isTrue);
      } else {
        final run = (await db.claimGenerationDraftForConfirmation(jobId))!;
        expect(await commit(run.runToken), isTrue);
        expect((await db.messageById(old.id))!.content, next.content);
        expect(await sql.query('message_language_variants'), isEmpty);
      }
    });
  }

  test('R10.5 a rejected start leaves the previous answer untouched', () async {
    await db.setSetting('transfer_lock', '1');
    expect(await db.restartLatestCompletedReply(old.id), isNull);
    await checkPrevious();
    await db.setSetting('transfer_lock', '0');
    await sql.execute('''CREATE TRIGGER reject_restart BEFORE UPDATE OF status ON generation_jobs
      WHEN NEW.status = 'pending' BEGIN SELECT RAISE(ABORT, 'test rollback'); END''');
    await expectLater(db.restartLatestCompletedReply(old.id), throwsA(isA<DatabaseException>()));
    await checkPrevious();
  });

  test('R10.5 late commit rejection rolls back only the new answer', () async {
    await db.restartLatestCompletedReply(old.id);
    final run = (await db.claimGenerationJob(jobId))!;
    await expectLater(db.completeGenerationJobIfCurrent(jobId: jobId, runToken: run.runToken,
        assistant: next, verifyIslandBinding: () async => throw StateError('late binding changed')),
        throwsStateError);
    await checkWaiting();
    expect(await commit(run.runToken), isTrue);
    expect(await db.cancelGenerationJobByUser(jobId), isFalse);
    expect((await db.messageById('a'))!.content, next.content);
  });
}
