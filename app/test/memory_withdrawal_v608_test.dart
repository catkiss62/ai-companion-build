import 'package:ai_companion_localfirst/core/memory/memory_browse_repository.dart';
import 'package:ai_companion_localfirst/core/memory/memory_galaxy_projection.dart';
import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/conversation_source_store.dart';
import 'package:ai_companion_localfirst/core/database/derived_source_store.dart';
import 'package:ai_companion_localfirst/core/memory/memory_admission_policy.dart';
import 'package:ai_companion_localfirst/core/memory/memory_revision.dart';
import 'package:ai_companion_localfirst/core/memory/memory_successor_recall.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/message_attachment.dart';
import 'package:ai_companion_localfirst/core/models/personality_learning.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  final at = DateTime(2026, 1, 3);
  const flower = '用户喜欢紫色珊瑚';
  ChatMessage user(String id) => ChatMessage(
      id: id, role: 'user', content: '我喜欢紫色珊瑚', createdAt: at);

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
  });
  tearDown(() => db.closeForTesting());

  Future<void> evidence(String id, String body,
      {bool pinned = false, String dependency = 'user_basis'}) async {
    expect(await db.insertMemory(
      kind: 'preference', content: body, importance: .8, pinned: pinned,
      source: 'conversation_turn:reply-$id@r0', sourceUserMessageId: id,
      sourceObservedAt: at,
      sourceContextJson: jsonEncode({'dependency': dependency}),
    ), isTrue);
  }


  for (final mode in ['nochange','activeEdit','withdraw','editAfter','locked','unpin','archive','restore','independent']){
    test('AUD3 galaxy $mode', () async {
      if(mode=='independent') await db.insertMemory(kind:'preference',content:flower,source:'independent',importance:.8,sourceObservedAt:at.subtract(const Duration(days:2)));
      final job=await db.createGenerationTurn(user:user('u'),assistantMessageId:'a',model:'deepseek-v4-flash',reasoningEffort:'high');
      await evidence('u',flower,pinned:mode=='locked'||mode=='unpin');
      final old=(await db.listMemories()).firstWhere((m)=>m.content==flower);
      if(const ['withdraw','editAfter','locked','unpin','independent'].contains(mode)) await db.cancelGenerationJobByUser(job.id);
      if(mode=='archive'||mode=='restore')await db.setMemoryStatus(old.id,'archived');
      if(mode=='restore')await db.setMemoryStatus(old.id,'active');
      final edit=mode=='activeEdit'||mode=='editAfter';
      if(edit||mode=='unpin') await db.updateMemoryItem(id:old.id,content:mode=='unpin'?flower:'用户喜欢蓝色水母',tags:const [],confidence:.94,importance:.9,pinned:false);
      final browser=MemoryBrowseRepository(db);
      final page=await browser.page(status:mode=='archive'?'archived':'active');
      final visible=page.items.where((m)=>m.id==old.id).firstOrNull;
      final stars=(MemoryGalaxyProjection.fromItems(await browser.allActive())['stars'] as List);
      final details=await db.memoryEvidenceFor(old.id,limit:8);
      final hits=await db.relevantMemories(edit?'我喜欢蓝色水母吗？':'我喜欢紫色珊瑚吗？',retrievalMode:'explicitRecall',recordRecall:false,promptAdmission:true);
      print('AUD3 galaxy mode=$mode shown=${visible?.content} valid=${visible?.sourceValid} support=${visible?.evidenceCount} pinned=${visible?.pinned} details=${details.length} withdrawn=${details.where((r)=>r["source_valid"]==0).length} stars=${stars.length} hit=${hits.any((m)=>m.id==old.id)}');
    });
  }
  for (final interrupt in [false, true]) {
    test('withdraw user evidence on ${interrupt ? 'transport failure' : 'stop'} '
        'without dropping remote outcomes or pinned content', () async {
      final job = await db.createGenerationTurn(user: user('u'),
        assistantMessageId: 'a', model: 'deepseek-v4-flash', reasoningEffort: 'high');
      final sql = await db.database;
      final source = (await ConversationSourceStore.captureMessage(sql, 'u'))!;
      await evidence('u', flower);
      await evidence('u', '手工锁定', pinned: true);
      await evidence('u', '已经寄出的包裹', dependency: 'external_outcome');
      expect(await db.applyPersonalityLearningProposal(
        proposal: PersonalityLearningProposal(
          scope: PersonalityLearningScope.userPreference,
          subjectKey: 'user.preference.communication.less_formal',
          proposition: '用户偏好少一些客套',
          polarity: PersonalityLearningPolarity.support,
          evidenceKind: PersonalityLearningEvidenceKind.explicitPreference,
          evidenceText: '以后少些客套', confidence: .99),
        context: const PersonalityLearningContext.ordinary(),
        sourceMessageId: 'u', assistantMessageId: '',
        observedAt: at, userSource: source,
      ), isTrue);
      if (interrupt) {
        // Simulate a save made before user stamps also had dependency links.
        await sql.delete('derived_source_links',
            where: "owner_kind='personality_evidence'");
        final running = (await db.claimGenerationJob(job.id))!;
        expect(await db.interruptGenerationJob(job.id,
            runToken: running.runToken, reason: 'offline'), isTrue);
      } else {
        expect(await db.cancelGenerationJobByUser(job.id), isTrue);
      }
      expect(await db.messageById('u'), isNull);
      expect((await db.listMemories()).map((m) => m.content),
          unorderedEquals(['手工锁定', '已经寄出的包裹']));
      expect((await sql.query('personality_learning_candidates')).single['support_count'], 0);
      expect((await sql.query('personality_learning_evidence')).single['source_valid'], 0);
      expect((await sql.query('memory_items', where: 'content=?',
          whereArgs: [flower])).single['source_valid'], 0);
    });
  }

  test('deleting a photo rolls support back to the actual earlier vote, not revision edges', () async {
    final sql = await db.database;
    final first = at.subtract(const Duration(days: 2));
    await db.insertMemory(kind: 'preference', content: flower,
        source: 'independent', importance: .8, sourceObservedAt: first);
    await db.insertMessageWithAttachments(user('u'), [
      MessageAttachment(id: 'photo', messageId: 'u', kind: 'image',
        originalPath: 'local', thumbnailPath: 'local-thumb', mimeType: 'image/png',
        byteSize: 8, width: 1, height: 1, source: 'gallery', createdAt: at),
    ]);
    await evidence('u', flower);
    final original = (await db.listMemories()).single;
    expect(original.evidenceCount, 2);
    await sql.insert('memory_evidence', {
      'id': 'edge', 'memory_id': original.id, 'source': 'revision',
      'evidence_text': '更正关系', 'relation': 'correction_to:successor',
      'observed_at': at.millisecondsSinceEpoch,
      'source_observed_at': at.millisecondsSinceEpoch,
    });
    await db.insertMessage(ChatMessage(id: 'peer', role: 'user', content: '另一条记录', createdAt: first));
    await db.insertConversationSummary(fromAt: first, toAt: at, summary: '共同的阶段总结');
    final summaryId = (await sql.query('conversation_summaries')).single['id'] as String;
    await sql.update('conversation_summaries', {'source_batch_hash': 'batch'});
    for (final id in ['u', 'peer']) {
      await DerivedSourceStore.link(sql, kind: 'summary', ownerId: summaryId,
          sourceId: id, revision: 0, role: 'user_basis');
      await sql.insert('conversation_summary_sources', {
        'message_id': id, 'state': 'covered', 'covered_batch_hash': 'batch',
        'ingest_seq': id == 'u' ? 1 : 2, 'source_json': '{}',
      });
    }
    expect(await db.deleteAttachmentMessage('u'), hasLength(1));
    expect(await db.recentConversationSummaries(), isEmpty);
    final survivor = (await sql.query('conversation_summary_sources')).single;
    expect(survivor['message_id'], 'peer');
    expect(survivor['state'], 'pending');
    final live = (await db.listMemories()).single;
    expect(live.id, original.id);
    expect(live.evidenceCount, 1);
    expect(live.evidenceTimeKnown, isTrue);
    expect(live.lastEvidenceAt, first);
    expect(live.firstObservedAt, first);
    expect(MemoryAdmissionPolicy.mayChangeCurrent(live,
        first.add(const Duration(hours: 3))), isTrue);
  });

  test('unproven old dates stay unknown when a newer confirmation is lost', () async {
    await db.insertMemory(kind: 'preference', content: flower,
        source: 'legacy', importance: .8);
    await db.insertMessage(user('u'));
    await evidence('u', flower);
    expect((await db.listMemories()).single.evidenceTimeKnown, isTrue);
    await db.insertMessage(ChatMessage(id: 'u', role: 'user',
        content: '改写后的内容', createdAt: at));
    final item = (await db.listMemories()).single;
    expect(item.evidenceCount, 1);
    expect(item.evidenceTimeKnown, isFalse);
  });

  test('legacy identifiers and revision suffixes match exactly', () async {
    final sql = await db.database;
    for (final key in ['a_', 'a_b', 'ax', 'a_@r1', 'a_@r10', 'a_@r1|special_style:test']) {
      await db.insertMemory(kind: 'shared_experience', content: '同游$key',
          source: 'conversation_turn:$key', importance: .8);
    }
    await sql.transaction((txn) => DerivedSourceStore.revoke(txn, 'a_', 1));
    expect((await db.listMemories()).map((m) => m.content),
        unorderedEquals(['同游a_', '同游a_b', '同游ax', '同游a_@r10']));
  });

  test('missing cancelled source on restore blocks sole support and summary, read only', () async {
    final sql = await db.database;
    final job = await db.createGenerationTurn(user: user('u'),
      assistantMessageId: 'a', model: 'deepseek-v4-flash', reasoningEffort: 'high');
    await evidence('u', flower);
    await db.insertMemory(kind: 'preference', content: '另一条完整证据',
        importance: .8, source: 'independent');
    await evidence('u', '另一条完整证据');
    await db.insertConversationSummary(fromAt: at, toAt: at, summary: flower);
    final row = (await sql.query('conversation_summaries')).single;
    await DerivedSourceStore.link(sql, kind: 'summary', ownerId: row['id'] as String,
        sourceId: 'u', revision: 0, role: 'user_basis');
    await sql.update('generation_jobs', {'status': 'cancelled_by_user'},
        where: 'id=?', whereArgs: [job.id]);
    await sql.delete('messages', where: 'id=?', whereArgs: ['u']);
    expect((await db.listMemories()).single.content, '另一条完整证据');
    expect(await db.recentConversationSummaries(), isEmpty);
    expect(await db.recallConversationSummaries('紫色珊瑚'), isEmpty);
    expect(await sql.query('memory_items', where: 'source_valid=1'), hasLength(2));
    expect(await sql.query('conversation_summaries', where: 'source_valid=1'), hasLength(1));
  });

  test('invalid facts cannot block editing, restoring or correcting a live fact', () async {
    const key = 'user.coral.location';
    final sql = await db.database;
    await db.insertMemory(kind: 'user_profile', content: '珊瑚放在门口',
        subjectKey: key, importance: .8, source: 'first');
    await sql.update('memory_items', {'source_valid': 0});
    await db.insertMemory(kind: 'user_profile', content: '珊瑚放在客厅',
        subjectKey: key, importance: .8, source: 'second');
    final active = (await db.listMemories()).single;
    await db.updateMemoryItem(id: active.id, content: '珊瑚放在客厅窗边',
        importance: .8, confidence: .9, tags: const []);
    await db.setMemoryStatus(active.id, 'archived');
    await db.setMemoryStatus(active.id, 'active');
    final target = (await db.listMemories()).single;
    await db.insertMessage(ChatMessage(id: 'u', role: 'user',
        content: '其实珊瑚在书房', createdAt: at));
    await db.insertMessage(ChatMessage(id: 'a', role: 'assistant',
        content: '知道了', createdAt: at.add(const Duration(seconds: 1))));
    expect(await db.insertMemory(kind: 'user_profile', content: '珊瑚放在书房',
      subjectKey: key, importance: .8, confidence: .9, source: 'conversation_turn:a',
      targetMemoryId: target.id, expectedTarget: MemoryRevisionSnapshot.capture(target),
      sourceUserMessageId: 'u', sourceAssistantMessageId: 'a',
      userEvidenceQuote: '其实珊瑚在书房', evidenceMode: 'correct',
      revisionKind: 'correction'), isTrue);
    expect((await db.listMemories()).single.content, '珊瑚放在书房');
    await expectLater(db.setMemoryStatus(active.id, 'active'), throwsStateError);
  });

  test('empty-key experience successor requires reciprocal valid links at every hop', () async {
    final sql = await db.database;
    for (final (id, previous, next, text) in [
      ('a', '', 'b', '我们一起看过紫色珊瑚'),
      ('b', 'a', 'c', '我们一起看过绿色贝壳'),
      ('c', 'b', null, '我们一起看过蓝色水母'),
    ]) {
      await sql.insert('memory_items', {
        'id': id, 'kind': 'shared_experience', 'content': text,
        'importance': .8, 'confidence': .9, 'source': 'fixture',
        'semantic_type': 'shared_experience', 'subject_key': '',
        'status': next == null ? 'active' : 'superseded',
        'superseded_by': next, 'revision_of': previous,
        'created_at': 1, 'updated_at': 2,
      });
    }
    Future<List<String>> find() async =>
      (await MemorySuccessorRecall.find(sql, '紫色珊瑚')).map((m) => m.id).toList();
    expect(await find(), ['c']);
    await sql.update('memory_items', {'revision_of': ''}, where: "id='b'");
    expect(await find(), isEmpty);
    await sql.update('memory_items', {'revision_of': 'a','source_valid': 0}, where: "id='b'");
    expect(await find(), isEmpty);
  });
}
