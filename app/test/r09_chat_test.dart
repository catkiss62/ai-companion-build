import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_language_variant.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/message_attachment.dart';
import 'package:ai_companion_localfirst/features/chat/chat_controller.dart';
import 'package:ai_companion_localfirst/features/chat/chat_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test('R09 committed caption clears only its original edit', () {
    final input = ChatInputController()..text = '附言 A';
    addTearDown(input.dispose);
    final original = input.revision;
    const next = TextEditingValue(text: '正在写 B', selection: TextSelection.collapsed(offset: 4),
        composing: TextRange(start: 1, end: 3));
    input.value = next;
    input.clearSubmitted(original);
    expect(input.value, next);
    expect(input.reedit('旧消息'), isFalse);
    expect(input.value, next);
    input.text = '附言 A';
    input.clearSubmitted(original);
    expect(input.text, '附言 A');
    input.clearSubmitted(input.revision);
    expect(input.text, isEmpty);
    expect(input.reedit('旧消息'), isTrue);
    expect(input.selection.extentOffset, 3);
  });

  testWidgets('R09 cached rows, history, covered work and singing panels are not receipts', (tester) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    final viewport = GlobalKey();
    final rows = {for (var i = 0; i < 8; i++) 'id$i': GlobalKey()};
    await tester.pumpWidget(MaterialApp(home: Center(child: SizedBox(
      width: 320, height: 100,
      child: ListView(key: viewport, controller: scroll, padding: EdgeInsets.zero,
        children: [for (final key in rows.values) SizedBox(key: key, height: 80)]),
    ))));
    bool reading({bool visible = true, bool following = true, bool covered = false}) =>
        ChatReadWindow.atTail(scroll: scroll, visible: visible, following: following, covered: covered);
    expect(reading(), isFalse);
    expect(ChatReadWindow.visibleRows(viewport, rows), ['id0', 'id1']);
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(reading(), isTrue);
    expect(reading(visible: false), isFalse);
    expect(reading(covered: true), isFalse);
    expect(reading(following: false), isFalse);
    expect(ChatReadWindow.visibleRows(viewport, rows), ['id6', 'id7']);
  });

  group('R09 shared chat state', () {
    late AppDatabase db;
    late ChatController chat;
    final now = DateTime(2026, 12, 21);
    ChatMessage user(String id, int seconds) => ChatMessage(id: id, role: 'user',
        content: id, createdAt: now.add(Duration(seconds: seconds)));
    MessageAttachment picture(String id) => MessageAttachment(id: 'image-$id', messageId: id,
        kind: 'image', originalPath: '$id.png', thumbnailPath: 'thumb-$id.png', mimeType: 'image/png',
        byteSize: 10, width: 1, height: 1, source: 'gallery', createdAt: now, visionStatus: 'failed');

    setUp(() async {
      db = await AppDatabase.createForTesting(databaseFactoryFfi);
      chat = ChatController(db: db, externalRecoveryOrchestrator: true);
    });
    tearDown(() async {
      chat.dispose();
      await db.closeForTesting();
    });

    test('R09 shared language follows room changes without writing a stale value', () async {
      for (final key in ['ja', 'en', 'zh', 'ja']) {
        await db.setSetting('tts_language', key);
        expect((await chat.sharedSpeechLanguage()).key, key);
        expect(await db.getSetting('tts_language'), key);
      }
      await db.setSetting('tts_language', 'unknown');
      expect(await chat.sharedSpeechLanguage(), ChatLanguage.chinese);
      expect(await db.getSetting('tts_language'), 'unknown');
    });

    for (final status in ['awaiting_confirmation', 'failed', 'running']) {
      test('R09 $status protects prior turn before picking, insert, vision and task release', () async {
        await db.insertMessageWithAttachments(user('old', 0), [picture('old')]);
        await db.insertMessageWithAttachments(user('race', 1), [picture('race')]);
        expect(await db.markAttachmentVisionAnalyzing('image-race'), isTrue);
        final job = await db.createGenerationTurn(user: user('blocked', 2),
            assistantMessageId: 'answer', model: 'test', reasoningEffort: 'high');
        final sql = await db.database;
        await sql.update('generation_jobs', {'status': status, 'partial_content': '截断内容'},
            where: 'id = ?', whereArgs: [job.id]);
        expect(await chat.canStartTurn(), isFalse);
        if (status == 'awaiting_confirmation') expect(chat.incompleteReplyJobId, job.id);
        await expectLater(db.insertMessageWithAttachments(user('new', 3), [picture('new')]),
            throwsA(isA<ImageTurnBlocked>()));
        expect(await db.messageById('new'), isNull);
        if (status == 'failed') expect((await db.failedGenerationNeedingAttention())?.id, job.id);
        await chat.retryImageVision((await db.messageById('old'))!);
        await expectLater(db.markAttachmentVisionAnalyzing('image-old'), throwsA(isA<ImageTurnBlocked>()));
        expect((await db.messageAttachmentsFor('old')).single.visionAttempts, 0);
        Future<Object?> finish() => db.completeAttachmentVisionAndCreateGeneration(
            attachmentId: 'image-race', summary: '观察结果', visionModel: 'test',
            assistantMessageId: 'image-answer', model: 'test', reasoningEffort: 'high');
        await expectLater(finish(), throwsA(isA<ImageTurnBlocked>()));
        expect((await sql.query('generation_jobs')).length, 1);
        await sql.update('generation_jobs', {'status': 'completed'},
            where: 'id = ?', whereArgs: [job.id]);
        expect(await chat.canStartTurn(), isTrue);
        await db.insertMessageWithAttachments(user('new', 3), [picture('new')]);
        expect((await db.messageAttachmentsFor('new')).single.visionAttempts, 0);
        expect(await finish(), isNotNull);
      });
    }
  });
}
