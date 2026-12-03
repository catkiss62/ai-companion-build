import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/features/video/video_records.dart';
import 'package:ai_companion_localfirst/features/video/video_share_reply_queue.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test(
    'a queued receipt is still actionable when reading pauses or fails',
    () async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      final sql = await db.database;
      final records = VideoRecords(db);
      final now = DateTime.now();
      final share = {
        'id': 'a',
        'at': now.millisecondsSinceEpoch,
        'followup': true,
        'title': '探访栈桥',
        'source': 'local',
        'note': '看看码头',
      };
      for (final phase in [
        'running',
        'waiting',
        'paused',
        'failed',
        'changed',
      ]) {
        expect(await records.pending('', {...share, 'phase': phase}), isTrue);
        final offer = await records.waitingResponse(now, direct: 'a');
        expect(offer?['phase'], phase);
        expect(offer?['receipt'], true);
        expect(await VideoRecords.responseCurrent(sql, offer!), isTrue);
      }
      final first = (await records.waitingResponse(now, direct: 'a'))!;
      expect(
        await records.complete('', {...share, 'reply': '木栈桥旁有艘小船'}, [], []),
        isTrue,
      );
      final read = (await records.waitingResponse(now, direct: 'a'))!;
      expect(read['receipt'], isNull);
      expect(await VideoRecords.responseCurrent(sql, first), isTrue);
      await VideoRecords.answered(sql, VideoRecords.responseKey(read));
      expect(await VideoRecords.responseCurrent(sql, first), isFalse);
    },
  );

  test(
    'cancel, new share and scope replacement invalidate a held receipt',
    () async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      final sql = await db.database;
      final records = VideoRecords(db);
      final now = DateTime.now();
      final share = {
        'id': 'a',
        'at': now.millisecondsSinceEpoch,
        'phase': 'running',
        'followup': true,
        'title': '小船',
        'source': 'local',
      };
      await records.pending('', share);
      final first = (await records.waitingResponse(now, direct: 'a'))!;
      await records.pending('', share, clear: true);
      expect(await VideoRecords.responseCurrent(sql, first), isFalse);
      final next = {...share, 'id': 'b', 'at': now.millisecondsSinceEpoch + 1};
      await records.pending('', next);
      expect(await records.pending('', share), isFalse);
      expect(await VideoRecords.responseCurrent(sql, first), isFalse);
      final second = (await records.waitingResponse(now, direct: 'b'))!;
      await db.setSetting(AppDatabase.videoRestoreScopeKey, 'new-scope');
      expect(await VideoRecords.responseCurrent(sql, second), isFalse);
      expect(await records.pending('', next), isFalse);
    },
  );

  test('unanswered archived card recovers receipt then read; a sent receipt stays sent', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final sql = await db.database;
    final now = DateTime.now();
    final records = VideoRecords(db);
    final info = {
      'id': 'fast', 'at': now.millisecondsSinceEpoch, 'followup': true,
      'title': '鲸鱼', 'source': 'local', 'receipt_state': 'pending',
    };
    await records.pending('', {...info, 'phase': 'running'});
    await records.complete('', {...info, 'reply': '出现了一只手捧托盘的鲸鱼'}, [], []);
    final restored = VideoRecords(db);
    expect(await restored.waitingResponse(now), isNull);
    final first = await restored.waitingResponse(now, recoverReceipt: true);
    expect(first?['receipt'], isTrue);
    final held = (await restored.waitingResponse(now, direct: 'fast', expectedReceipt: true))!;
    expect(await VideoRecords.responseCurrent(sql, held), isTrue);
    await VideoRecords.linkTurn(sql, 'fast', 'receipt', now.millisecondsSinceEpoch, receipt: true);
    expect(await VideoRecords.responseCurrent(sql, held), isFalse);
    expect(await restored.waitingResponse(now, direct: 'fast', expectedReceipt: true), isNull);
    final read = (await restored.waitingResponse(now, recoverReceipt: true))!;
    expect(read['receipt'], isNull);
    expect(read['reply'], contains('托盘'));
    await VideoRecords.answered(sql, VideoRecords.responseKey(read));
    expect(await restored.waitingResponse(now, recoverReceipt: true), isNull);
  });

  testWidgets(
    'fast completion keeps the queued receipt ahead of the read reply',
    (tester) async {
      final queue = VideoShareReplyQueue();
      addTearDown(queue.cancel);
      final attempts = <String>[];
      Future<VideoReplyAttempt> submit(String stage) async {
        attempts.add(stage);
        return VideoReplyAttempt.finished;
      }

      expect(
        queue.start(job: 'a', receipt: true, attempt: (_) => submit('receipt')),
        isTrue,
      );
      expect(
        queue.start(job: 'a', receipt: true, attempt: (_) => submit('repeat')),
        isFalse,
      );
      expect(
        queue.start(job: 'a', receipt: false, attempt: (_) => submit('read')),
        isTrue,
      );
      await tester.pump(Duration.zero);
      await tester.pump(Duration.zero);
      expect(attempts, ['receipt', 'read']);
      expect(
        queue.start(job: 'a', receipt: true, attempt: (_) => submit('late')),
        isFalse,
      );
    },
  );
}
