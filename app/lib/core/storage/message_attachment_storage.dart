import 'pending_media_owner.dart';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../database/app_database.dart';
import '../models/message_attachment.dart';
import 'media_blob_storage.dart';
import 'shared_media_lock.dart';
import 'snapshot_directory_swap.dart';

class PreparedImageAttachment {
  const PreparedImageAttachment({
    required this.id,
    required this.originalFile,
    required this.thumbnailFile,
    required this.originalExtension,
    required this.mimeType,
    required this.byteSize,
    required this.width,
    required this.height,
    required this.source,
    required this.createdAt,
  });

  final String id;
  final File originalFile;
  final File thumbnailFile;
  final String originalExtension;
  final String mimeType;
  final int byteSize;
  final int width;
  final int height;
  final String source;
  final DateTime createdAt;
}

class MessageAttachmentStorage {
  MessageAttachmentStorage({Uuid? uuid, MediaBlobStorage? blobStorage, AppDatabase? db})
      : _uuid = uuid ?? const Uuid(),
        blobStorage = blobStorage ?? MediaBlobStorage(db: db);

  static const int maxImageBytes = 25 * 1024 * 1024;
  static const int thumbnailLongestEdge = 1000;
  static const String rootFolderName = 'chat_attachments';

  final Uuid _uuid;
  final MediaBlobStorage blobStorage;

  Future<Directory> get rootDirectory async {
    final support = await getApplicationSupportDirectory();
    return Directory(p.join(support.path, rootFolderName));
  }

  Future<PreparedImageAttachment> prepareImage({
    required String sourcePath,
    required String source,
    String? mimeType,
  }) async {
    final input = File(sourcePath);
    if (!await input.exists()) {
      throw const FileSystemException('没有找到所选图片');
    }
    final byteSize = await input.length();
    if (byteSize <= 0) throw const FormatException('图片文件为空');
    if (byteSize > maxImageBytes) {
      throw const FormatException('图片超过 25 MB，请先缩小后再发送');
    }

    final bytes = await input.readAsBytes();
    final decoded = await _decodeThumbnail(bytes);
    final id = _uuid.v4();
    final extension = _safeImageExtension(sourcePath, mimeType);
    final temp = await getTemporaryDirectory();
    final draftDirectory = Directory(
      p.join(temp.path, 'companion_attachment_drafts', id),
    );
    await draftDirectory.create(recursive: true);
    final original = File(p.join(draftDirectory.path, 'original$extension'));
    final thumbnail = File(p.join(draftDirectory.path, 'thumbnail.png'));
    try {
      await original.writeAsBytes(bytes, flush: true);
      await thumbnail.writeAsBytes(decoded.thumbnail, flush: true);
      return PreparedImageAttachment(
        id: id,
        originalFile: original,
        thumbnailFile: thumbnail,
        originalExtension: extension,
        mimeType: _normalizedMimeType(mimeType, extension),
        byteSize: byteSize,
        width: decoded.width,
        height: decoded.height,
        source: source,
        createdAt: DateTime.now(),
      );
    } catch (_) {
      if (await draftDirectory.exists()) {
        await draftDirectory.delete(recursive: true);
      }
      rethrow;
    }
  }

  Future<PreparedImageAttachment> prepareImageBytes({
    required Uint8List bytes,
    required String source,
    required String mimeType,
    bool previewFromOriginal = false,
  }) async {
    if (bytes.isEmpty) throw const FormatException('图片数据为空');
    if (bytes.length > maxImageBytes) {
      throw const FormatException('图片超过 25 MB，请先缩小后再发送');
    }
    final decoded = await _decodeThumbnail(bytes, encode: !previewFromOriginal);
    final id = _uuid.v4();
    final extension = _safeImageExtension('image', mimeType);
    final temp = await getTemporaryDirectory();
    final draftDirectory = Directory(
      p.join(temp.path, 'companion_attachment_drafts', id),
    );
    await draftDirectory.create(recursive: true);
    final original = File(p.join(draftDirectory.path, 'original$extension'));
    final thumbnail = previewFromOriginal ? original : File(p.join(draftDirectory.path, 'thumbnail.png'));
    try {
      await original.writeAsBytes(bytes, flush: true);
      if (!previewFromOriginal) await thumbnail.writeAsBytes(decoded.thumbnail, flush: true);
      return PreparedImageAttachment(
        id: id,
        originalFile: original,
        thumbnailFile: thumbnail,
        originalExtension: extension,
        mimeType: _normalizedMimeType(mimeType, extension),
        byteSize: bytes.length,
        width: decoded.width,
        height: decoded.height,
        source: source,
        createdAt: DateTime.now(),
      );
    } catch (_) {
      if (await draftDirectory.exists()) {
        await draftDirectory.delete(recursive: true);
      }
      rethrow;
    }
  }

  Future<MessageAttachment> referenceSharedImage(File original, {
    required String messageId, required String source, required AppDatabase database,
    MediaBlobStorage? sharedStorage, PendingMediaOwner? pendingOwner,
  }) => SharedMediaLock.run(() async {
    final hash = await MediaBlobStorage.contentSha256(original);
    var blob = await database.mediaBlobById(hash);
    final storage = sharedStorage ?? MediaBlobStorage(db: database);
    if (blob != null) {
      final stored = await storage.fileFor(blob.originalPath);
      final thumb = await storage.fileFor(blob.thumbnailPath);
      if (!await stored.exists() || await MediaBlobStorage.contentSha256(stored) != hash ||
          !await thumb.exists() || await MediaBlobStorage.contentSha256(thumb) != blob.thumbnailSha256) {
        throw const FileSystemException('共享表情文件不完整');
      }
    } else {
      final bytes = await original.readAsBytes();
      final decoded = await _decodeThumbnail(bytes);
      final extension = p.extension(original.path).toLowerCase();
      final mime = _normalizedMimeType(null, extension);
      blob = await storage.storeSharedImage(original: original,
        thumbnail: decoded.thumbnail, mimeType: mime, width: decoded.width,
        height: decoded.height, createdAt: DateTime.now());
      await database.registerMediaBlob(blob);
      blob = await database.mediaBlobById(blob.id);
      if (blob == null) throw StateError('media_blob_registration_failed');
    }
    final attachment = MessageAttachment(id: _uuid.v4(), messageId: messageId,
      kind: MessageAttachment.imageKind,
      originalPath: MediaBlobStorage.toReferencePath(blob.originalPath),
      thumbnailPath: MediaBlobStorage.toReferencePath(blob.thumbnailPath),
      mimeType: blob.mimeType, byteSize: blob.byteSize, width: blob.width,
      height: blob.height, source: source, createdAt: DateTime.now(), blobId: blob.id);
    if (pendingOwner != null) await database.reservePendingMedia(pendingOwner, attachment);
    return attachment;
  }, db: database);

  Future<MessageAttachment> commitDraft(
    PreparedImageAttachment draft, {
    required String messageId,
    PendingMediaOwner? pendingOwner,
    bool keepDraft = false,
  }) => SharedMediaLock.run(() => _commitDraft(draft, messageId: messageId,
      pendingOwner: pendingOwner, keepDraft: keepDraft), db: blobStorage.db);

  Future<MessageAttachment> _commitDraft(PreparedImageAttachment draft, {
    required String messageId,
    required bool keepDraft,
    PendingMediaOwner? pendingOwner,
  }) async {
    try {
      final blob = await blobStorage.store(
        original: draft.originalFile,
        thumbnail: draft.thumbnailFile,
        mimeType: draft.mimeType,
        width: draft.width,
        height: draft.height,
        createdAt: draft.createdAt,
      );
      await blobStorage.db.registerMediaBlob(blob);
      final canonical = await blobStorage.db.mediaBlobById(blob.id);
      if (canonical == null) throw StateError('media_blob_registration_failed');
      // A noncanonical thumbnail/extension may belong to another blob or
      // sticker. The full ownership reconciler, not this sender, reclaims it.
      final attachment = MessageAttachment(
        id: draft.id,
        messageId: messageId,
        kind: MessageAttachment.imageKind,
        originalPath: MediaBlobStorage.toReferencePath(canonical.originalPath),
        thumbnailPath: MediaBlobStorage.toReferencePath(canonical.thumbnailPath),
        mimeType: draft.mimeType,
        byteSize: draft.byteSize,
        width: draft.width,
        height: draft.height,
        source: draft.source,
        createdAt: draft.createdAt,
        blobId: canonical.id,
      );
      if (pendingOwner != null) await blobStorage.db.reservePendingMedia(pendingOwner, attachment);
      return attachment;
    } finally {
      if (!keepDraft) await discardDraft(draft);
    }
  }

  Future<void> discardDraft(PreparedImageAttachment draft) async {
    final directory = draft.originalFile.parent;
    if (await directory.exists()) await directory.delete(recursive: true);
  }

  Future<void> deleteAttachmentFiles(MessageAttachment attachment) =>
      SharedMediaLock.run(() async {
    final db = blobStorage.db;
    if (attachment.blobId.isNotEmpty) {
      final orphan = await db.removeUnreferencedMediaBlob(attachment.blobId);
      if (orphan != null) await blobStorage.deleteBlobFiles(orphan);
      // If the row is already absent, leave loose files for the full ownership
      // reconciler. A thumbnail may still be shared by another blob or sticker.
      return;
    }
    final referenced = <String>{
      for (final owner in await db.allMessageAttachments())
        ...[owner.originalPath, owner.thumbnailPath],
    };
    for (final relative in [attachment.originalPath, attachment.thumbnailPath]) {
      if (MediaBlobStorage.isMediaReference(relative) || referenced.contains(relative)) continue;
      final file = await fileFor(relative);
      if (await file.exists()) await file.delete();
    }
  }, db: blobStorage.db);

  Future<File> fileFor(String relativePath) async {
    if (MediaBlobStorage.isMediaReference(relativePath)) {
      return blobStorage.fileForReference(relativePath);
    }
    final safe = requireSafeRelativePath(relativePath);
    final root = await rootDirectory;
    return File(p.joinAll([root.path, ...safe.split('/')]));
  }

  Future<void> cleanOldDrafts({
    Duration maxAge = const Duration(hours: 24),
  }) async {
    final temp = await getTemporaryDirectory();
    final drafts = Directory(p.join(temp.path, 'companion_attachment_drafts'));
    if (!await drafts.exists()) return;
    final cutoff = DateTime.now().subtract(maxAge);
    await for (final entity in drafts.list(followLinks: false)) {
      if (entity is! Directory) continue;
      try {
        if ((await entity.stat()).modified.isBefore(cutoff)) {
          await entity.delete(recursive: true);
        }
      } catch (_) {}
    }
  }

  Future<void> installSnapshotAttachments(
    Directory extractedAttachments,
    Iterable<String> expectedPaths,
  ) async {
    final expected = expectedPaths.map(requireSafeRelativePath).toSet();
    final root = await rootDirectory;
    await root.create(recursive: true);
    for (final relative in expected) {
      final source = File(
        p.joinAll([extractedAttachments.path, ...relative.split('/')]),
      );
      final target = File(p.joinAll([root.path, ...relative.split('/')]));
      if (!await source.exists()) {
        if (await target.exists()) await target.delete();
        continue;
      }
      await target.parent.create(recursive: true);
      final temporary = File('${target.path}.importing');
      await source.copy(temporary.path);
      if (await target.exists()) await target.delete();
      await temporary.rename(target.path);
    }

    for (final folder in const ['originals', 'thumbnails']) {
      final directory = Directory(p.join(root.path, folder));
      if (!await directory.exists()) continue;
      await for (final entity in directory.list(followLinks: false)) {
        if (entity is! File) continue;
        final relative = p.posix.join(folder, p.basename(entity.path));
        if (!expected.contains(relative)) await entity.delete();
      }
    }
  }

  Future<PreparedDirectorySwap> prepareSnapshotInstall({
    required Directory extractedAttachments,
    required Iterable<String> expectedPaths,
    required String snapshotId,
  }) async {
    return PreparedDirectorySwap.prepare(
      sourceDirectory: extractedAttachments,
      targetDirectory: await rootDirectory,
      expectedPaths: expectedPaths,
      validatePath: requireSafeRelativePath,
      token: '${snapshotId}_${DateTime.now().microsecondsSinceEpoch}',
    );
  }

  // Query owners after taking the same lock as restore/optimization. A caller's
  // pre-lock snapshot can refer to a completely different restored database.
  Future<int> pruneUnreferencedFiles({required AppDatabase db}) => SharedMediaLock.run(() async {
    final root = await rootDirectory;
    final folders = <Directory>[];
    for (final folder in const ['originals', 'thumbnails']) {
      final directory = Directory(p.join(root.path, folder));
      if (await directory.exists()) folders.add(directory);
    }
    if (folders.isEmpty) return 0;
    // Only file ownership matters here. Never hydrate vision details for
    // every historic image just to reconcile the two legacy directories.
    final paths = await (await db.database).query('message_attachments',
        columns: const ['original_path', 'thumbnail_path']);
    final referenced = paths.expand((row) => [
      row['original_path'] as String, row['thumbnail_path'] as String,
    ]).where((path) => !MediaBlobStorage.isMediaReference(path))
        .map(requireSafeRelativePath).toSet();
    var deleted = 0;
    for (final directory in folders) {
      final folder = p.basename(directory.path);
      await for (final entity in directory.list(followLinks: false)) {
        if (entity is! File) continue;
        final relative = p.posix.join(folder, p.basename(entity.path));
        if (!referenced.contains(relative)) {
          await entity.delete();
          deleted++;
        }
      }
    }
    return deleted;
  }, db: db);

  static String requireSafeRelativePath(String value) {
    final normalized = value.replaceAll('\\', '/');
    if (MediaBlobStorage.isMediaReference(normalized)) {
      MediaBlobStorage.requireMediaReferencePath(normalized);
      return normalized;
    }
    if (normalized.isEmpty ||
        normalized.startsWith('/') ||
        normalized.contains('..') ||
        p.posix.normalize(normalized) != normalized ||
        !(normalized.startsWith('originals/') ||
            normalized.startsWith('thumbnails/'))) {
      throw FormatException('不安全的图片附件路径：$value');
    }
    return normalized;
  }

  static String _safeImageExtension(String sourcePath, String? mimeType) {
    final extension = p.extension(sourcePath).toLowerCase();
    const allowed = {
      '.jpg', '.jpeg', '.png', '.webp', '.gif', '.bmp', '.heic', '.heif',
    };
    if (allowed.contains(extension)) return extension;
    return switch (mimeType?.toLowerCase()) {
      'image/png' => '.png',
      'image/webp' => '.webp',
      'image/gif' => '.gif',
      'image/heic' || 'image/heif' => '.heic',
      _ => '.jpg',
    };
  }

  static String _normalizedMimeType(String? mimeType, String extension) {
    final normalized = mimeType?.trim().toLowerCase();
    if (normalized != null && normalized.startsWith('image/')) return normalized;
    return switch (extension) {
      '.png' => 'image/png',
      '.webp' => 'image/webp',
      '.gif' => 'image/gif',
      '.bmp' => 'image/bmp',
      '.heic' || '.heif' => 'image/heic',
      _ => 'image/jpeg',
    };
  }

  static Future<_DecodedThumbnail> _decodeThumbnail(Uint8List bytes, {bool encode = true}) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    ui.Image? image;
    try {
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final width = descriptor.width;
      final height = descriptor.height;
      if (width <= 0 || height <= 0) throw const FormatException('无法读取图片尺寸');
      codec = width >= height
          ? await descriptor.instantiateCodec(
              targetWidth: width > thumbnailLongestEdge
                  ? thumbnailLongestEdge
                  : width,
            )
          : await descriptor.instantiateCodec(
              targetHeight: height > thumbnailLongestEdge
                  ? thumbnailLongestEdge
                  : height,
            );
      final frame = await codec.getNextFrame();
      image = frame.image;
      // Still decode a bounded frame to validate the image, but never
      // generate a second full-size PNG for an island chat attachment.
      if (!encode) return _DecodedThumbnail(
        width: width, height: height, thumbnail: Uint8List(0),
      );
      final encoded = await image.toByteData(format: ui.ImageByteFormat.png);
      if (encoded == null) throw const FormatException('无法生成图片缩略图');
      return _DecodedThumbnail(
        width: width,
        height: height,
        thumbnail: encoded.buffer.asUint8List(),
      );
    } catch (error) {
      if (error is FormatException) rethrow;
      throw FormatException('无法读取这张图片：$error');
    } finally {
      image?.dispose();
      codec?.dispose();
      descriptor?.dispose();
      buffer.dispose();
    }
  }
}

class _DecodedThumbnail {
  const _DecodedThumbnail({
    required this.width,
    required this.height,
    required this.thumbnail,
  });

  final int width;
  final int height;
  final Uint8List thumbnail;
}
