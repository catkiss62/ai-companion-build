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

  for (final scenario in ['pending', 'running', 'waiting', 'failure', 'draft', 'interrupt', 'restore']) {
    test('R09 cancelling or failing a replacement retains the original pair: $scenario', () async {
      final reopened = (await db.restartLatestCompletedReply(old.id))!;
      expect(reopened.assistantSourceRevision, 1);
      expect((await sql.query('generation_jobs')).single['deep_thinking'], 1);
      await checkPrevious();
      expect(await db.claimNextPostTurnJob(), isNull);
      if (scenario == 'pending') {
        expect(await db.cancelGenerationJobByUser(jobId), isTrue);
      } else {
        final running = (await db.claimGenerationJob(jobId))!;
        final token = running.runToken;
        final attempt = (await db.captureGenerationAttemptFence(running))!;
        if (scenario == 'failure' || scenario == 'waiting') {
          final failure = await db.failGenerationJob(jobId, runToken: token,
              error: 'offline', recoverable: scenario == 'waiting');
          expect(failure!.status, scenario == 'waiting' ? 'retry_wait' : 'failed');
          await checkPrevious();
        }
        if (scenario == 'draft') {
          await db.holdGenerationJobForUserDecision(jobId, runToken: token,
              partialReasoning: '', partialContent: '截断的新版');
          await checkPrevious();
        }
        if (scenario == 'restore') {
          final snapshot = jsonDecode(jsonEncode(await db.exportAll())) as Map<String, dynamic>;
          await db.importAll(snapshot);
          await checkPrevious();
        }
        if (scenario == 'interrupt') {
          expect(await db.interruptGenerationJob(jobId, runToken: token, reason: 'offline'), isTrue);
        } else if (scenario != 'failure') {
          expect(await db.cancelGenerationJobByUser(jobId), isTrue);
        }
        expect(await attempt.matches(sql), isFalse);
        expect(await commit(token), isFalse);
      }
      await checkPrevious();
      final restored = (await db.generationJobById(jobId))!;
      expect(restored.status, 'completed');
      expect(restored.partialContent, old.content);
      expect(restored.assistantSourceRevision, 0);
      expect(await db.blockingGenerationJob(), isNull);
      expect(await db.restartLatestCompletedReply(old.id), isNotNull);
      final retry = (await db.claimGenerationJob(jobId))!;
      expect(await commit(retry.runToken), isTrue);
      expect((await db.messageById('a'))!.content, next.content);
      expect((await db.messageById('a'))!.sourceRevision, 1);
      expect(await sql.query('message_language_variants'), isEmpty);
      expect(await sql.query('messages'), hasLength(2));
      expect(await db.claimNextPostTurnJob(), isNotNull);
    });
  }

  test('R09 keeping the original is scoped to the exact replacement draft', () async {
    await db.restartLatestCompletedReply(old.id);
    final run = (await db.claimGenerationJob(jobId))!;
    final stale = (await db.holdGenerationJobForUserDecision(jobId, runToken: run.runToken,
        partialReasoning: '', partialContent: '候选一'))!;
    expect(await db.restartGenerationDraft(jobId), isTrue);
    final second = (await db.claimGenerationJob(jobId))!;
    expect(await db.keepPreviousAnswerForDraft(stale), isFalse);
    final fresh = (await db.holdGenerationJobForUserDecision(jobId, runToken: second.runToken,
        partialReasoning: '', partialContent: '候选二'))!;
    expect(await db.keepPreviousAnswerForDraft(stale), isFalse);
    expect((await db.blockingGenerationJob())!.partialContent, '候选二');
    await db.setSetting('transfer_lock', '1');
    expect(await db.keepPreviousAnswerForDraft(fresh), isFalse);
    await db.setSetting('transfer_lock', '0');
    expect(await db.keepPreviousAnswerForDraft(fresh), isTrue);
    expect(await db.keepPreviousAnswerForDraft(fresh), isFalse);
    await checkPrevious();
    expect(await db.blockingGenerationJob(), isNull);
    expect((await db.generationJobById(jobId))!.status, 'completed');
    expect(await db.claimNextPostTurnJob(), isNotNull);
  });

  test('R09 rejection after all writes rolls back the entire replacement', () async {
    await db.restartLatestCompletedReply(old.id);
    final run = (await db.claimGenerationJob(jobId))!;
    await expectLater(db.completeGenerationJobIfCurrent(jobId: jobId, runToken: run.runToken,
        assistant: next, verifyIslandBinding: () async => throw StateError('late binding changed')),
        throwsStateError);
    await checkPrevious();
    expect(await commit(run.runToken), isTrue);
    expect(await db.cancelGenerationJobByUser(jobId), isFalse);
    expect((await db.messageById('a'))!.content, next.content);
  });
}
