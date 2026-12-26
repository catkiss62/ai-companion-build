import 'dart:async';
import '../ai/first_channel_route.dart' show FirstChannelFailure;
import '../ai/routed_vision_client.dart';
import '../storage/pending_media_owner.dart';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../ai/qwen_vision_client.dart';
import '../database/app_database.dart';
import '../models/companion_album.dart';
import '../models/message_attachment.dart';
import '../models/public_web_candidate.dart';
import '../storage/companion_album_storage.dart';
import '../storage/message_attachment_storage.dart';
import '../storage/secure_config.dart';
import 'safe_public_image_downloader.dart';

/// Handle this only at the vision call site. The same HTTP status from
/// downloading a candidate must not suppress other independent image URLs.
class WebVisionUnavailable implements Exception {
  const WebVisionUnavailable();

  static bool duringVision(Object error) {
    if (error is QwenVisionException) {
      final code = error.statusCode;
      return code == 0 || code >= 500 ||
          const {401, 402, 403, 404, 408, 429}.contains(code);
    }
    if (error is FirstChannelFailure) {
      return error.invalidProfile || error.temporaryRestriction || error.quotaDenied;
    }
    return error is TimeoutException || error is SocketException ||
        error is HandshakeException || error is http.ClientException;
  }
}

class PreparedAssistantImage {
  const PreparedAssistantImage({
    required this.attachment,
    required this.summary,
    required this.sourceTitle,
  });

  final MessageAttachment attachment;
  final String summary;
  final String sourceTitle;
}

/// Produces real assistant image attachments without mutating the companion
/// album. Public candidates are verified from pixels; saved album images reuse
/// their durable local semantic index and never leave the device for vision.
class AssistantImageAttachmentService {
  AssistantImageAttachmentService({
    SecureConfig? config,
    AppDatabase? db,
    this.current,
    MessageAttachmentStorage? attachmentStorage,
    CompanionAlbumStorage? albumStorage,
    QwenVisionClient? vision,
    http.Client? client,
  })  : config = config ?? SecureConfig.instance,
        db = db ?? AppDatabase.instance,
        attachmentStorage =
            attachmentStorage ?? MessageAttachmentStorage(),
        albumStorage = albumStorage ?? CompanionAlbumStorage(),
        vision = vision ?? RoutedVisionClient(secure: config, db: db, current: current),
        _client = client ?? http.Client();

  final SecureConfig config;
  final AppDatabase db;
  final Future<bool> Function()? current;
  final MessageAttachmentStorage attachmentStorage;
  final CompanionAlbumStorage albumStorage;
  final QwenVisionClient vision;
  final http.Client _client;

  Future<PreparedAssistantImage?> prepareWebCandidate({
    required PublicWebCandidateDraft candidate,
    required String requestedSubject,
    required String messageId,
    PendingMediaOwner? pendingOwner,
  }) async {
    if (!await RoutedVisionClient.configured(config, db: db)) throw const VisionProviderNotConfigured();
    if (vision is RoutedVisionClient) (vision as RoutedVisionClient).sourceGuard = () async =>
      (current == null || await current!()) && (pendingOwner == null || await pendingOwner.matches(await db.database));
    File? downloaded;
    PreparedImageAttachment? draft;
    try {
      final download = await _download(candidate.imageUrl);
      downloaded = download.file;
      draft = await attachmentStorage.prepareImage(
        sourcePath: downloaded.path,
        source: 'assistant_web_image:${candidate.url}',
        mimeType: download.mimeType,
      );
      if (await downloaded.exists()) await downloaded.delete();
      downloaded = null;
      final profile = vision is RoutedVisionClient ? null : await config.readVisionProfile();
      late final QwenVisionObservation observation;
      try {
        observation = await vision.observe(
          apiKey: profile?.apiKey ?? '',
          endpoint: profile?.endpoint ?? QwenVisionClient.defaultEndpoint,
          model: profile?.model ?? QwenVisionClient.defaultModel,
          imageFile: draft.thumbnailFile,
          caption: '''
用户明确要求联网寻找并发送“${requestedSubject.trim()}”。只能依据图片像素判断。
网页标题：${_bounded(candidate.title, 200)}
网页摘要：${_bounded(candidate.summary, 400)}
'''.trim(),
          requestedSubject: requestedSubject,
        );
      } catch (error) {
        if (WebVisionUnavailable.duringVision(error)) throw const WebVisionUnavailable();
        rethrow;
      }
      if (!observation.requestMatch ||
          observation.requestMatchConfidence < 0.72) {
        await attachmentStorage.discardDraft(draft);
        draft = null;
        return null;
      }
      final committed = await attachmentStorage.commitDraft(
        draft,
        messageId: messageId,
        pendingOwner: pendingOwner,
      );
      draft = null;
      return PreparedAssistantImage(
        attachment: committed.copyWith(
          visionStatus: MessageAttachment.visionCompletedStatus,
          visionSummary: observation.summary,
          visionModel: observation.model,
          visionUpdatedAt: DateTime.now(),
        ),
        summary: observation.summary,
        sourceTitle: candidate.title,
      );
    } finally {
      if (draft != null) await attachmentStorage.discardDraft(draft);
      if (downloaded != null && await downloaded.exists()) {
        await downloaded.delete();
      }
    }
  }

  Future<PreparedAssistantImage> prepareAlbumItem({
    required CompanionAlbumItem item,
    required String messageId,
    PendingMediaOwner? pendingOwner,
  }) async {
    if (item.nsfw || item.lifecycle != CompanionAlbumItem.saved) {
      throw StateError('album_item_not_sendable');
    }
    final relative = item.hasOriginal ? item.originalPath : item.thumbnailPath;
    final file = await albumStorage.fileFor(relative);
    if (item.sourceKind == 'generated_illustration') {
      if (!item.hasOriginal || item.blobId.isEmpty) {
        throw const FileSystemException('生成插画的原图已不可用');
      }
      final reference = await attachmentStorage.referenceSharedImage(
        file, messageId: messageId, source: 'assistant_illustration:album',
        database: db, pendingOwner: pendingOwner,
      );
      return PreparedAssistantImage(
        attachment: reference.copyWith(
          visionStatus: 'generated',
          visionSummary: item.summary.replaceFirst('创作意图：', ''),
        ),
        summary: item.summary,
        sourceTitle: item.title,
      );
    }
    final mime = item.hasOriginal && item.originalMimeType.trim().isNotEmpty
        ? item.originalMimeType
        : _mimeFor(relative);
    final draft = await attachmentStorage.prepareImage(
      sourcePath: file.path,
      source: 'assistant_album_image:${item.id}',
      mimeType: mime,
    );
    try {
      final committed = await attachmentStorage.commitDraft(
        draft,
        messageId: messageId,
        pendingOwner: pendingOwner,
      );
      return PreparedAssistantImage(
        attachment: committed.copyWith(
          visionStatus: MessageAttachment.visionCompletedStatus,
          visionSummary: item.summary,
          visionModel:
              item.visionModel.trim().isEmpty ? 'album_index' : item.visionModel,
          visionUpdatedAt: DateTime.now(),
        ),
        summary: item.summary,
        sourceTitle: item.title,
      );
    } catch (_) {
      await attachmentStorage.discardDraft(draft);
      rethrow;
    }
  }

  Future<DownloadedPublicImage> _download(String rawUrl) =>
      SafePublicImageDownloader.download(
        client: _client,
        rawUrl: rawUrl,
        maxBytes: MessageAttachmentStorage.maxImageBytes,
        filePrefix: 'assistant_web',
      );

  static String _mimeFor(String path) => switch (p.extension(path).toLowerCase()) {
        '.gif' => 'image/gif',
        '.png' => 'image/png',
        '.webp' => 'image/webp',
        _ => 'image/jpeg',
      };

  static String _bounded(String value, int limit) =>
      value.length <= limit ? value : value.substring(0, limit);

  void close() {
    _client.close();
    vision.close();
  }
}

class VisionProviderNotConfigured implements Exception {
  const VisionProviderNotConfigured();
}
