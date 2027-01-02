import 'dart:async';
import 'dart:io';

import 'package:ai_companion_localfirst/core/agent/valley_fishing_tool.dart';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/valley/valley_sharing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'valley_fishing_test.dart' show Device, original, factRow;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const diary = '看看山谷日记';
  const revision = 'f1234567-1234-1234-1234-123456789abc';
  Future<bool> current() async => true;
  late Device d;
  setUp(() async {
    d = Device();
    await d.bind();
  });

  test('revalidation never opens another topic, rejects revoked or replaced excerpts', () async {
    final reads = d.reads;
    final result = await ValleyFishingTool.runFacts(d.link, diary, current);
    final check = result.valleyCurrent!;
    expect(await check(inTransaction: false), isTrue);
    expect(await check(inTransaction: true), isTrue);
    for (final row in [
      <String, Object?>{'version': 2, 'status': 'disabled'},
      {...factRow('diary'), 'revision': revision},
      {...factRow('diary'), 'residentId': 'same-name-new-id'},
      {...factRow('diary'), 'branch': revision},
      {...factRow('diary'), 'savedAt': 1798503012184},
      factRow('diary', lines: ['替换了的正文']),
    ]) {
      d.factOverride = (_) async => row;
      expect(await check(inTransaction: false), isFalse);
      expect(await check(inTransaction: true), isFalse);
    }
    expect(d.reads, reads);
    expect(d.factReads, everyElement('diary'));
    d.factOverride = null;
    d.owner = 'restored';
    expect(await check(inTransaction: false), isFalse);
  });

  test('joined read and empty answers keep the exact binding and every projection', () async {
    final query = await ValleyFishingTool.runFacts(
        d.link, '看看山谷日记，最近一竿钓到了什么', current);
    expect(await query.valleyCurrent!(inTransaction: false), isTrue);
    d.row = {...original, 'itemName': '鳗鱼'};
    expect(await query.valleyCurrent!(inTransaction: false), isFalse);
    d.factOverride = (topic) async => factRow(topic, lines: []);
    final empty = await ValleyFishingTool.runFacts(d.link, diary, current);
    expect(await empty.valleyCurrent!(inTransaction: false), isTrue);
    await d.link.disconnect();
    await d.bind();
    expect(await empty.valleyCurrent!(inTransaction: false), isFalse);
    expect(await query.valleyCurrent!(inTransaction: true), isFalse);
  });

  test('late successful answer rolls back the actual chat transaction on revocation', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final at = DateTime.now();
    final pending = await db.createGenerationTurn(
        user: ChatMessage(id: 'question', role: 'user', content: diary, createdAt: at),
        assistantMessageId: 'answer', model: 'deepseek-v4-flash', reasoningEffort: 'high');
    final job = (await db.claimGenerationJob(pending.id))!;
    final result = await ValleyFishingTool.runFacts(d.link, diary, current);
    final check = result.valleyCurrent!;
    expect(await check(inTransaction: false), isTrue);
    final reply = Completer<void>();
    Future<bool> commit() async {
      await reply.future;
      return db.completeGenerationJobIfCurrent(
        jobId: job.id, runToken: job.runToken,
        assistant: ChatMessage(id: 'answer', role: 'assistant',
            content: '山谷的灯塔橙花', createdAt: at.add(const Duration(seconds: 1))),
        verifyValleyRead: () => requireCurrentSource(() => check(inTransaction: true)),
      );
    }
    final lateReply = commit();
    d.factOverride = (_) async => {'version': 2, 'status': 'disabled'};
    reply.complete();
    await expectLater(lateReply, throwsA(isA<GenerationSuspendedByRuntimeGateException>()));
    expect(await db.messageById('answer'), isNull);
    expect((await db.generationJobById(job.id))!.status, 'running');
    d.factOverride = null;
    expect(await commit(), isTrue);
    expect(await db.messageById('answer'), isNotNull);
  });

  test('a pending share cannot advance progress after provider revocation or rollback', () async {
    final directory = await Directory.systemTemp.createTemp('valley-guard-');
    addTearDown(() async { await directory.delete(recursive: true); });
    final stamp = (original['savedAt'] as int) + 1000;
    final now = DateTime.fromMillisecondsSinceEpoch(stamp + 100);
    final sharing = ValleySharing.inject(d.link, () async => directory, clock:()=>now);
    expect(await sharing.enable(includeResults: false, current: current), ValleyShareMode.fishing);
    final saved = {...original, 'seq': 2, 'time': 1870, 'at': 1860, 'revision': revision,
        'savedAt': stamp, 'eventSavedAt': stamp};
    d.row = saved;
    final offer = (await sharing.offer(now))!;
    for (final row in [
      <String, Object?>{'version': 1, 'status': 'disabled'}, original,
      {...saved, 'residentId': 'same-name-new-id'},
    ]) {
      d.row = row;
      expect(await sharing.localCurrent(offer), isTrue);
      expect(await sharing.current(offer, now: now), isFalse);
      expect(await sharing.stageDelivery(offer), isFalse);
    }
    d.row = saved;
    expect((await sharing.offer(now))!.messageId, offer.messageId);
    expect(await sharing.stageDelivery(offer), isTrue);
    await d.link.disconnect();
    expect(await sharing.stageDelivery(offer), isFalse);
  });
}
