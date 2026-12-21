import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/turn_context_source.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/message_attachment.dart';
import 'package:ai_companion_localfirst/core/relationship/relationship_brain.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late Database sql;
  final at = DateTime.now().subtract(const Duration(minutes: 1));
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    sql = await db.database;
  });
  tearDown(() => db.closeForTesting());

  Future<String> prompt() async => (await RelationshipBrain(db).buildContext()).formatForPrompt();

  Future<({String job, TurnContextSource source})> complete(int n, {bool picture = false}) async {
    final user = ChatMessage(id: 'u$n', role: 'user', content: '看展安排$n',
        createdAt: at.add(Duration(seconds: n * 2)), attachments: [
          if (picture) MessageAttachment(id: 'pic$n', messageId: 'u$n', kind: 'image',
              originalPath: 'test.png', thumbnailPath: 'thumb.png', mimeType: 'image/png',
              byteSize: 10, width: 1, height: 1, source: 'gallery', createdAt: at, visionStatus: 'failed'),
        ]);
    final reply = ChatMessage(id: 'a$n', role: 'assistant', content: '好呀$n',
        createdAt: user.createdAt.add(const Duration(seconds: 1)));
    final job = await db.createGenerationTurn(user: user, assistantMessageId: reply.id,
        model: 'test', reasoningEffort: 'high');
    final run = (await db.claimGenerationJob(job.id))!;
    expect(await db.completeGenerationJobIfCurrent(jobId: job.id,
        runToken: run.runToken, assistant: reply), isTrue);
    return (job: job.id, source: TurnContextSource(user, reply));
  }

  Future<void> firstScene() async {
    final first = await complete(1);
    await db.applyInteractionSessionUpdate(action: 'open', sourceMessageId: 'u1',
        turnSource: first.source, title: '看展安排', premise: '周六见', boundaries: ['只看展'],
        continuityNote: '旧场景备注');
  }

  test('R11 a user-owned scene survives a reroll but not Stop or delayed extraction', () async {
    final turn = await complete(1);
    await db.applyInteractionSessionUpdate(action: 'open', sourceMessageId: 'u1',
        turnSource: turn.source, title: '新场景看展');
    expect(await db.restartLatestCompletedReply('a1'), isNotNull);
    expect(await prompt(), contains('新场景看展'));
    await db.applyInteractionSessionUpdate(action: 'update', sourceMessageId: 'u1',
        turnSource: turn.source, title: '迟到更新');
    expect(await prompt(), isNot(contains('迟到更新')));
    expect(await db.cancelGenerationJobByUser(turn.job), isTrue);
    await db.applyInteractionSessionUpdate(action: 'open', sourceMessageId: 'u1',
        title: '迟到重开');
    expect(await db.activeInteractionSession(), isNull);
    expect(await prompt(), isNot(contains('新场景看展')));
  });

  for (final change in ['update', 'open']) {
    test('R11 withdrawing a later $change restores only the earlier scene after backup', () async {
      await firstScene();
      final first = (await db.activeInteractionSession())!;
      final second = await complete(2);
      await db.applyInteractionSessionUpdate(action: change, sourceMessageId: 'u2',
          turnSource: second.source, title: '海边展厅', premise: '周日临时改期',
          continuityNote: '新场景备注');
      // Replayed post-turn work for one instruction cannot become a new basis.
      for (var i = 0; i < 18; i++) {
        await db.applyInteractionSessionUpdate(action: 'update', sourceMessageId: 'u2',
            turnSource: second.source, boundaries: ['新约定$i']);
      }
      expect((await db.activeInteractionSession())!.sourceMessageId, 'u2');
      expect(await prompt(), contains('周日临时改期'));
      final snapshot = jsonDecode(jsonEncode(await db.exportAll())) as Map<String, dynamic>;
      await db.importAll(snapshot);
      expect(await db.restartLatestCompletedReply('a2'), isNotNull);
      expect(await prompt(), contains('周日临时改期'));
      expect(await db.cancelGenerationJobByUser(second.job), isTrue);
      final restored = (await db.activeInteractionSession())!;
      expect(restored.id, first.id);
      expect(restored.sourceMessageId, 'u1');
      final actual = await prompt();
      for (final phrase in ['周六见', '只看展', '旧场景备注', '看展安排']) {
        expect(actual, contains(phrase));
      }
      for (final phrase in ['海边展厅', '周日临时改期', '新场景备注', '新约定']) {
        expect(actual, isNot(contains(phrase)));
      }
    });
  }

  for (final action in ['open', 'update']) {
    test('R11 deleting an earlier image $action retains the newer title and rebases Stop', () async {
      if (action == 'update') await firstScene();
      final second = await complete(2, picture: true);
      await db.applyInteractionSessionUpdate(action: action, sourceMessageId: 'u2',
          turnSource: second.source, premise: '旧图片限定说明');
      final third = await complete(3);
      await db.applyInteractionSessionUpdate(action: 'update', sourceMessageId: 'u3',
          turnSource: third.source, title: '新标题');
      expect(await prompt(), contains('旧图片限定说明'));
      expect(await db.deleteAttachmentMessage('u2'), hasLength(1));
      expect(await db.messageById('u2'), isNull);
      expect(await prompt(), contains('新标题'));
      expect(await prompt(), isNot(contains('旧图片限定说明')));
      if (action == 'update') expect(await prompt(), contains('周六见'));
      expect(await db.restartLatestCompletedReply('a3'), isNotNull);
      expect(await db.cancelGenerationJobByUser(third.job), isTrue);
      expect(await prompt(), isNot(contains('旧图片限定说明')));
      expect(await prompt(), isNot(contains('新标题')));
      if (action == 'update') {
        expect((await db.activeInteractionSession())!.sourceMessageId, 'u1');
        expect(await prompt(), contains('周六见'));
      } else {
        expect(await db.activeInteractionSession(), isNull);
      }
    });
  }

  for (final end in ['explicit', 'reset']) {
    test('R11 scene $end remains final when the latest turn is withdrawn', () async {
      await firstScene();
      final second = await complete(2);
      await db.applyInteractionSessionUpdate(action: 'update', sourceMessageId: 'u2',
          turnSource: second.source, premise: '周日临时改期');
      if (end == 'explicit') {
        await db.applyInteractionSessionUpdate(action: 'end', sourceMessageId: 'u2',
            turnSource: second.source);
      } else {
        await db.beginFreshConversationContext();
      }
      expect(await db.activeInteractionSession(), isNull);
      expect(await db.restartLatestCompletedReply('a2'), isNotNull);
      expect(await db.cancelGenerationJobByUser(second.job), isTrue);
      expect(await db.activeInteractionSession(), isNull);
      expect(await prompt(), isNot(contains('周六见')));
    });
  }

  test('R11 a pre-change opener without undo data is removed without touching manual cards', () async {
    final turn = await complete(1);
    await db.applyInteractionSessionUpdate(action: 'open', sourceMessageId: 'u1', title: '旧版临时互动');
    await sql.delete('settings', where: 'key=?', whereArgs: ['recent_interaction_changes_v1']);
    await sql.insert('interaction_sessions', {
      'id': 'manual', 'kind': 'roleplay', 'title': '手动卡片', 'status': 'active',
      'source_reference_document_id': 'book', 'started_at': 1, 'updated_at': 1,
    });
    expect(await db.restartLatestCompletedReply('a1'), isNotNull);
    expect(await db.cancelGenerationJobByUser(turn.job), isTrue);
    expect((await db.activeInteractionSession())!.id, 'manual');
    expect(await prompt(), isNot(contains('旧版临时互动')));
  });
}
