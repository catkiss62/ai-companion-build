import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/ai/qwen_vision_client.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/brain_work_fence.dart';
import 'package:ai_companion_localfirst/core/database/conversation_source_store.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/message_attachment.dart';
import 'package:ai_companion_localfirst/core/storage/message_attachment_storage.dart';
import 'package:ai_companion_localfirst/features/chat/chat_controller.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getTemporaryPath() async => path;
}

final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAFklEQVR4nGP8//8/AwMDEwMDAwMDAwAkBgMB/DXemwAAAABJRU5ErkJggg==',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory directory;
  late PathProviderPlatform paths;
  late AppDatabase db;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('r15-chat-images-');
    paths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(directory.path);
    FlutterSecureStorage.setMockInitialValues({
      'deepseek_api_key': 'fixture',
      'qwen_vision_api_key': 'fixture',
    });
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    await db.setSetting('simulated_phone_enabled', '1');
  });
  tearDown(() async {
    await db.closeForTesting();
    PathProviderPlatform.instance = paths;
    await directory.delete(recursive: true);
  });

  final now = DateTime.now();
  ChatMessage user() => ChatMessage(id: 'user', role: 'user', content: '第二张呢？',
      createdAt: now, expectsReply: false);

  MessageAttachment picture(String id, int order) => MessageAttachment(
      id: id, messageId: 'user', kind: 'image', originalPath: '$id.png',
      thumbnailPath: '$id-small.png', mimeType: 'image/png', source: 'gallery',
      byteSize: 42, width: 2, height: 2, createdAt: now.add(Duration(milliseconds: order)));

  for (final tied in [false, true]) {
    test('recall keeps the same image numbers as the chat, timestamp tie = $tied', () async {
      await db.insertMessageWithAttachments(user(), [
        picture('z', 0).copyWith(visionStatus: 'completed', visionSummary: '红'),
        picture('a', tied ? 0 : 1).copyWith(visionStatus: 'completed', visionSummary: '蓝'),
      ]);
      final original = (await db.messageById('user'))!;
      final sql = await db.database;
      final recalled = (await ConversationSourceStore.captureMaterial(sql, 'user'))!;
      expect(original.attachments.map((a) => a.id), tied ? ['a', 'z'] : ['z', 'a']);
      expect(recalled.message.promptContent, original.promptContent);
      expect(recalled.message.promptContent.split('\n')[1], contains(tied ? '红' : '蓝'));
      expect(recalled.source.stamp.contentHash, ConversationSourceStore.messageHash(original));
      expect(await recalled.source.stamp.matches(sql), isTrue);
    });
  }

  test('targeted retry cannot fall through to a sibling, group releases once after contention', () async {
    final storage = MessageAttachmentStorage(db: db);
    final images = <MessageAttachment>[];
    for (var i = 0; i < 2; i++) {
      final draft = await storage.prepareImageBytes(
          bytes: _png, source: 'gallery', mimeType: 'image/png');
      images.add((await storage.commitDraft(draft, messageId: 'user')).copyWith(
          visionStatus: 'failed', createdAt: now.add(Duration(milliseconds: i))));
    }
    await db.insertMessageWithAttachments(user().copyWith(content: '只存第二张'), images);
    final original = (await db.messageById('user'))!;
    final requests = <String>[];
    final controller = ChatController(db: db,
      visionClient: QwenVisionClient(client: MockClient((request) async {
        requests.add(utf8.decode(request.bodyBytes));
        if (requests.length == 2) {
          expect(await db.tryAcquireLocalLease('chat_turn_lease'), isTrue);
        }
        return http.Response(jsonEncode({
          'model': 'qwen3-vl-plus',
          'choices': [
            {'message': {'content': jsonEncode({
              'summary': '蓝发鲸鱼少女插画。',
              'album': {'save': false, 'category': 'self_image',
                'tags': ['self_image', 'anime'], 'reason': '身份一致。',
                'adult_content': false, 'confidence': 0.91},
            })}},
          ],
        }), 200, headers: {'content-type': 'application/json'});
      })),
    );
    try {
      await controller.retryImageVision(original, attachmentId: 'not-mine');
      expect(requests, isEmpty);
      await controller.retryImageVision(original, attachmentId: images[1].id);
      expect(requests.single, contains('第 2/2 张图片'));
      final firstPass = await db.messageAttachmentsFor('user');
      expect(firstPass.first.visionAttempts, 0);
      expect(firstPass.last.visionCompleted, isTrue, reason: controller.error);
      expect((await db.companionAlbumItems()).single.sourceId, images[1].id);
      expect(await db.readyImageReplyId(), isNull);
      await controller.retryImageVision(original, attachmentId: images[1].id);
      expect(requests, hasLength(1));
      // Another text turn may still occupy the controller when the first
      // automatic wake fires. Observe the next backoff without making a
      // real text request or reaching into the controller's private state.
      final nextWake = Completer<void>();
      await runZoned(() async {
        await controller.retryImageVision(original, attachmentId: images.first.id);
        controller.sending = true;
        await nextWake.future.timeout(const Duration(seconds: 10));
        controller.sending = false;
      }, zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          if (duration == const Duration(seconds: 4) && !nextWake.isCompleted) {
            nextWake.complete();
          }
          return parent.createTimer(zone, duration, callback);
        },
      ));
      expect(requests.last, contains('第 1/2 张图片'));
      expect((await db.messageAttachmentsFor('user')).every(
          (a) => a.visionCompleted && a.visionAttempts == 1), isTrue, reason: controller.error);
      expect(await db.readyImageReplyId(), 'user');
      expect(await db.unfinishedVisionMessageId(), isNull);
      expect(await db.generationJobForUserMessage('user'), isNull);
    } finally {
      controller.dispose();
      await db.releaseLocalLease('chat_turn_lease');
    }
    expect(await db.tryAcquireLocalLease('chat_turn_lease'), isTrue);
    final released = await db.releaseReadyImageReply('user', model: 'test', reasoningEffort: 'high');
    expect(released?.userMessageId, 'user');
    expect(await db.releaseReadyImageReply('user', model: 'test', reasoningEffort: 'high'), isNull);
    expect(await db.readyImageReplyId(), isNull);
    expect(await (await db.database).query('generation_jobs'), hasLength(1));
    expect(requests, hasLength(2));
  });

  Future<void> observe({bool compete = false, bool edit = false}) async {
    await db.insertMessageWithAttachments(user(), [picture('image', 0)]);
    expect(await db.tryAcquireLocalLease('image_vision_lease'), isTrue);
    final fence = (await db.captureBrainWorkFence(leaseKey: 'image_vision_lease'))!;
    late final ConversationSourceStamp claim;
    expect(await db.markAttachmentVisionAnalyzing('image', fence: fence,
        expectedMessage: await db.messageById('user'), onClaim: (s) { claim = s; }), isTrue);
    if (compete) {
      await db.createGenerationTurn(user: ChatMessage(id:'other', role:'user',
          content:'下一件事', createdAt:now.add(const Duration(seconds: 1))),
          assistantMessageId:'answer', model:'test', reasoningEffort:'high');
    }
    if (edit) await (await db.database).update('message_attachments', {'blob_id': 'replacement'});
    await db.completeAttachmentVisionAndCreateGeneration(
        visionFence: fence, claimedSource: claim, queueReply: true,
        attachmentId: 'image', summary: '已经读完', visionModel: 'vision',
        assistantMessageId: 'image-answer', model: 'test', reasoningEffort: 'high');
    await db.releaseLocalLease('image_vision_lease');
  }

  test('a competing text job cannot roll back observation or consume its release', () async {
    await observe(compete: true);
    expect(await db.tryAcquireLocalLease('chat_turn_lease'), isTrue);
    await expectLater(db.releaseReadyImageReply('user', model: 'test', reasoningEffort: 'high'),
        throwsA(isA<ImageTurnBlocked>()));
    expect((await db.messageAttachmentsFor('user')).single.visionSummary, '已经读完');
    expect(await db.readyImageReplyId(), 'user');
    await (await db.database).update('generation_jobs', {'status': 'completed'});
    expect(await db.releaseReadyImageReply('user', model: 'test', reasoningEffort: 'high'), isNotNull);
  });

  test('replacing the image while observing invalidates its claim', () async {
    await expectLater(observe(edit: true), throwsA(isA<BrainWorkInvalidated>()));
    expect(await db.readyImageReplyId(), isNull);
  });

  for (final reason in ['deleted', 'restored', 'revised']) {
    test('a $reason image is never released from the old queue', () async {
      await observe();
      if (reason == 'deleted') {
        await db.deleteAttachmentMessage('user');
      } else if (reason == 'restored') {
        await db.setSetting('runtime_state_epoch_v1', 'restored');
      } else {
        await (await db.database).update('messages', {'content': '改过了'});
      }
      expect(await db.tryAcquireLocalLease('chat_turn_lease'), isTrue);
      expect(await db.releaseReadyImageReply('user', model:'test', reasoningEffort:'high'), isNull);
      expect(await db.readyImageReplyId(), isNull);
      expect(await db.generationJobForUserMessage('user'), isNull);
    });
  }
}
