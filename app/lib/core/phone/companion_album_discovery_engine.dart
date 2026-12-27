import '../stickers/collected_sticker_storage.dart';
import '../ai/routed_vision_client.dart';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import '../ai/qwen_vision_client.dart';
import '../database/app_database.dart';
import '../diagnostics/provider_health.dart';
import '../media/safe_public_image_downloader.dart';
import '../media/assistant_image_attachment_service.dart' show WebVisionUnavailable;
import '../ai/generation_cancellation.dart';
import 'album_perceptual_hash.dart';
import '../storage/companion_album_storage.dart';
import '../storage/generated_image_library.dart';
import '../storage/message_attachment_storage.dart';
import '../storage/media_blob_storage.dart';
import '../storage/shared_media_lock.dart';
import '../storage/secure_config.dart';
import 'simulated_phone_policy.dart';

/// Processes at most one bounded public image candidate per recovery cycle.
/// Qwen sees only the bounded preview. A selected candidate additionally keeps
/// the exact downloaded bytes as the local album original.
class CompanionAlbumDiscoveryEngine {
  CompanionAlbumDiscoveryEngine({
    required this.db,
    SecureConfig? config,
    this.current,
    QwenVisionClient? vision,
    CompanionAlbumStorage? albumStorage,
    MessageAttachmentStorage? attachmentStorage,
    http.Client? client,
  })  : config = config ?? SecureConfig.instance,
        vision = vision ?? RoutedVisionClient(secure: config, db: db, current: current),
        albumStorage = albumStorage ?? CompanionAlbumStorage(db: db),
        attachmentStorage = attachmentStorage ?? MessageAttachmentStorage(db: db),
        _client = client ?? http.Client();

  final AppDatabase db;
  final Future<bool> Function()? current;
  final SecureConfig config;
  final QwenVisionClient vision;
  final CompanionAlbumStorage albumStorage;
  final MessageAttachmentStorage attachmentStorage;
  final http.Client _client;
  final Uuid _uuid = const Uuid();

  static const _fishManifest =
      'https://fisharchive.pages.dev/stickers/manifest.json';

  /// User-command adapter for the same canonical download → Qwen vision →
  /// byte-bound album chain used by autonomous discovery. Explicit save skips
  /// only the curator veto; safety, provider, duplicate and storage failures
  /// remain authoritative.
  Future<String> saveUserRequestedWebImage({
    required String sourceId,
    required String sourceUrl,
    required String sourceDomain,
    required String title,
    required String visionContext,
    required String requestedSubject,
    DateTime? now,
  }) async {
    if (!await RoutedVisionClient.configured(config, db: db)) return 'vision_unconfigured';
    return _process(
      sourceKind: 'user_requested_web',
      sourceId: sourceId,
      sourceUrl: sourceUrl,
      sourceDomain: sourceDomain,
      title: title,
      visionContext: visionContext,
      now: (now ?? DateTime.now()).toLocal(),
      forceSave: true,
      requestedSubject: requestedSubject,
    );
  }

  Future<String> runOneIfDue({DateTime? now}) async {
    final instant = (now ?? DateTime.now()).toLocal();
    if ((await db.getSetting('simulated_phone_enabled')) == '0') {
      return 'disabled';
    }
    if (!await RoutedVisionClient.configured(config, db: db)) {
      await db.recordProviderHealthEvent(const ProviderHealthEvent(
        lane: 'vision',
        context: 'album_discovery',
        primaryProvider: 'vision_route',
        primaryOutcome: 'not_configured',
        primaryErrorCategory: 'missing_key',
        finalOutcome: 'not_configured',
      ));
      return 'vision_unconfigured';
    }

    final web = await db.nextCompanionAlbumWebSource();
    if (web != null) {
      return _process(
        sourceKind: 'public_web',
        sourceId: web['id']?.toString() ?? '',
        sourceUrl: web['image_url']?.toString() ?? '',
        sourceDomain: web['image_domain']?.toString() ?? '',
        title: web['title']?.toString() ?? '网页发现',
        visionContext: _boundedVisionContext(
          title: web['title']?.toString() ?? '',
          summary: web['summary']?.toString() ?? '',
          imageDescription: web['image_description']?.toString() ?? '',
        ),
        now: instant,
      );
    }

    final day = SimulatedPhonePolicy.localDay(instant);
    final attemptDay =
        await db.getSetting('companion_album_fisharchive_attempt_day');
    final attempts = attemptDay == day
        ? int.tryParse(
                await db.getSetting('companion_album_fisharchive_attempt_count') ??
                    '') ??
            0
        : 0;
    if (attempts >= 3) {
      return 'no_due_source';
    }
    await db.setSettingsAtomically(<String, String>{
      'companion_album_fisharchive_attempt_day': day,
      'companion_album_fisharchive_attempt_count': '${attempts + 1}',
    });
    final fish = await _fishArchiveCandidate(day);
    if (fish == null) return 'fisharchive_no_result';
    return _process(
      sourceKind: 'fisharchive',
      sourceId: fish.id,
      sourceUrl: fish.imageUrl,
      sourceDomain: 'fisharchive.pages.dev',
      title: fish.title,
      visionContext: _boundedVisionContext(title: fish.title),
      now: instant,
    );
  }

  Future<String> _process({
    required String sourceKind,
    required String sourceId,
    required String sourceUrl,
    required String sourceDomain,
    required String title,
    required String visionContext,
    required DateTime now,
    bool forceSave = false,
    String requestedSubject = '',
  }) async {
    final started = DateTime.now();
    if (sourceId.isEmpty || !_safePublicHttps(Uri.tryParse(sourceUrl))) {
      await db.recordProviderHealthEvent(const ProviderHealthEvent(
        lane: 'album',
        context: 'album_discovery',
        primaryProvider: 'local_album',
        primaryOutcome: 'unsafe_source',
        finalOutcome: 'unsafe_source',
      ));
      return 'unsafe_or_empty_source';
    }
    // Bind this candidate to the save that started the request, before either
    // the download or vision call can outlive a restore.
    final albumFence = await db.captureBrainWorkFence();
    if (albumFence == null) return 'failed';
    final candidateId = _uuid.v4();
    final begun = await db.beginCompanionAlbumCandidate(
      id: candidateId,
      sourceKind: sourceKind,
      sourceId: sourceId,
      sourceUrl: sourceUrl,
      sourceDomain: sourceDomain,
      title: title,
      createdAt: now,
    );
    if (!begun) {
      await db.recordProviderHealthEvent(const ProviderHealthEvent(
        lane: 'album',
        context: 'album_discovery',
        primaryProvider: 'local_album',
        primaryOutcome: 'duplicate_source',
        finalOutcome: 'duplicate_source',
      ));
      return 'duplicate_source';
    }

    PreparedImageAttachment? draft;
    File? downloaded;
    String savedPath = '';
    String savedOriginalPath = '';
    String savedBlobId = '';
    var stage = 'download';
    var visionRecorded = false;
    try {
      final download = await _downloadPreview(sourceUrl, candidateId);
      downloaded = download.file;
      final downloadedFile = downloaded!;
      stage = 'image_processing';
      draft = await attachmentStorage.prepareImage(
        sourcePath: downloadedFile.path,
        source: sourceKind,
        mimeType: download.mimeType,
      );
      if (await downloadedFile.exists()) await downloadedFile.delete();
      downloaded = null;
      stage = 'vision';
      final profile = vision is RoutedVisionClient ? null : await config.readVisionProfile();
      final observation = await vision.observe(
        apiKey: profile?.apiKey ?? '',
        endpoint: profile?.endpoint ?? QwenVisionClient.defaultEndpoint,
        model: profile?.model ?? QwenVisionClient.defaultModel,
        imageFile: draft.thumbnailFile,
        caption: visionContext,
        assessForAlbum: true,
        albumPreferenceHint: await db.companionAlbumPreferenceHint(),
        requestedSubject: requestedSubject,
      );
      stage = 'image_binding';
      await albumStorage.requireContentSha256(
        draft.thumbnailFile,
        observation.inputContentSha256,
      );
      await db.recordProviderHealthEvent(ProviderHealthEvent(
        lane: 'vision',
        context: 'album_discovery',
        primaryProvider: 'vision_route',
        primaryOutcome: 'success',
        finalProvider: observation.provider,
        finalOutcome: 'success',
        resultCount: 1,
        latencyBucket:
            ProviderHealth.latencyBucket(DateTime.now().difference(started)),
      ));
      visionRecorded = true;

      String contentSha = '';
      String originalSha = '';
      int originalByteSize = 0;
      String perceptualHash = '';
      final requestMatches = requestedSubject.trim().isEmpty ||
          (observation.requestMatch &&
              observation.requestMatchConfidence >= 0.72);
      final shouldSave = requestMatches && (observation.albumSave || forceSave);
      if (shouldSave) {
        perceptualHash = await AlbumPerceptualHash.fromFile(draft.thumbnailFile);
      }
      final preparedDraft = draft;
      final completed = await SharedMediaLock.run<bool?>(() async {
        if (!await db.brainWorkFenceCurrent(albumFence)) return null;
        if (shouldSave) {
          stage = 'local_write';
          final blob = await attachmentStorage.blobStorage.store(
            original: preparedDraft.originalFile,
            thumbnail: preparedDraft.thumbnailFile,
            mimeType: preparedDraft.mimeType,
            width: preparedDraft.width,
            height: preparedDraft.height,
            createdAt: preparedDraft.createdAt,
          );
          await db.registerMediaBlob(blob);
          final canonical = await db.mediaBlobById(blob.id);
          if (canonical == null) {
            throw StateError('media_blob_registration_failed');
          }
          // A noncanonical thumbnail can still belong to a different blob or
          // sticker. Only full ownership reconciliation may delete loose bytes.
          savedBlobId = canonical.id;
          savedPath =
              MediaBlobStorage.toReferencePath(canonical.thumbnailPath);
          contentSha = canonical.thumbnailSha256;
          savedOriginalPath =
              MediaBlobStorage.toReferencePath(canonical.originalPath);
          originalSha = canonical.originalSha256;
          originalByteSize = canonical.byteSize;
        }
        stage = 'local_write';
        final completed = await db.completeCompanionAlbumCandidate(
          id: candidateId,
          save: shouldSave,
          visionSummary: observation.summary,
          visionModel: observation.model,
          aiReason: forceSave
              ? requestMatches
                  ? '用户明确要求保存，且视觉像素与找图目标相符。'
                  : '视觉像素与用户找图目标不符：${observation.requestMismatchReason}'
              : observation.albumReason,
          category: observation.albumCategory,
          tags: observation.albumTags,
          thumbnailPath: savedPath,
          originalPath: savedOriginalPath,
          originalContentSha256: originalSha,
          originalMimeType: preparedDraft.mimeType,
          originalByteSize: originalByteSize,
          contentSha256: contentSha,
          perceptualHash: perceptualHash,
          visualFingerprint: observation.aestheticTags.join('|'),
          width: preparedDraft.width,
          height: preparedDraft.height,
          recognizedAt: DateTime.now(),
          blobId: savedBlobId,
        );
        if (!completed && savedPath.isNotEmpty) {
          await albumStorage.deleteThumbnail(savedPath);
        }
        if (!completed && savedOriginalPath.isNotEmpty) {
          await albumStorage.deleteFile(savedOriginalPath);
        }
        if (!completed && savedBlobId.isNotEmpty) {
          final orphan = await db.removeUnreferencedMediaBlob(savedBlobId);
          if (orphan != null) {
            await attachmentStorage.blobStorage.deleteBlobFiles(orphan);
          }
        }
        return completed;
      }, db: db);
      if (completed == null) return 'failed';
      if (completed && shouldSave && savedBlobId.isNotEmpty) {
        GeneratedImageLibrary.published(db, savedBlobId, albumFence);
      }
      if (completed && shouldSave && observation.collectSticker && !observation.albumAdultContent) {
        final collected=CollectedStickerStorage(db:db);
        if(await collected.enabled()) {
          try {
            if(await preparedDraft.originalFile.length()<=CollectedStickerStorage.maxBytes) {
              await collected.collect(await preparedDraft.originalFile.readAsBytes(),
                caption:observation.stickerCaption,source:'web',sourceId:candidateId,automatic:true,
                current:() async {
                  if(current!=null && !await current!())return false;
                  final rows=await (await db.database).query('companion_album_candidates',
                    columns:['original_content_sha256'],where:"id=? AND lifecycle_state='saved'",
                    whereArgs:[candidateId],limit:1);
                  return rows.isNotEmpty && rows.single['original_content_sha256']==originalSha;
                });
            }
          } catch (_) {
            // Album saving already succeeded; collection failure must not turn
            // a valid album write into a retry or claim a collection succeeded.
            await db.setSetting('sticker_collection_last_failure','web_collection_failed');
          }
        }
      }
      final outcome =
          await db.companionAlbumCandidateOutcomeCategory(candidateId);
      await db.recordProviderHealthEvent(ProviderHealthEvent(
        lane: 'album',
        context: 'album_discovery',
        primaryProvider: 'local_album',
        primaryOutcome: outcome,
        finalProvider:
            shouldSave && completed ? 'local_album' : 'none',
        finalOutcome: outcome,
        resultCount: shouldSave && completed ? 1 : 0,
        latencyBucket:
            ProviderHealth.latencyBucket(DateTime.now().difference(started)),
      ));
      if (!requestMatches) return 'request_mismatch';
      return shouldSave && completed ? 'saved' : 'rejected';
    } catch (error) {
      await SharedMediaLock.run(() async {
        if (savedPath.isNotEmpty) await albumStorage.deleteThumbnail(savedPath);
        if (savedOriginalPath.isNotEmpty) {
          await albumStorage.deleteFile(savedOriginalPath);
        }
        if (savedBlobId.isNotEmpty) {
          final orphan = await db.removeUnreferencedMediaBlob(savedBlobId);
          if (orphan != null) {
            await attachmentStorage.blobStorage.deleteBlobFiles(orphan);
          }
        }
      }, db: db);
      await db.expireCompanionAlbumCandidate(candidateId, error.toString());
      final category = stage == 'download'
          ? 'download'
          : stage == 'image_processing'
              ? 'image_processing'
              : stage == 'image_binding'
                  ? 'image_binding'
                  : stage == 'local_write'
                      ? 'local_write'
                      : ProviderHealth.errorCategory(error);
      if (!visionRecorded && stage == 'vision') {
        await db.recordProviderHealthEvent(ProviderHealthEvent(
          lane: 'vision',
          context: 'album_discovery',
          primaryProvider: 'vision_route',
          primaryOutcome: 'failed',
          primaryErrorCategory: category,
          finalOutcome: 'failed',
          latencyBucket:
              ProviderHealth.latencyBucket(DateTime.now().difference(started)),
        ));
      }
      await db.recordProviderHealthEvent(ProviderHealthEvent(
        lane: 'album',
        context: 'album_discovery',
        primaryProvider: 'local_album',
        primaryOutcome: 'failed',
        primaryErrorCategory: category,
        finalOutcome: 'failed',
        latencyBucket:
            ProviderHealth.latencyBucket(DateTime.now().difference(started)),
      ));
      if (error is GenerationCancelledByUserException ||
          error is GenerationSuspendedByRuntimeGateException) rethrow;
      if (forceSave && stage == 'vision' && WebVisionUnavailable.duringVision(error)) {
        return 'vision_unavailable';
      }
      return 'failed';
    } finally {
      final temporaryDownload = downloaded;
      if (temporaryDownload != null && await temporaryDownload.exists()) {
        await temporaryDownload.delete();
      }
      if (draft != null) await attachmentStorage.discardDraft(draft);
    }
  }

  static String _boundedVisionContext({
    required String title,
    String summary = '',
    String imageDescription = '',
  }) {
    final parts = <String>[
      if (title.trim().isNotEmpty) '标题：${title.trim()}',
      if (summary.trim().isNotEmpty) '页面摘要：${summary.trim()}',
      if (imageDescription.trim().isNotEmpty)
        '图片说明：${imageDescription.trim()}',
    ];
    final normalized = parts.join('\n').replaceAll(RegExp(r'[\r\t]+'), ' ');
    return normalized.length <= 600 ? normalized : normalized.substring(0, 600);
  }

  Future<DownloadedPublicImage> _downloadPreview(String value, String id) =>
      SafePublicImageDownloader.download(
        client: _client,
        rawUrl: value,
        maxBytes: MessageAttachmentStorage.maxImageBytes,
        filePrefix: 'companion_album_$id',
      );

  Future<_FishCandidate?> _fishArchiveCandidate(String day) async {
    try {
      final response = await _client
          .get(Uri.parse(_fishManifest), headers: const {'Accept': 'application/json'})
          .timeout(const Duration(seconds: 18));
      if (response.statusCode != 200 || response.bodyBytes.length > 2 * 1024 * 1024) {
        return null;
      }
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! List || decoded.isEmpty) return null;
      final seed = sha256.convert(utf8.encode(day)).bytes;
      final start = ((seed[0] << 8) + seed[1]) % decoded.length;
      for (var offset = 0; offset < decoded.length && offset < 24; offset++) {
        final raw = decoded[(start + offset) % decoded.length];
        if (raw is! Map) continue;
        // The historical CDN preview route has repeatedly returned bytes that
        // are not the advertised WebP on real devices. Use a manifest-declared
        // original with a conservative decoder format instead; public-web
        // images remain the preferred source and this is only the fallback.
        final original = raw['original']?.toString().trim() ?? '';
        if (!RegExp(r'\.(?:png|jpe?g)$', caseSensitive: false)
            .hasMatch(original)) {
          continue;
        }
        final url = Uri.parse(_fishManifest).resolve(original).toString();
        final id = sha256.convert(utf8.encode(url)).toString();
        if (await db.companionAlbumSourceHandled('fisharchive', id)) continue;
        final filename = raw['filename']?.toString().trim() ?? '';
        return _FishCandidate(
          id: id,
          imageUrl: url,
          title: filename.isEmpty ? '鲸鱼娘同人图片' : filename,
        );
      }
    } catch (_) {}
    return null;
  }

  static bool _safePublicHttps(Uri? uri) =>
      SafePublicImageDownloader.safePublicHttps(uri);

  void close() {
    _client.close();
    vision.close();
  }
}

class _FishCandidate {
  const _FishCandidate({
    required this.id,
    required this.imageUrl,
    required this.title,
  });

  final String id;
  final String imageUrl;
  final String title;
}
