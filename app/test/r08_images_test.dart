import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/ai/qwen_vision_client.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/illustration/illustration_client.dart';
import 'package:ai_companion_localfirst/core/illustration/illustration_job.dart';
import 'package:ai_companion_localfirst/core/illustration/illustration_prompt.dart';
import 'package:ai_companion_localfirst/core/illustration/illustration_worker.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/companion_album.dart';
import 'package:ai_companion_localfirst/core/models/message_attachment.dart';
import 'package:ai_companion_localfirst/core/storage/message_attachment_storage.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/features/chat/chat_controller.dart';
import 'package:archive/archive.dart';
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
    directory = await Directory.systemTemp.createTemp('r08-images-');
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

  test('explicit per-image choices use original positions', () {
    for (final caption in ['只存第二张', '只保存第 2 张图片', '别存第一张，收藏第二张']) {
      expect(ChatImageAlbumChoice.forCaption(caption, number: 1, total: 2),
          ChatImageAlbumChoice.skip);
      expect(ChatImageAlbumChoice.forCaption(caption, number: 2, total: 2),
          ChatImageAlbumChoice.save);
    }
    expect(ChatImageAlbumChoice.forCaption('只挑最喜欢的一张收藏', total: 2),
        ChatImageAlbumChoice.skip);
    for (final caption in ['只发不存', '画一张图，不要存到相册', '你保存过这张图片吗？', '图片仅供阅读']) {
      expect(ChatImageAlbumChoice.forCaption(caption), ChatImageAlbumChoice.skip);
    }
    expect(ChatImageAlbumChoice.forCaption('帮我保存这张图片'),
        ChatImageAlbumChoice.save);
    expect(ChatImageAlbumChoice.forCaption('这是我以前的图片'),
        ChatImageAlbumChoice.preference);
  });

  // Leave the last sibling failed so the real retry path doesn't start a
  // text generation. Even identical bytes have distinct attachment owners.
  for (final fixture in [
    ('不要保存这张图片', true, false),
    ('别存', true, false),
    ('你保存过吗', true, false),
    ('帮我存', false, true),
    ('', true, true),
    ('', false, false),
    ('只保存第二张图片', true, false),
  ]) {
    final (caption, preference, saveFirst) = fixture;
    test('upload retry "$caption", vision preference $preference', () async {
      final storage = MessageAttachmentStorage(db: db);
      final retrySecond = caption == '只保存第二张图片';
      final images = <MessageAttachment>[];
      for (var i = 0; i < (retrySecond ? 3 : 2); i++) {
        final draft = await storage.prepareImageBytes(
          bytes: _png, source: 'gallery', mimeType: 'image/png',
        );
        final item = await storage.commitDraft(draft, messageId: 'user');
        images.add(item.copyWith(visionStatus: 'failed'));
      }
      await db.insertMessageWithAttachments(
        ChatMessage(id: 'user', role: 'user', content: caption, createdAt: DateTime.now()),
        images,
      );
      final original = (await db.messageById('user'))!;
      final requests = <String>[];
      final controller = ChatController(
        db: db,
        visionClient: QwenVisionClient(client: MockClient((request) async {
          requests.add(utf8.decode(request.bodyBytes));
          return http.Response(jsonEncode({
            'model': 'qwen3-vl-plus',
            'choices': [
              {
                'message': {
                  'content': jsonEncode({
                    'summary': '蓝发鲸鱼少女插画。',
                    'album': {
                      'save': preference && requests.length == 1,
                      'category': 'self_image',
                      'tags': ['self_image', 'anime'],
                      'reason': '身份一致。',
                      'adult_content': false,
                      'confidence': 0.91,
                    },
                  }),
                },
              },
            ],
          }), 200, headers: {'content-type': 'application/json'});
        })),
      );
      try {
        await controller.retryImageVision(original);
        final after = await db.messageAttachmentsFor('user');
        expect(after, hasLength(images.length));
        expect(after.first.visionCompleted, isTrue, reason: controller.error);
        expect(after[1].visionFailed, isTrue);
        final saved = await db.companionAlbumItems();
        expect(saved, hasLength(saveFirst ? 1 : 0));
        if (saveFirst) expect(saved.single.sourceId, after.first.id);
        final blob = (await db.allMediaBlobs()).single;
        expect(blob.messageRefCount, images.length);
        expect(blob.albumRefCount, saveFirst ? 1 : 0);
        if (retrySecond) {
          await controller.retryImageVision(original);
          final again = await db.messageAttachmentsFor('user');
          expect(again[1].visionCompleted, isTrue, reason: controller.error);
          expect(again.last.visionFailed, isTrue);
          expect(requests.first, contains('第 1/3 张图片'));
          expect(requests.last, contains('第 2/3 张图片'));
          expect((await db.companionAlbumItems()).single.sourceId, after[1].id);
          expect((await db.allMediaBlobs()).single.albumRefCount, 1);
        }
      } finally {
        controller.dispose();
      }
    });
  }

  for (final save in [false, true]) {
    test('generated chat attachment survives album choice $save', () async {
      await SecureConfig.instance.writeIllustration(const IllustrationConnection(
        baseUrl: 'https://illustration.invalid',
        apiKey: 'fixture',
        model: 'fixture',
        enabled: true,
        diary: true,
      ));
      final now = DateTime.now();
      final turn = await db.createGenerationTurn(
        user: ChatMessage(
          id: 'user', role: 'user', createdAt: now,
          content: save ? '画一张雨天窗边的插画' : '画一张雨天窗边的插画，只发给我，不要存到相册',
        ),
        assistantMessageId: 'reply',
        model: 'deepseek-flash',
        reasoningEffort: 'high',
      );
      final claimed = (await db.claimGenerationJob(turn.id))!;
      const job = IllustrationJob(
        source: IllustrationSource.chat, ownerId: 'reply',
        intent: '画一张雨天窗边的插画',
        plan: IllustrationPlan(
          style: 'cute', scene: 'at a rainy window, holding a cup',
          outfit: 'yellow raincoat', camera: 'medium shot, from above',
          description: '雨天窗边的插画',
        ),
      );
      expect(await db.completeGenerationJobIfCurrent(
        jobId: claimed.id, runToken: claimed.runToken,
        assistant: ChatMessage(
          id: 'reply', role: 'assistant', content: '我来画', createdAt: now,
        ),
        illustration: job,
      ), isTrue);
      final queued = IllustrationJob.decode(await db.getSetting(job.key))!;
      expect(queued['save_to_album'], save);
      final archive = Archive()..addFile(ArchiveFile('picture.png', _png.length, _png));
      final worker = IllustrationWorker(
        db,
        client: IllustrationClient(
          clientFactory: () => MockClient((_) async =>
              http.Response.bytes(ZipEncoder().encode(archive), 200)),
        ),
      );
      await worker.drainOne();
      final attachment = (await db.messageAttachmentsFor('reply')).single;
      expect(attachment.visionStatus, 'generated');
      final blob = (await db.allMediaBlobs()).single;
      expect(attachment.blobId, blob.id);
      expect(blob.messageRefCount, 1);
      expect(blob.albumRefCount, save ? 1 : 0);
      expect(await db.companionAlbumItems(), hasLength(save ? 1 : 0));
    });
  }
}
