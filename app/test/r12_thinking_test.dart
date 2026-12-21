import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/message_attachment.dart';
import 'package:ai_companion_localfirst/features/chat/chat_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late ChatController foreground;
  late ChatController overlay;
  final time = DateTime.now().subtract(const Duration(minutes: 1));
  ChatMessage user() => ChatMessage(
      id: 'u', role: 'user', content: '陪我看海', createdAt: time);

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    foreground = ChatController(db: db);
    overlay = ChatController(db: db, externalRecoveryOrchestrator: true);
  });
  tearDown(() async {
    overlay.dispose();
    foreground.dispose();
    await db.closeForTesting();
  });

  for (final enabled in [false, true]) {
    test('R12 stale overlay cannot override shared mode $enabled, even after reroll', () async {
      await foreground.setDeepThinking(!enabled);
      await overlay.refreshDeepThinking();
      await foreground.setDeepThinking(enabled);
      expect(overlay.deepThinking, !enabled);
      final accepted = await db.createGenerationTurn(
          user: user(), assistantMessageId: 'a', model: 'test',
          reasoningEffort: 'high', thinking: true, deepThinking: overlay.deepThinking);
      expect(accepted.deepThinking, enabled);
      final sql = await db.database;
      final message = (await sql.query('messages', where: 'id=?', whereArgs: ['u'])).single;
      expect(message['deep_thinking'], enabled ? 1 : 0);
      await overlay.refreshDeepThinking();
      expect(overlay.deepThinking, enabled);
      await foreground.setDeepThinking(!enabled);
      final run = (await db.claimGenerationJob(accepted.id))!;
      expect(run.deepThinking, enabled);
      expect(await db.completeGenerationJobIfCurrent(jobId: accepted.id,
          runToken: run.runToken, assistant: ChatMessage(
            id: 'a', role: 'assistant', content: '好呀',
            createdAt: time.add(const Duration(seconds: 1)))), isTrue);
      expect(await db.restartLatestCompletedReply('a'), isNotNull);
      expect((await db.generationJobById(accepted.id))!.deepThinking, enabled);
    });

    test('R12 delayed image recognition uses the mode at submission $enabled', () async {
      await foreground.setDeepThinking(enabled);
      final photo = MessageAttachment(id: 'p', messageId: 'u', kind: 'image',
          originalPath: 'test.png', thumbnailPath: 'thumb.png', mimeType: 'image/png',
          byteSize: 10, width: 1, height: 1, source: 'gallery', createdAt: time,
          visionStatus: MessageAttachment.visionAnalyzingStatus);
      await db.insertMessageWithAttachments(
          user().copyWith(attachments: [photo], expectsReply: false), [photo],
          deepThinking: !enabled);
      await foreground.setDeepThinking(!enabled);
      final accepted = await db.completeAttachmentVisionAndCreateGeneration(
          attachmentId: 'p', summary: '有海浪', visionModel: 'mock',
          assistantMessageId: 'a', model: 'test', reasoningEffort: 'high');
      expect(accepted!.deepThinking, enabled);
    });
  }

  test('R12 changes in order, resume refresh and missing switch default', () async {
    await foreground.refreshDeepThinking();
    expect(foreground.deepThinking, isFalse);
    await Future.wait([
      foreground.setDeepThinking(true),
      foreground.setDeepThinking(false),
      foreground.setDeepThinking(true),
    ]);
    await overlay.refreshDeepThinking();
    expect(overlay.deepThinking, isTrue);
    await overlay.setDeepThinking(false);
    await foreground.refreshDeepThinking();
    expect(foreground.deepThinking, isFalse);
    final job = await db.createGenerationTurn(user: user(),
        assistantMessageId: 'a', model: 'test', reasoningEffort: 'high');
    expect(job.deepThinking, isFalse);
  });
}
