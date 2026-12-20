import 'dart:io';

import '../database/app_database.dart';
import '../models/companion_album.dart';
import '../models/message_attachment.dart';
import '../models/media_blob.dart';
import 'companion_album_storage.dart';
import 'media_blob_storage.dart';
import 'shared_media_lock.dart';
import 'message_attachment_storage.dart';

class MediaOptimizationReport {
  const MediaOptimizationReport({
    required this.messageReferences,
    required this.albumReferences,
    required this.distinctBlobs,
    required this.currentBytes,
    required this.optimizedBytes,
    required this.reclaimableBytes,
    required this.missingFiles,
    required this.cleanupPending,
  });

  final int messageReferences;
  final int albumReferences;
  final int distinctBlobs;
  final int currentBytes;
  final int optimizedBytes;
  final int reclaimableBytes;
  final int missingFiles;
  final bool cleanupPending;

  bool get hasWork =>
      messageReferences + albumReferences > 0 || cleanupPending;
}

class MediaOptimizationResult {
  const MediaOptimizationResult({
    required this.before,
    required this.migratedMessageReferences,
    required this.migratedAlbumReferences,
    required this.deletedLegacyFiles,
  });

  final MediaOptimizationReport before;
  final int migratedMessageReferences;
  final int migratedAlbumReferences;
  final int deletedLegacyFiles;
}

/// Manual, idempotent migration from UUID copies to shared exact-SHA blobs.
///
/// The source backup is never touched. Only files referenced by the live DB are
/// considered, and no visual/perceptual similarity is used for merging.
class MediaStorageOptimizer {
  MediaStorageOptimizer({
    AppDatabase? db,
    MessageAttachmentStorage? attachmentStorage,
    CompanionAlbumStorage? albumStorage,
    MediaBlobStorage? blobStorage,
  })  : db = db ?? AppDatabase.instance,
        blobStorage = blobStorage ?? MediaBlobStorage(db: db),
        attachmentStorage = attachmentStorage ?? MessageAttachmentStorage(db: db),
        albumStorage = albumStorage ?? CompanionAlbumStorage(db: db);

  final AppDatabase db;
  final MessageAttachmentStorage attachmentStorage;
  final CompanionAlbumStorage albumStorage;
  final MediaBlobStorage blobStorage;

  Future<MediaOptimizationReport> scan() async => (await _buildPlan()).report;

  Future<MediaOptimizationResult> optimize() => SharedMediaLock.run(_optimize, db: db);

  Future<MediaOptimizationResult> _optimize() async {
    final plan = await _buildPlan();
    if (!plan.report.hasWork) {
      final deleted = await _pruneUnreferencedStorage();
      await _markCompleted();
      return MediaOptimizationResult(
        before: plan.report,
        migratedMessageReferences: 0,
        migratedAlbumReferences: 0,
        deletedLegacyFiles: deleted,
      );
    }
    // Keep the previous completion marker if older owners already disagree.
    // Export uses it to identify the narrowly repairable preview mismatch.
    await _verifySharedReferences();
    // An empty marker makes an interrupted run discoverable on the next scan,
    // even when every DB reference was already migrated before termination.
    await db.setSetting('media_storage_optimizer_last_completed_at', '');
    var migratedMessages = 0;
    var migratedAlbums = 0;
    for (final group in plan.groups.values) {
      final canonical = group.records.first;
      final blob = await blobStorage.store(
        original: canonical.original,
        thumbnail: canonical.thumbnail,
        mimeType: canonical.mimeType,
        width: canonical.width,
        height: canonical.height,
        createdAt: canonical.createdAt,
      );
      await _verifyRegisteredFiles(blob);
      final messageIds = group.records
          .where((record) => record.messageAttachment != null)
          .map((record) => record.messageAttachment!.id)
          .toSet();
      final albumIds = group.records
          .where((record) => record.albumItem != null)
          .map((record) => record.albumItem!.id)
          .toSet();
      final migrated = await db.migrateMediaBlobReferences(
        blob: blob,
        messageAttachmentIds: messageIds,
        albumItemIds: albumIds,
      );
      migratedMessages += migrated.messages;
      migratedAlbums += migrated.albums;
    }
    // Prune from the post-migration owner set. A skipped record can still
    // reference a legacy file that appeared in another record's plan.
    final deleted = await _pruneUnreferencedStorage();
    await _markCompleted();
    return MediaOptimizationResult(
      before: plan.report,
      migratedMessageReferences: migratedMessages,
      migratedAlbumReferences: migratedAlbums,
      deletedLegacyFiles: deleted,
    );
  }

  Future<void> _verifyRegisteredFiles(MediaBlob candidate) async {
    final stored = await db.mediaBlobById(candidate.id);
    if (stored == null || stored.originalSha256 != candidate.id) {
      throw StateError('共享图片登记异常，已保留旧文件。');
    }
    // store() already verified the new files, including any same-path hits.
    // Check alternate registered files before moving a single legacy owner.
    final verified = {
      candidate.originalPath: candidate.originalSha256,
      candidate.thumbnailPath: candidate.thumbnailSha256,
    };
    Future<void> verify(String path, String digest) async {
      if (verified[path] == digest) return;
      final file = await blobStorage.fileFor(path);
      if (!await file.exists() || await MediaBlobStorage.contentSha256(file) != digest) {
        throw StateError('已登记的共享图片缺失或校验失败，已保留旧文件。');
      }
    }
    await verify(stored.originalPath, stored.originalSha256);
    await verify(stored.thumbnailPath, stored.thumbnailSha256);
  }

  Future<void> _verifySharedReferences() async {
    // Never remove the only remaining preview of an inconsistent older owner.
    final sql = await db.database;
    for (final table in ['message_attachments', 'companion_album_candidates']) {
      final active = table == 'message_attachments' ? '' :
          "AND a.lifecycle_state IN ('saved','soft_deleted')";
      final invalid = await sql.rawQuery('''
        SELECT 1 FROM $table a LEFT JOIN media_blobs b ON b.id = a.blob_id
        WHERE a.blob_id != '' $active AND (
          b.id IS NULL OR a.original_path != 'media/' || b.original_path
          OR a.thumbnail_path != 'media/' || b.thumbnail_path)
        LIMIT 1
      ''');
      if (invalid.isNotEmpty) throw StateError('共享图片引用不一致，已停止删除文件。');
    }
  }

  Future<int> _pruneUnreferencedStorage() async {
    await _verifySharedReferences();
    await db.rebuildMediaBlobRefCounts();
    var deleted = 0;
    for (final orphan in await db.takeUnreferencedMediaBlobs()) {
      for (final relative in <String>{
        orphan.originalPath,
        orphan.thumbnailPath,
      }) {
        final file = await blobStorage.fileFor(relative);
        if (await file.exists()) deleted++;
      }
      await blobStorage.deleteBlobFiles(orphan);
    }
    deleted += await attachmentStorage.pruneUnreferencedFiles(db: db);
    deleted += await albumStorage.pruneUnreferencedFiles(db: db);
    final referenced = (await db.allMediaBlobs())
        .expand((blob) => <String>[blob.originalPath, blob.thumbnailPath]);
    deleted += await blobStorage.pruneUnreferencedFiles(referenced);
    return deleted;
  }

  Future<void> _markCompleted() async {
    await db.setSetting(
      'media_storage_optimizer_last_completed_at',
      DateTime.now().millisecondsSinceEpoch.toString(),
    );
  }

  Future<_OptimizationPlan> _buildPlan() async {
    final groups = <String, _MediaGroup>{};
    var currentBytes = 0;
    var missing = 0;
    var messageReferences = 0;
    var albumReferences = 0;

    for (final attachment in await db.allMessageAttachments()) {
      if (attachment.blobId.isNotEmpty ||
          MediaBlobStorage.isMediaReference(attachment.originalPath)) {
        continue;
      }
      try {
        final original = await attachmentStorage.fileFor(attachment.originalPath);
        final thumbnail = await attachmentStorage.fileFor(attachment.thumbnailPath);
        if (!await original.exists() || !await thumbnail.exists()) {
          missing++;
          continue;
        }
        final sha = await MediaBlobStorage.contentSha256(original);
        final record = _LegacyMediaRecord(
          original: original,
          thumbnail: thumbnail,
          mimeType: attachment.mimeType,
          width: attachment.width,
          height: attachment.height,
          createdAt: attachment.createdAt,
          messageAttachment: attachment,
        );
        groups.putIfAbsent(sha, () => _MediaGroup()).records.add(record);
        currentBytes += (await original.length()) + (await thumbnail.length());
        messageReferences++;
      } catch (_) {
        missing++;
      }
    }

    for (final item in await db.allCompanionAlbumItemsForMediaMigration()) {
      if (item.blobId.isNotEmpty ||
          item.originalPath.isEmpty ||
          MediaBlobStorage.isMediaReference(item.originalPath)) {
        continue;
      }
      try {
        final original = await albumStorage.fileFor(item.originalPath);
        final thumbnail = await albumStorage.fileFor(item.thumbnailPath);
        if (!await original.exists() || !await thumbnail.exists()) {
          missing++;
          continue;
        }
        final sha = await MediaBlobStorage.contentSha256(original);
        if (item.originalContentSha256.isNotEmpty &&
            item.originalContentSha256 != sha) {
          missing++;
          continue;
        }
        final record = _LegacyMediaRecord(
          original: original,
          thumbnail: thumbnail,
          mimeType: item.originalMimeType,
          width: item.width,
          height: item.height,
          createdAt: item.savedAt ?? item.createdAt,
          albumItem: item,
        );
        groups.putIfAbsent(sha, () => _MediaGroup()).records.add(record);
        currentBytes += (await original.length()) + (await thumbnail.length());
        albumReferences++;
      } catch (_) {
        missing++;
      }
    }

    var optimizedBytes = 0;
    for (final group in groups.values) {
      final canonical = group.records.first;
      optimizedBytes += (await canonical.original.length()) +
          (await canonical.thumbnail.length());
    }
    final completedMarker =
        await db.getSetting('media_storage_optimizer_last_completed_at');
    return _OptimizationPlan(
      groups: groups,
      report: MediaOptimizationReport(
        messageReferences: messageReferences,
        albumReferences: albumReferences,
        distinctBlobs: groups.length,
        currentBytes: currentBytes,
        optimizedBytes: optimizedBytes,
        reclaimableBytes:
            (currentBytes - optimizedBytes).clamp(0, currentBytes).toInt(),
        missingFiles: missing,
        cleanupPending: completedMarker == null || completedMarker.isEmpty,
      ),
    );
  }
}

class _OptimizationPlan {
  const _OptimizationPlan({required this.groups, required this.report});

  final Map<String, _MediaGroup> groups;
  final MediaOptimizationReport report;
}

class _MediaGroup {
  final List<_LegacyMediaRecord> records = <_LegacyMediaRecord>[];
}

class _LegacyMediaRecord {
  const _LegacyMediaRecord({
    required this.original,
    required this.thumbnail,
    required this.mimeType,
    required this.width,
    required this.height,
    required this.createdAt,
    this.messageAttachment,
    this.albumItem,
  });

  final File original;
  final File thumbnail;
  final String mimeType;
  final int width;
  final int height;
  final DateTime createdAt;
  final MessageAttachment? messageAttachment;
  final CompanionAlbumItem? albumItem;
}
