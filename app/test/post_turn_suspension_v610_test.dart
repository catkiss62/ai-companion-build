import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/memory_extractor.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/conversation_source_store.dart';
import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const lease = 'post_turn_memory_lease';
  late AppDatabase db;
  late DeepSeekClient client;
  late int calls;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key': 'test-only'});
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    await db.setSetting('post_turn_max_attempts', '1');
    calls = 0;
    client = DeepSeekClient(client: MockClient((request) async {
      calls++;
      return http.Response(jsonEncode({'choices': [
        {'message': {'content': '{}'}, 'finish_reason': 'stop'}
      ]}), 200, headers: {'content-type': 'application/json; charset=utf-8'});
    }));
  });

  tearDown(() async {
    client.close();
    await db.closeForTesting();
  });

  Future<void> turn(int n) async {
    final at = DateTime.now().subtract(Duration(minutes: 10 - n));
    final created = await db.createGenerationTurn(
      user: ChatMessage(id: 'u$n', role: 'user', content: '今天看到落叶。', createdAt: at),
      assistantMessageId: 'a$n', model: 'deepseek-v4-flash', reasoningEffort: 'high');
    final running = (await db.claimGenerationJob(created.id))!;
    expect(await db.completeGenerationJobIfCurrent(
      jobId: running.id, runToken: running.runToken,
      assistant: ChatMessage(id: 'a$n', role: 'assistant', content: '很适合秋天。',
          createdAt: at.add(const Duration(seconds: 1))),
    ), isTrue);
    await (await db.database).update('post_turn_jobs',
        {'created_at': at.millisecondsSinceEpoch},
        where: 'assistant_message_id = ?', whereArgs: ['a$n']);
  }

  Future<Map<String, Object?>> row(int n) async =>
      (await (await db.database).query('post_turn_jobs',
          where: 'assistant_message_id = ?', whereArgs: ['a$n'])).single;

  Future<void> drain({bool suspended = false, int? maxJobs}) async {
    final worker = suspended
        ? (DeepSeekClient(client: MockClient((_) async => throw StateError('closed')))..close())
        : client;
    final pending = <Future<void>>[];
    await MemoryExtractor(db: db, client: worker, desireEngine: DesireEngine(db))
        .drainPending(retryIfBusy: false, maxJobs: maxJobs, trackMaintenance: pending.add);
    await Future.wait(pending);
    if (suspended) expect(pending, isEmpty);
  }

  test('closed worker yields once, live worker takes over even at attempt limit 1', () async {
    await turn(1);
    final sql = await db.database;
    await sql.update('post_turn_jobs', {
      'status': 'failed', 'attempts': 1, 'last_error': 'generation_suspended_by_runtime_gate',
    });
    await turn(2);
    await turn(3);
    await db.setSetting('last_memory_error', 'prior');
    await drain(suspended: true);
    final paused = await row(2);
    expect(paused['status'], 'retry_wait');
    expect(paused['attempts'], 0);
    expect(paused['run_token'], '');
    expect(paused['next_retry_at'] as int, greaterThan(DateTime.now().millisecondsSinceEpoch));
    expect(paused['result_json'], '');
    expect(paused['model_completed_at'], isNull);
    expect(paused['last_error'], startsWith('generation_suspended_by_runtime_gate:'));
    expect(await db.getSetting('last_memory_error'), 'prior');
    expect(await db.isLocalLeaseHeld(lease), isFalse);
    expect((await row(3))['status'], 'pending');
    expect(await db.wakeRetryablePostTurnJobs(), 1);
    await drain(maxJobs: 1);
    expect((await row(2))['status'], 'done');
    expect((await row(2))['attempts'], 1);
    expect((await row(2))['model_completed_at'], isNotNull);
    expect((await row(1))['status'], 'failed');
    expect((await row(3))['status'], 'pending');
    expect(calls, greaterThanOrEqualTo(1));
  });

  test('handoff preserves checkpoint, attempts and pulse and rejects stale owners', () async {
    await turn(1);
    final user = (await db.messageById('u1'))!;
    final assistant = (await db.messageById('a1'))!;
    await (await db.database).update('post_turn_jobs',
        {'attempts': 2, 'desire_applied_at': 123});
    expect(await db.tryAcquireLocalLease(lease), isTrue);
    final old = (await db.claimNextPostTurnJob())!;
    expect(await db.checkpointPostTurnProposal(id: old.id, runToken: old.runToken,
        resultJson: '{"memories":[]}'), isTrue);
    await db.setSetting('transfer_lock', '1');
    expect(await db.suspendPostTurnJob(old, user, assistant), isFalse);
    await db.setSetting('transfer_lock', '0');
    expect(await db.suspendPostTurnJob(old, user, assistant), isTrue);
    expect(await db.claimNextPostTurnJob(), isNull);
    expect((await db.nextPostTurnRecoveryDelay())!.inMilliseconds, greaterThan(0));
    await db.releaseLocalLease(lease);
    await db.wakeRetryablePostTurnJobs();
    expect(await db.tryAcquireLocalLease(lease), isTrue);
    final next = (await db.claimNextPostTurnJob())!;
    expect(next.runToken, isNot(old.runToken));
    expect(next.attempts, 3);
    expect(next.resultJson, '{"memories":[]}');
    expect(next.modelCompletedAt, isNotNull);
    expect(next.desireAppliedAt?.millisecondsSinceEpoch, 123);
    expect(await db.suspendPostTurnJob(old, user, assistant), isFalse);
    expect(await db.markPostTurnJobDone(old.id, old.runToken), isFalse);
    expect(await db.markPostTurnJobDone(next.id, next.runToken), isTrue);
    await db.releaseLocalLease(lease);
  });

  test('only committed regeneration withdraws the suspended job and enqueues a fresh one', () async {
    await turn(1);
    await drain(suspended: true);
    final old = await row(1);
    expect(old['status'], 'retry_wait');
    final reopened = (await db.restartLatestCompletedReply('a1'))!;
    expect((await row(1))['id'], old['id']);
    expect((await db.messageById('a1'))!.content, '很适合秋天。');
    expect(await db.wakeRetryablePostTurnJobs(), 0);
    expect(await db.nextPostTurnRecoveryDelay(), isNull);
    expect((await row(1))['next_retry_at'], old['next_retry_at']);
    expect(await db.claimNextPostTurnJob(), isNull);
    final running = (await db.claimGenerationJob(reopened.id))!;
    expect(await db.claimNextPostTurnJob(), isNull);
    expect(await db.completeGenerationJobIfCurrent(
      jobId: running.id, runToken: running.runToken,
      assistant: ChatMessage(id: 'a1', role: 'assistant', content: '换了新回答。',
          createdAt: DateTime.now())), isTrue);
    expect(await db.wakeRetryablePostTurnJobs(), 0);
    final fresh = await row(1);
    expect(fresh['id'], isNot(old['id']));
    expect(fresh['status'], 'pending');
    expect(fresh['last_error'], isEmpty);
    expect((await db.messageById('a1'))!.content, '换了新回答。');
    expect((await db.claimNextPostTurnJob())!.id, fresh['id']);
    expect(await db.claimNextPostTurnJob(), isNull);
  });

  test('an edited source cannot be resumed as the old prompt', () async {
    await turn(1);
    await drain(suspended: true);
    await (await db.database).update('messages', {'content': '改过的原话'},
        where: "id = 'u1'");
    await db.wakeRetryablePostTurnJobs();
    await drain(maxJobs: 1);
    expect((await row(1))['status'], 'failed');
    expect((await row(1))['last_error'], contains('post_turn_handoff_source_changed'));
    expect(calls, 0);
  });

  test('a stale checkpoint cannot commit any downstream effect', () async {
    await turn(1);
    final sql = await db.database;
    await sql.update('post_turn_jobs', {'result_json': jsonEncode({
      '_local_memory_time_sources_v1': {
        'user': (await ConversationSourceStore.qualifyMessage(sql, 'u1'))!.toJson(),
        'assistant': (await ConversationSourceStore.qualifyMessage(sql, 'a1'))!.toJson(),
      }
    })});
    await sql.update('messages', {'source_revision': 9}, where: "id = 'a1'");
    await drain(maxJobs: 1);
    final failed = await row(1);
    expect(failed['status'], 'failed');
    expect(failed['last_error'], contains('post_turn_checkpoint_source_changed'));
    expect(failed['desire_applied_at'], isNull);
    expect(calls, 0);
  });
}
