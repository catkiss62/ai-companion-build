import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/memory_extractor.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/generation_job.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  test('R10 reject only structured access failures, not quota or prose', () {
    expect(() => FirstChannelFailure.checkFrame(200, {
      'base_resp': {'status_code': 1004},
      'error': {'message': '2053'},
    }), throwsA(isA<FirstChannelFailure>().having(isModelAccessRejected, 'typed auth', true)));
    expect(isModelAccessRejected(const FirstChannelFailure(200, 1004)), isTrue);
    expect(isModelAccessRejected(const FirstChannelFailure(200, 1004, false)), isFalse);
    expect(isModelAccessRejected(const FirstChannelFailure(403, 2062)), isFalse);
    expect(isModelAccessRejected(const FirstChannelFailure(403, 2056)), isFalse);
    expect(isModelAccessRejected(const DeepSeekException(429, '401')), isFalse);
    expect(isModelAccessRejected(StateError('HTTP 403')), isFalse);
  });
  late AppDatabase db;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key': 'test-only'});
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
  });
  tearDown(() async {
    FlutterSecureStorage.setMockInitialValues({});
    await db.closeForTesting();
  });
  Future<GenerationJob> turn(String id) async {
    final job = await db.createGenerationTurn(
        user: ChatMessage(id: 'u$id', role: 'user', content: '今天看到落叶。',
            createdAt: DateTime.now().subtract(const Duration(minutes: 3))),
        assistantMessageId: 'a$id', model: 'deepseek-v4-flash', reasoningEffort: 'high');
    return (await db.claimGenerationJob(job.id))!;
  }

  for (final status in [401, 403, 429, 503]) {
    test('R10 post-turn HTTP $status respects credential wait and network wake', () async {
      final running = await turn('1');
      expect(await db.completeGenerationJobIfCurrent(jobId: running.id, runToken: running.runToken,
          assistant: ChatMessage(id: 'a1', role: 'assistant', content: '很适合秋天。',
              createdAt: DateTime.now().subtract(const Duration(minutes: 2)))), isTrue);
      var calls = 0;
      final client = DeepSeekClient(client: MockClient((_) async {
        calls++;
        return http.Response('{"error":{"message":"401 503 private-fixture"}}', status);
      }));
      addTearDown(client.close);
      await MemoryExtractor(db: db, client: client, desireEngine: DesireEngine(db))
          .drainPending(retryIfBusy: false, maxJobs: 1);
      expect(calls, greaterThan(0));
      final row = (await (await db.database).query('post_turn_jobs')).single;
      if (status == 401 || status == 403) {
        expect(row['status'], 'failed');
        expect(row['last_error'], GenerationJob.accessDenied);
        expect(row['next_retry_at'], isNull);
        expect(await db.getSetting('last_memory_error'), isNot(contains('private-fixture')));
        expect(await db.wakeRetryablePostTurnJobs(), 0);
        expect(await db.nextPostTurnRecoveryDelay(), isNull);
        expect(await db.claimNextPostTurnJob(), isNull);
        await db.setSetting('transfer_lock', '1');
        expect(await db.resumeAfterFirstChannelSave(), 0);
        await db.setSetting('transfer_lock', '0');
        expect(await db.resumeAfterFirstChannelSave(), 1);
        expect(await db.resumeAfterFirstChannelSave(), 0);
      } else {
        expect(row['status'], 'retry_wait');
        expect(row['next_retry_at'], isNotNull);
        expect(await db.resumeAfterFirstChannelSave(), 0);
        expect(await db.wakeRetryablePostTurnJobs(), 1);
      }
      final retry = (await db.claimNextPostTurnJob())!;
      expect(retry.id, row['id']);
      expect(retry.attempts, 2);
    });
  }
  test('R10.5 access repair leaves a failed reroll available for manual retry only', () async {
    final run = await turn('r');
    expect(await db.completeGenerationJobIfCurrent(jobId: run.id, runToken: run.runToken,
        assistant: ChatMessage(id: 'ar', role: 'assistant', content: '旧答', createdAt: DateTime.now())), isTrue);
    final job = (await db.restartLatestCompletedReply('ar'))!;
    final retry = (await db.claimGenerationJob(job.id))!;
    await db.failGenerationJob(job.id, runToken: retry.runToken, error: GenerationJob.accessDenied,
        recoverable: false, waitForAccess: true);
    expect(await db.resumeAfterFirstChannelSave(), 0);
    expect(await db.nextRecoverableGenerationJob(), isNull);
    expect(await db.messageById('ar'), isNull);
    expect((await db.failedGenerationNeedingAttention())!.id, job.id);
    expect(await db.retryFailedGenerationJob(job.id), isTrue);
    expect((await db.nextRecoverableGenerationJob())!.assistantSourceRevision, 1);
  });

  test('R10 access repair cannot wake an unsafe, unrelated or superseded failure', () async {
    final unsafe = await turn('1');
    await db.failGenerationJob(unsafe.id, runToken: unsafe.runToken,
        error: GenerationJob.accessDenied, recoverable: false);
    expect(await db.resumeAfterFirstChannelSave(), 0);
    expect(await db.retryFailedGenerationJob(unsafe.id), isTrue);
    final retry = (await db.claimGenerationJob(unsafe.id))!;
    await db.failGenerationJob(retry.id, runToken: retry.runToken,
        error: GenerationJob.accessDenied, recoverable: false, waitForAccess: true);
    await db.insertMessage(ChatMessage(id: 'later', role: 'user', content: '已另开一轮', createdAt: DateTime.now()));
    expect(await db.resumeAfterFirstChannelSave(), 0);
    expect(await db.nextRecoverableGenerationJob(), isNull);
  });
}
