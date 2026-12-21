import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/memory_extractor.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void registerR03PostTurnCases() {
  const lease = 'post_turn_memory_lease';
  late AppDatabase db;
  late ChatMessage user, assistant;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key': 'test-only'});
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    await db.setSetting('post_turn_max_attempts', '1');
    final at = DateTime.now().subtract(const Duration(minutes: 3));
    final created = await db.createGenerationTurn(
      user: ChatMessage(id: 'u1', role: 'user', content: '今天看到落叶。', createdAt: at),
      assistantMessageId: 'a1', model: 'deepseek-v4-flash', reasoningEffort: 'high',
    );
    final running = (await db.claimGenerationJob(created.id))!;
    expect(await db.completeGenerationJobIfCurrent(
      jobId: running.id, runToken: running.runToken,
      assistant: ChatMessage(id: 'a1', role: 'assistant', content: '很适合秋天。',
          createdAt: at.add(const Duration(seconds: 1))),
    ), isTrue);
    user = (await db.messageById('u1'))!;
    assistant = (await db.messageById('a1'))!;
  });

  tearDown(() => db.closeForTesting());

  Future<Map<String, Object?>> row() async =>
      (await (await db.database).query('post_turn_jobs',
          where: 'assistant_message_id = ?', whereArgs: ['a1'])).single;

  test('freeze during the model call returns the claim before releasing the lease', () async {
    String? freeze;
    final client = DeepSeekClient(client: MockClient((_) async {
      freeze ??= await db.acquireTransferFreeze(purpose: 'backup_export');
      return http.Response(jsonEncode({'choices': [
        {'message': {'content': '{}'}, 'finish_reason': 'stop'},
      ]}), 200, headers: {'content-type': 'application/json; charset=utf-8'});
    }));
    addTearDown(client.close);
    final pending = <Future<void>>[];
    await MemoryExtractor(db: db, client: client, desireEngine: DesireEngine(db))
        .drainPending(retryIfBusy: false, maxJobs: 1, trackMaintenance: pending.add);
    expect(pending, isEmpty);
    expect(freeze, isNotNull);
    expect(await db.ownsTransferFreeze(freeze!), isTrue);
    expect(await db.isLocalLeaseHeld(lease), isFalse);
    final paused = await row();
    expect(paused['status'], 'retry_wait');
    expect(paused['attempts'], 0);
    expect(paused['run_token'], '');
    expect(paused['result_json'], '');
    expect(paused['desire_applied_at'], isNull);
    expect((await db.nextPostTurnRecoveryDelay())!.inSeconds, lessThanOrEqualTo(30));
    // Cancelling the backup no longer leaves regeneration blocked for 15 min.
    expect(await db.releaseTransferFreeze(freeze!), isTrue);
    final reopened = (await db.restartLatestCompletedReply('a1'))!;
    expect(await db.wakeRetryablePostTurnJobs(), 0);
    expect(await db.nextPostTurnRecoveryDelay(), isNull);
    expect(await db.claimNextPostTurnJob(), isNull);
    expect(await db.cancelGenerationJobByUser(reopened.id), isTrue);
    expect(await db.wakeRetryablePostTurnJobs(), 0);
    expect(await db.claimNextPostTurnJob(), isNull);
    expect(await (await db.database).query('post_turn_jobs', where: 'id = ?', whereArgs: [paused['id']]), isEmpty);
  });

  test('returning a frozen job keeps the exact saved proposal and prior pulse', () async {
    await (await db.database).update('post_turn_jobs', {'attempts': 2, 'desire_applied_at': 123});
    expect(await db.tryAcquireLocalLease(lease), isTrue);
    final job = (await db.claimNextPostTurnJob(requireLease: true))!;
    const result = '{"memories":[]}';
    expect(await db.checkpointPostTurnProposal(id: job.id, runToken: job.runToken,
        workFence: job.workFence, resultJson: result), isTrue);
    final freeze = await db.acquireTransferFreeze(purpose: 'backup_export');
    expect(await db.checkpointPostTurnProposal(id: job.id, runToken: job.runToken,
        workFence: job.workFence, resultJson: 'stale'), isFalse);
    expect(await db.markPostTurnJobDone(job.id, job.runToken, workFence: job.workFence), isFalse);
    expect(await db.suspendPostTurnJob(job, user, assistant), isTrue);
    expect(await db.suspendPostTurnJob(job, user, assistant), isFalse);
    await db.releaseLocalLease(lease);
    expect(await db.releaseTransferFreeze(freeze), isTrue);
    expect(await db.wakeRetryablePostTurnJobs(), 1);
    expect(await db.tryAcquireLocalLease(lease), isTrue);
    final resumed = (await db.claimNextPostTurnJob(requireLease: true))!;
    expect(resumed.runToken, isNot(job.runToken));
    expect(resumed.resultJson, result);
    expect(resumed.attempts, 3);
    expect(resumed.desireAppliedAt?.millisecondsSinceEpoch, 123);
    expect(await db.markPostTurnJobDone(resumed.id, resumed.runToken, workFence: resumed.workFence), isTrue);
    await db.releaseLocalLease(lease);
  });

  for (final changed in ['state_generation', 'runtime_state_epoch_v1', 'lease', 'run_token']) {
    test('old claim cannot touch a replacement after $changed changes', () async {
      expect(await db.tryAcquireLocalLease(lease), isTrue);
      final job = (await db.claimNextPostTurnJob(requireLease: true))!;
      if (changed == 'lease') {
        await db.releaseLocalLease(lease);
        expect(await db.tryAcquireLocalLease(lease), isTrue);
      } else if (changed == 'run_token') {
        await (await db.database).update('post_turn_jobs', {'run_token': 'new-owner'});
      } else {
        await db.setSetting(changed, changed == 'state_generation' ? '999' : 'new-archive');
      }
      final before = await row();
      expect(await db.checkpointPostTurnProposal(id: job.id, runToken: job.runToken,
          workFence: job.workFence, resultJson: 'stale'), isFalse);
      final freeze = await db.acquireTransferFreeze(purpose: 'backup_restore');
      expect(await db.suspendPostTurnJob(job, user, assistant), isFalse);
      expect(await db.releaseTransferFreeze(freeze), isTrue);
      expect(await db.suspendPostTurnJob(job, user, assistant), isFalse);
      expect(await row(), before);
      await db.releaseLocalLease(lease);
    });
  }
}
