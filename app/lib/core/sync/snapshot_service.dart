import '../stickers/sticker_pack_storage.dart';
import '../stickers/collected_sticker_storage.dart';
import '../stickers/collected_sticker_archive.dart';
import '../database/cedar_media_schema.dart';
import '../database/qq_archive_schema.dart';
import '../models/room_background_config.dart';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../database/app_database.dart';
import '../mcp/cedar_play_session_policy.dart';
import '../storage/companion_album_storage.dart';
import '../storage/message_attachment_storage.dart';
import '../storage/media_blob_storage.dart';
import '../storage/shared_media_lock.dart';
import '../storage/snapshot_state_decoder.dart';
import '../storage/portable_companion_storage.dart';
import 'transfer_identity.dart';
import 'snapshot_restore_coordinator.dart';
import '../valley/valley_play.dart';
import 'snapshot_archive_limits.dart';
import 'snapshot_space_guard.dart';
import 'generated_image_snapshot.dart';
import 'snapshot_album_summary.dart';
import 'song_snapshot.dart';
import '../storage/generated_image_library.dart';

enum SnapshotArchiveKind {
  takeover('takeover'),
  backup('backup');

  const SnapshotArchiveKind(this.key);
  final String key;

  static SnapshotArchiveKind parse(String value) {
    return SnapshotArchiveKind.values.firstWhere(
      (item) => item.key == value,
      orElse: () => throw FormatException('未知状态包用途：$value'),
    );
  }

  bool acceptsSourceGeneration(int generation) => switch (this) {
        SnapshotArchiveKind.takeover => generation > 0,
        SnapshotArchiveKind.backup => generation >= 0,
      };

  String get manifestEncryption => switch (this) {
        SnapshotArchiveKind.takeover => 'nearby_transport_or_manual_aes_gcm',
        SnapshotArchiveKind.backup => 'none',
      };
}

class SnapshotMetadata {
  const SnapshotMetadata({
    required this.snapshotId,
    required this.lineageId,
    required this.sourceDeviceId,
    required this.sourceGeneration,
    required this.targetActivationGeneration,
    required this.stateSha256,
    required this.stateBytes,
    required this.schemaVersion,
    required this.createdAt,
    required this.protocolVersion,
    this.archiveKind = SnapshotArchiveKind.takeover,
    this.legacy = false,
    this.missingAttachmentFiles = 0,
    this.missingAlbumFiles = 0,
    this.externalImageCount = 0,
    this.previewOnlyCount = 0,
    this.unresolvedImageCount = 0,
    this.bundledSongCount = 0,
    this.missingSongCount = 0,
    this.librarySongCount = 0,
    this.songCount = 0,
    this.libraryImageCount = 0,
    this.imageCount = 0,
    this.includedImageCount = 0,
    this.albumSummary,
    this.albumOriginalCount = 0,
    this.fixedAlbumImageCount = 0,
    this.chatPreviewCount = 0,
    this.lightweight = false,
  });

  final String snapshotId;
  final String lineageId;
  final String sourceDeviceId;
  final int sourceGeneration;
  final int targetActivationGeneration;
  final String stateSha256;
  final int stateBytes;
  final int schemaVersion;
  final DateTime createdAt;
  final int protocolVersion;
  final SnapshotArchiveKind archiveKind;
  final bool legacy;
  final int missingAttachmentFiles;
  final int missingAlbumFiles;
  final int externalImageCount;
  final int previewOnlyCount;
  final int unresolvedImageCount;
  final int bundledSongCount;
  final int missingSongCount;
  final int librarySongCount;
  final int songCount;
  final int libraryImageCount;
  final int imageCount;
  final int includedImageCount;
  // Computed only for a saved backup or a staged restore, never a ZIP-only inspection.
  final SnapshotAlbumSummary? albumSummary;
  // Export summary only. Do not persist device verification in a backup.
  final int albumOriginalCount;
  final int fixedAlbumImageCount;
  final int chatPreviewCount;
  final bool lightweight;
  int get missingLegacyMediaFiles => missingAttachmentFiles + missingAlbumFiles;
  String get missingMediaWarning => missingLegacyMediaFiles == 0 ? '' :
      '备份源中已有 $missingLegacyMediaFiles 个旧图片文件缺失（聊天附件 $missingAttachmentFiles，相册 $missingAlbumFiles；原图与缩略图分别计数），这份备份无法恢复这些文件；其余数据已保留。';

  bool get hasCompleteArchiveState => protocolVersion >= 4;
  bool get isBackup => archiveKind == SnapshotArchiveKind.backup;
  bool get isTakeover => archiveKind == SnapshotArchiveKind.takeover;
}

class SnapshotBundle {
  const SnapshotBundle({
    required this.filePath,
    required this.metadata,
  });

  final String filePath;
  final SnapshotMetadata metadata;

  String get sha256Hex => metadata.stateSha256;
  DateTime get createdAt => metadata.createdAt;
}

class SnapshotImportResult {
  const SnapshotImportResult({
    required this.metadata,
    required this.imported,
    required this.duplicate,
    this.restoredFromBackup = false,
    this.requiresManualTakeover = false,
    this.completionWarning = '',
    this.recoveryPending = false,
  });

  final SnapshotMetadata metadata;
  final bool imported;
  final bool duplicate;
  final bool restoredFromBackup;
  final bool requiresManualTakeover;
  final String completionWarning;
  final bool recoveryPending;
}

class SnapshotLineageMismatch implements Exception {
  const SnapshotLineageMismatch({
    required this.localLineageId,
    required this.incomingLineageId,
  });

  final String localLineageId;
  final String incomingLineageId;

  @override
  String toString() => '状态包属于另一段 Companion 数据谱系，需要明确确认后才能替换本机。';
}

class SnapshotStaleException implements Exception {
  const SnapshotStaleException(this.message);
  final String message;

  @override
  String toString() => message;
}

// Per call, never shared by concurrent exports. Until the caller receives a
// bundle, no picker can have taken ownership of this ZIP or reservation.
class _PendingExport {
  String? reservation;
  File? archive;
}

class _ValidatedSnapshot {
  const _ValidatedSnapshot(
    this.metadata,
    this.backup,
    this.workDirectory, {
    this.songs,
    required this.stagedBytes,
    required this.portableBytes,
    required this.entries,
  });
  final SnapshotMetadata metadata;
  final Map<String, dynamic> backup;
  final Directory workDirectory;
  final SongSnapshot? songs;
  final int stagedBytes;
  final int portableBytes;
  final int entries;

  Directory get attachmentsDirectory =>
      Directory(p.join(workDirectory.path, 'attachments'));

  Directory get albumDirectory =>
      Directory(p.join(workDirectory.path, 'album'));

  Directory get mediaDirectory =>
      Directory(p.join(workDirectory.path, 'media'));

  Future<void> dispose() async {
    if (await workDirectory.exists()) {
      await workDirectory.delete(recursive: true);
    }
  }
}

/// Invoked by the restore UI only, after archive validation. It never runs on
/// backup export verification or background startup. Null cancels before freeze.
typedef LocalResourceReview = Future<LegacyResourceMode?> Function(
  LegacyResourcePreview? resources, Iterable<Object?> recordingRows,
);

class SnapshotService {
  SnapshotService(
    this.db, {
    MessageAttachmentStorage? attachmentStorage,
    CompanionAlbumStorage? albumStorage,
    MediaBlobStorage? blobStorage,
    GeneratedImageLibrary? imageLibrary,
    PortableCompanionStorage? portableStorage,
    SnapshotArchiveLimits archiveLimits = const SnapshotArchiveLimits(),
    this.spaceGuard = const SnapshotSpaceGuard(),
  }) : attachmentStorage = attachmentStorage ?? MessageAttachmentStorage(db: db),
       albumStorage = albumStorage ?? CompanionAlbumStorage(db: db),
       blobStorage = blobStorage ?? MediaBlobStorage(db: db),
       _imageLibrary = imageLibrary ?? GeneratedImageLibrary(db),
       portableStorage = portableStorage ?? PortableCompanionStorage(stickers:StickerPackStorage(db:db)),
       _archiveLimits = archiveLimits;

  final AppDatabase db;
  final MessageAttachmentStorage attachmentStorage;
  final CompanionAlbumStorage albumStorage;
  final MediaBlobStorage blobStorage;
  final GeneratedImageLibrary _imageLibrary;
  GeneratedImageSnapshot get _images => GeneratedImageSnapshot(_imageLibrary, blobStorage, spaceGuard);
  final PortableCompanionStorage portableStorage;
  final SnapshotArchiveLimits _archiveLimits;
  final SnapshotSpaceGuard spaceGuard;
  final Uuid _uuid = const Uuid();

  SnapshotRestoreCoordinator get _restoreCoordinator =>
      SnapshotRestoreCoordinator(db, portableStorage);

  Future<SnapshotBundle> exportBundle() =>
      _exportBundle(SnapshotArchiveKind.takeover);

  Future<SnapshotBundle> exportBackupBundle({bool lightweight = false}) =>
      _exportBundle(SnapshotArchiveKind.backup, lightweight: lightweight);

  // Lock order is media -> restore lease (restore only). Keep DB owners and
  // their bytes stable until all files are copied, including a running optimizer.
  Future<SnapshotBundle> _exportBundle(
    SnapshotArchiveKind archiveKind, {bool lightweight = false}
  ) async {
    final pending = _PendingExport();
    try {
      return await SharedMediaLock.run(
        () => _exportBundleLocked(archiveKind, pending, lightweight), db: db,
      );
    } catch (_) {
      // Native finish and lease release can fail even after ZIP creation.
      // Cancellation checks the exact snapshot id and the preparing phase.
      try {
        final id = pending.reservation;
        if (id != null) await db.cancelPreparedTransferSnapshot(id);
      } finally {
        final zip = pending.archive;
        if (zip != null && await zip.exists()) await zip.delete();
      }
      rethrow;
    }
  }

  Future<SnapshotBundle> _exportBundleLocked(
    SnapshotArchiveKind archiveKind, _PendingExport pending, bool lightweight,
  ) async {
    // Counts are derived from live owner rows. Rebuild before freezing/export
    // so protocol 6 never serializes stale ownership metadata.
    await db.rebuildMediaBlobRefCounts();
    final snapshotId = _uuid.v4();
    final isTakeover = archiveKind == SnapshotArchiveKind.takeover;
    final identity = isTakeover
        ? await db.reserveTransferSnapshot(snapshotId)
        : await db.transferStateIdentity();
    if (isTakeover) pending.reservation = snapshotId;
    NativePortableSnapshot? nativeSnapshot;
    try {
      if (!isTakeover) {
        if (await db.getSetting('transfer_lock') != '1') {
          throw StateError('创建普通备份前必须先冻结本机写入。');
        }
        if (await db.getSetting('active_brain') == '0') {
          throw StateError('只有当前 Active Brain 可以创建普通备份。');
        }
      }
      nativeSnapshot = await portableStorage.native.begin(exporting: true);
      // Freeze the clock, not the committed task. The portable task retains
      // usedMs while runtime grants/leases remain excluded from the archive.
      await CedarPlaySessionStore(db).pause(DateTime.now());
      final exported = await db.exportPortableState();
      final filtered=_collectionSettings(exported,{},false);
      final tables=exported['tables'] as Map;
      QqArchiveSchema.validatePortableCapacity(tables, version: AppDatabase.schemaVersion);
      _repairMigratedPreviews(exported);
      _compactIslandPreviews(tables);
      tables['settings']=[for(final row in tables['settings'] as List)
        if(filtered.containsKey(row['key'])) {...row as Map,'value':filtered[row['key']]} else row];
      if (!isTakeover) _normalizeBackupRuntimeSettings(exported);
      final now = DateTime.now().toUtc();
      final temp = await getTemporaryDirectory();
      final stamp = now.toIso8601String().replaceAll(':', '-');
      final nonce = DateTime.now().microsecondsSinceEpoch;
      final work = Directory(
        p.join(temp.path, 'companion_snapshot_work_$nonce'),
      );
      final zipPath = p.join(temp.path, 'ai_companion_${stamp}_$nonce.zip');
      await work.create(recursive: true);

      final stateFile = File(p.join(work.path, 'state.json'));
      final manifestFile = File(p.join(work.path, 'manifest.json'));
      final attachmentExportDirectory =
          Directory(p.join(work.path, 'attachments'));
      final albumExportDirectory = Directory(p.join(work.path, 'album'));
      final mediaExportDirectory = Directory(p.join(work.path, 'media'));
      final portableExportDirectory = Directory(p.join(work.path, 'portable'));
      try {
        final portable = await portableStorage.exportTo(
          portableExportDirectory,
          nativeSnapshot,
        );
        exported['portable_state'] = portable.state;
        final songs = SongSnapshot();
        final images = _images;
        if (!isTakeover) {
          await songs.export(exported, work, spaceGuard, _archiveLimits,
              lightweight: lightweight);
          await images.verifyLibrary(tables);
        }
        final previews = lightweight && !isTakeover
            ? await images.compact(exported, work)
            : const <String, File>{};
        if (!isTakeover) await images.omitRebuildable(exported);
        // Old readers must reject a light archive rather than silently
        // restoring previews as if they were the original artwork.
        final protocol = songs.sizes.isNotEmpty ? 9 : (previews.isEmpty ? 7 : 8);
        // The restored original and the preview coexist. Check the fully
        // hydrated size against the same bound as import, even for a tiny ZIP.
        final previewIndex = previews.isEmpty
            ? const <String, Map>{}
            : GeneratedImageSnapshot.validate(exported);
        final originalBytes = previewIndex.values.fold<int>(0, (sum, item) => sum + (item['bytes'] as int));
        final jsonBytes = utf8.encode(jsonEncode(exported));
        _archiveLimits.validateStateBytes(jsonBytes.length);
        final digest = sha256.convert(jsonBytes).toString();
        final pendingSnapshotId =
            _settingFromBackup(exported, 'pending_outbound_snapshot_id');
        final pendingGeneration = int.tryParse(
            _settingFromBackup(exported, 'pending_outbound_generation'),
          ) ??
          -1;
        if (isTakeover &&
          (pendingSnapshotId != snapshotId ||
              pendingGeneration != identity.generation)) {
        throw StateError('冻结状态代次与导出内容不一致，已拒绝生成状态包。');
      }
        if (!isTakeover &&
          (pendingSnapshotId.isNotEmpty || pendingGeneration != 0)) {
        throw StateError('普通备份不能携带待发送接管状态。');
      }
        if (exported['state_lineage_id'] != identity.lineageId ||
          exported['state_generation'] != identity.generation ||
          exported['source_device_id'] != identity.deviceId) {
        throw StateError('导出事务的状态身份与冻结身份不一致。');
      }

      final paths = _expectedAttachmentPaths(exported);
      final albumPaths = _expectedAlbumPaths(exported);
      final mediaPaths = _expectedMediaPaths(exported);
      _archiveLimits.validateEntryCount(2 + mediaPaths.length + portable.hashes.length + songs.sizes.length);
      final attachmentRoot = await attachmentStorage.rootDirectory;
      final albumRoot = await albumStorage.rootDirectory;
      final mediaRoot = await blobStorage.rootDirectory;
      final attachmentInfo = await SnapshotSpaceGuard.inventory(paths, attachmentRoot);
      final albumInfo = await SnapshotSpaceGuard.inventory(albumPaths, albumRoot);
      final mediaInfo = await SnapshotSpaceGuard.inventory(
        mediaPaths.difference(previews.keys.toSet()), mediaRoot,
      );
      var expectedMediaBytes = mediaInfo.bytes;
      for (final file in previews.values) {
        expectedMediaBytes += await file.length();
      }
      if (mediaInfo.missing.isNotEmpty) {
        throw StateError('共享媒体文件不完整，已拒绝生成可能破图的状态包。');
      }
      final attachmentFiles = <String, String>{};
      final albumFiles = <String, String>{};
      final mediaFiles = <String, String>{};
      final missingAttachmentFiles = attachmentInfo.missing.toList();
      final missingAlbumFiles = albumInfo.missing.toList();
      final missingMediaFiles = <String>[];
      final manifest = {
        'format': 'ai-companion-snapshot-zip',
        'protocol_version': protocol,
        'archive_kind': archiveKind.key,
        'schema_version': AppDatabase.schemaVersion,
        'snapshot_id': snapshotId,
        'lineage_id': identity.lineageId,
        'source_device_id': identity.deviceId,
        'source_generation': identity.generation,
        'target_activation_generation': identity.generation + 1,
        'created_at': now.toIso8601String(),
        'state_sha256': digest,
        'state_bytes': jsonBytes.length,
        'attachment_files': attachmentFiles,
        'missing_attachment_files': missingAttachmentFiles,
        'attachment_bytes': attachmentInfo.bytes,
        'album_files': albumFiles,
        'missing_album_files': missingAlbumFiles,
        'album_bytes': albumInfo.bytes,
        'media_files': mediaFiles,
        'missing_media_files': missingMediaFiles,
        'media_bytes': expectedMediaBytes,
        'portable_files': portable.hashes,
        'portable_bytes': portable.bytes,
        if (songs.sizes.isNotEmpty) 'song_bytes': songs.bytes,
        'encryption': archiveKind.manifestEncryption,
        'zip_layout': 'files_only',
      };
      // Preflight the compact UTF-8 manifest, including missing legacy files,
      // before any of the original / preview trees are copied. The file maps
      // above are filled with the actual SHA-256 digests during copying.
      final estimatedManifestBytes = _archiveLimits.projectManifestBytes(manifest, [
        paths.where((name) => !attachmentInfo.missing.contains(name)),
        albumPaths.where((name) => !albumInfo.missing.contains(name)),
        mediaPaths,
      ]);
      final estimatedBundledBytes =
          attachmentInfo.bytes + albumInfo.bytes + expectedMediaBytes + portable.bytes + songs.bytes;
      final estimatedEntries = 2 + paths.length - missingAttachmentFiles.length +
          albumPaths.length - missingAlbumFiles.length + mediaPaths.length + portable.hashes.length + songs.sizes.length;
      final expanded = jsonBytes.length + estimatedManifestBytes + estimatedBundledBytes;
      // A single archived WAV can expand into multiple immutable take names.
      final restoredExtra = originalBytes + songs.installBytes - songs.bytes;
      _archiveLimits.validatePayload(
        stateBytes: jsonBytes.length,
        manifestBytes: estimatedManifestBytes,
        bundledFileBytes: estimatedBundledBytes + restoredExtra,
        expandedBytes: expanded + restoredExtra,
        entryCount: estimatedEntries + previews.length + songs.included - songs.sizes.length,
      );
      // Portable files are already staged. Other files and the ZIP coexist
      // until export finishes. Android rechecks the chosen target separately.
      await spaceGuard.requireRoom(
        '生成备份', expanded - portable.bytes - songs.bytes + SnapshotSpaceGuard.zipEstimate(expanded, estimatedEntries),
        files: estimatedEntries - portable.hashes.length - songs.sizes.length,
      );
      await stateFile.writeAsBytes(jsonBytes, flush: true);
      var attachmentBytes = 0;
      for (final rawPath in paths) {
        final relative = MessageAttachmentStorage.requireSafeRelativePath(rawPath);
        if (attachmentInfo.missing.contains(relative)) continue;
        final source = File(p.join(attachmentRoot.path, relative));
        final target = File(
          p.joinAll([attachmentExportDirectory.path, ...relative.split('/')]),
        );
        await target.parent.create(recursive: true);
        await source.copy(target.path);
        attachmentBytes += await target.length();
        attachmentFiles[relative] =
            (await sha256.bind(target.openRead()).first).toString();
      }
      var albumBytes = 0;
      for (final rawPath in albumPaths) {
        final relative = CompanionAlbumStorage.requireSafeRelativePath(rawPath);
        if (albumInfo.missing.contains(relative)) continue;
        final source = File(p.join(albumRoot.path, relative));
        final target = File(
          p.joinAll([albumExportDirectory.path, ...relative.split('/')]),
        );
        await target.parent.create(recursive: true);
        await source.copy(target.path);
        albumBytes += await target.length();
        albumFiles[relative] =
            (await sha256.bind(target.openRead()).first).toString();
      }
      var mediaBytes = 0;
      for (final rawPath in mediaPaths) {
        final relative = MediaBlobStorage.requireSafeRelativePath(rawPath);
        final source = previews[relative] ?? File(p.join(mediaRoot.path, relative));
        final target = File(
          p.joinAll([mediaExportDirectory.path, ...relative.split('/')]),
        );
        await target.parent.create(recursive: true);
        await source.copy(target.path);
        mediaBytes += await target.length();
        mediaFiles[relative] =
            (await sha256.bind(target.openRead()).first).toString();
      }
      if (attachmentBytes != attachmentInfo.bytes || albumBytes != albumInfo.bytes ||
          mediaBytes != expectedMediaBytes) {
        throw StateError('图片文件在备份期间发生变化，请重新保存。');
      }
      _requireCompleteMediaDeclaration(paths, attachmentFiles.keys, missingAttachmentFiles);
      _requireCompleteMediaDeclaration(albumPaths, albumFiles.keys, missingAlbumFiles);
      _requireCompleteMediaDeclaration(mediaPaths, mediaFiles.keys, missingMediaFiles);
      // Apply the same reference checks as restore to the actual copied bytes.
      _validateMediaReferences(exported, mediaFiles);
      final manifestBytes = JsonUtf8Encoder().convert(manifest);
      final bundledBytes = attachmentBytes + albumBytes + mediaBytes + portable.bytes + songs.bytes;
      _archiveLimits.validatePayload(
        stateBytes: jsonBytes.length,
        manifestBytes: manifestBytes.length,
        bundledFileBytes: bundledBytes + restoredExtra,
        expandedBytes: jsonBytes.length + manifestBytes.length + bundledBytes + restoredExtra,
        entryCount: 2 + attachmentFiles.length + albumFiles.length + previews.length +
            mediaFiles.length + portable.hashes.length + songs.included,
      );
      await spaceGuard.requireRoom(
        '压缩备份',
        manifestBytes.length + SnapshotSpaceGuard.zipEstimate(
          jsonBytes.length + manifestBytes.length + bundledBytes, estimatedEntries,
        ),
        files: 2,
      );
      await manifestFile.writeAsBytes(manifestBytes, flush: true);

      final encoder = ZipFileEncoder();
      try {
        pending.archive = File(zipPath);
        encoder.create(zipPath);
        await encoder.addFile(stateFile);
        await encoder.addFile(manifestFile);
        final sortedAttachmentPaths = attachmentFiles.keys.toList()..sort();
        for (final relative in sortedAttachmentPaths) {
          final file = File(
            p.joinAll([
              attachmentExportDirectory.path,
              ...relative.split('/'),
            ]),
          );
          await encoder.addFile(file, 'attachments/$relative');
        }
        final sortedAlbumPaths = albumFiles.keys.toList()..sort();
        for (final relative in sortedAlbumPaths) {
          final file = File(
            p.joinAll([albumExportDirectory.path, ...relative.split('/')]),
          );
          await encoder.addFile(file, 'album/$relative');
        }
        final sortedMediaPaths = mediaFiles.keys.toList()..sort();
        for (final relative in sortedMediaPaths) {
          final file = File(
            p.joinAll([mediaExportDirectory.path, ...relative.split('/')]),
          );
          await encoder.addFile(file, 'media/$relative');
        }
          final sortedPortablePaths = portable.hashes.keys.toList()..sort();
          for (final relative in sortedPortablePaths) {
            await encoder.addFile(
              File(
                p.joinAll([
                  portableExportDirectory.path,
                  ...relative.split('/'),
                ]),
              ),
              'portable/$relative',
            );
          }
        for (final hash in songs.sizes.keys) {
          final name = SongSnapshot.archiveName(hash);
          await encoder.addFile(File(p.join(work.path, name)), name);
        }
        await encoder.close();
        _archiveLimits.validateArchiveBytes(await File(zipPath).length());
      } catch (_) {
        try {
          await encoder.close();
        } catch (_) {}
        rethrow;
      }
        return SnapshotBundle(
        filePath: zipPath,
        metadata: SnapshotMetadata(
          snapshotId: snapshotId,
          lineageId: identity.lineageId,
          sourceDeviceId: identity.deviceId,
          sourceGeneration: identity.generation,
          targetActivationGeneration: identity.generation + 1,
          stateSha256: digest,
          stateBytes: jsonBytes.length,
          schemaVersion: AppDatabase.schemaVersion,
          createdAt: now,
          protocolVersion: protocol,
          externalImageCount: previews.length,
          lightweight: lightweight,
          songCount: songs.total,
          bundledSongCount: songs.included,
          librarySongCount: songs.verified,
          missingSongCount: songs.total - (lightweight ? songs.verified : songs.included),
          imageCount: images.eligibleCount,
          libraryImageCount: images.verifiedCount,
          includedImageCount: images.eligibleCount - previews.length,
          albumSummary: isTakeover ? null : SnapshotAlbumSummary.count(
            tables: tables, mediaFiles: mediaFiles, albumFiles: albumFiles,
            previews: previewIndex, exporting: true,
          ),
          albumOriginalCount: images.albumOriginalCount,
          fixedAlbumImageCount: images.fixedAlbumImageCount,
          chatPreviewCount: images.chatPreviewCount,
          previewOnlyCount: GeneratedImageSnapshot.previewCount(tables),
          archiveKind: archiveKind,
          missingAttachmentFiles: missingAttachmentFiles.length,
          missingAlbumFiles: missingAlbumFiles.length,
        ),
        );
      } finally {
        // state.json contains the full unencrypted relationship history. Keep
        // the transport ZIP only as long as Nearby/manual encryption needs it;
        // never leave the expanded plaintext workspace behind in cache.
        if (await work.exists()) await work.delete(recursive: true);
      }
    } finally {
      if (nativeSnapshot != null)
        await portableStorage.native.finish(nativeSnapshot, commit: true);
    }
  }

  static void _requireCompleteMediaDeclaration(Set<String> expected,
      Iterable<String> includedPaths, Iterable<String> missingPaths) {
    final included = includedPaths.toSet();
    final missing = missingPaths.toSet();
    final declared = included.union(missing);
    if (included.intersection(missing).isNotEmpty ||
        declared.length != expected.length || !declared.containsAll(expected)) {
      throw StateError('媒体清单与导出数据库记录不一致，已拒绝生成状态包。');
    }
  }

  Future<({LegacyResourcePreview? resources, Iterable<Object?> recordings})>
      _localFiles(_ValidatedSnapshot validated) async {
    final tables = validated.backup['tables'] as Map;
    final rows = (tables['settings'] as List).where((row) =>
        row is Map && row['key'] is String &&
        (row['key'] as String).startsWith('singing_record_v1:') &&
        validated.songs?.contains(row['key']) != true);
    final preview = await portableStorage.previewLegacyResources(
        validated.backup['portable_state']);
    return (resources: preview, recordings: rows);
  }

  Future<SnapshotMetadata> inspectBundle(
    String zipPath, {
    bool allowLegacy = false,
    Future<void> Function(LegacyResourcePreview?, Iterable<Object?>)? onLocalFiles,
  }) async {
    final validated = await _readValidatedBundle(zipPath, allowLegacy: allowLegacy);
    try {
      if (onLocalFiles != null) {
        final local = await _localFiles(validated);
        await onLocalFiles(local.resources, local.recordings);
      }
      return validated.metadata;
    } finally {
      await validated.dispose();
    }
  }

  Future<SnapshotImportResult> importBundle(
    String zipPath, {
    bool allowLineageReplacement = false,
    bool allowLegacy = false,
    LegacyResourceMode legacyMode = LegacyResourceMode.addMissing,
  }) async {
    final validated = await _readValidatedBundle(zipPath, allowLegacy: allowLegacy);
    try {
      if (validated.metadata.isBackup) {
        throw const FormatException('这是普通备份，请使用“恢复加密备份”导入。');
      }
      return await _importValidatedBundle(
        validated, legacyMode: legacyMode,
        allowLineageReplacement: allowLineageReplacement,
      );
    } finally {
      await validated.dispose();
    }
  }

  Future<SnapshotImportResult?> restoreBackupBundle(
    String zipPath, {
    bool allowLineageReplacement = false,
    Future<void> Function(String)? onStage,
    Future<bool> Function(SnapshotMetadata metadata)? confirmRestore,
    LocalResourceReview? reviewLocalFiles,
  }) async {
    final validationWatch = Stopwatch()..start();
    final validated = await _readValidatedBundle(
      zipPath, allowLegacy: false, resolveGeneratedImages: true,
    );
    final validationMs = validationWatch.elapsedMilliseconds;
    try {
      if (!validated.metadata.isBackup) {
        throw const FormatException('这不是普通备份，请使用设备接管入口导入。');
      }
      var mode = LegacyResourceMode.addMissing;
      if (reviewLocalFiles != null) {
        final local = await _localFiles(validated);
        final selected = await reviewLocalFiles(local.resources, local.recordings);
        if (selected == null) return null;
        mode = selected;
      }
      if (confirmRestore != null &&
          !await confirmRestore(validated.metadata)) {
        return null;
      }
      final result = await _restoreValidatedBackup(
        validated, legacyMode: mode,
        allowLineageReplacement: allowLineageReplacement,
        validationMs: validationMs,
        onStage: onStage,
      );
      await onStage?.call('cleanup');
      return result;
    } finally {
      await validated.dispose();
    }
  }

  Future<SnapshotImportResult> _importValidatedBundle(
    _ValidatedSnapshot validated, {
    required LegacyResourceMode legacyMode,
    required bool allowLineageReplacement,
  }) async {
    final metadata = validated.metadata;
    final localDeviceId = await db.ensureDeviceId();
    final localIdentity = await db.transferStateIdentity();

    final priorReceipt = await db.transferReceipt(metadata.snapshotId);
    if (priorReceipt != null) {
      if (priorReceipt.lineageId != metadata.lineageId ||
          priorReceipt.sourceGeneration != metadata.sourceGeneration ||
          priorReceipt.stateSha256 != metadata.stateSha256 ||
          priorReceipt.sourceDeviceId != metadata.sourceDeviceId) {
        throw const FormatException('检测到 snapshot_id 冲突，已拒绝导入。');
      }
      final pending = await db.pendingImportedTransfer();
      final mayRepairPending = pending?.snapshotId == metadata.snapshotId &&
          pending?.lineageId == metadata.lineageId &&
          pending?.sourceDeviceId == metadata.sourceDeviceId &&
          pending?.sourceGeneration == metadata.sourceGeneration &&
          pending?.stateSha256 == metadata.stateSha256;
      if (mayRepairPending) {
        await _replaceValidatedFiles(validated, legacyMode);
      }
      return SnapshotImportResult(
        metadata: metadata,
        imported: false,
        duplicate: true,
      );
    }

    if (metadata.lineageId != localIdentity.lineageId && !allowLineageReplacement) {
      throw SnapshotLineageMismatch(
        localLineageId: localIdentity.lineageId,
        incomingLineageId: metadata.lineageId,
      );
    }
    if (metadata.lineageId == localIdentity.lineageId &&
        metadata.sourceGeneration <= localIdentity.generation) {
      throw SnapshotStaleException(
        '状态包代次 ${metadata.sourceGeneration} 不新于本机代次 ${localIdentity.generation}，已拒绝旧包覆盖新状态。',
      );
    }

    final receipt = TransferReceipt(
      snapshotId: metadata.snapshotId,
      lineageId: metadata.lineageId,
      sourceDeviceId: metadata.sourceDeviceId,
      sourceGeneration: metadata.sourceGeneration,
      stateSha256: metadata.stateSha256,
      targetDeviceId: localDeviceId,
      targetLineageBefore: localIdentity.lineageId,
      targetGenerationBefore: localIdentity.generation,
      importedAt: DateTime.now().millisecondsSinceEpoch,
    );

    final outcome = await _restoreCoordinator.install(
      prepare: (id) => _prepareValidatedFiles(validated, legacyMode: legacyMode, transactionId: id),
      commitDatabase: (journalRuntime) async {
      if (!db.isSimulation) await ValleyPlay.releaseLocal();
      await db.importAll(
        validated.backup,
        preserveFirstModels: await _keepFirstModels(validated.backup),
        runtimeSettingOverrides: <String, String>{
        ...await _localCollectionSettings(validated.backup),
        'device_id': localDeviceId,
        'state_lineage_id': metadata.lineageId,
        'state_generation': '${metadata.sourceGeneration}',
        'active_brain': '0',
        // Standby itself prevents work. Neither a sender's freeze owner nor
        // a dead importer should block explicit activation after the commit.
        'transfer_lock': '0',
        'transfer_lock_owner': '',
        'pending_outbound_snapshot_id': '',
        'pending_outbound_generation': '0',
        'pending_import_snapshot_id': metadata.snapshotId,
        'pending_import_lineage_id': metadata.lineageId,
        'pending_import_source_device_id': metadata.sourceDeviceId,
        'pending_import_generation': '${metadata.sourceGeneration}',
        'pending_import_state_sha256': metadata.stateSha256,
        'proactive_lease_until': '0',
        'memory_maintenance_lease_until': '0',
        'relationship_assimilation_lease_until': '0',
        'deferred_followup_lease_until': '0',
        'self_drive_lease_until': '0',
        'companion_wish_review_lease_until': '0',
        'deep_reflection_prepare_lease_until': '0',
        'thought_lifecycle_lease_until': '0',
        'thought_consolidation_lease_until': '0',
        'ai_self_reflection_lease_until': '0',
        'conversation_summary_lease_until': '0',
        'long_running_maintenance_lease': '0',
        'post_turn_memory_lease': '0',
        'chat_turn_lease': '0',
        'cedar_toy_action_lease_until': '0',
        'cedar_toy_execution_fence_v1': 'restored',
        'cedar_toy_play_session_v1': '',
        'cedar_timed_play_pending_v1': '',
        'cedar_timed_play_task_lease_v1': '0',
        'cedar_game_attitude_route_signal': 'none',
        'recovery_orchestrator_lease_until': '0',
        'calendar_reminder_followup_lease_until': '0',
        'immersive_archive_lease_until': '0',
        'model_dialogue_archive_lease_until': '0',
        'simulated_phone_refresh_lease_until': '0',
        'simulated_phone_media_lease_until': '0',
        'recovery_orchestrator_state': 'standby_after_import',
        'recovery_orchestrator_last_wake_reason': 'state_import',
        'recovery_orchestrator_last_started_at': '0',
        'recovery_orchestrator_last_completed_at': '0',
        'recovery_orchestrator_cycle_count': '0',
        'recovery_orchestrator_last_proactive_reason': '',
        'recovery_orchestrator_next_wake_at': '0',
        'recovery_orchestrator_next_heartbeat_at': '0',
        'recovery_orchestrator_last_error': '',
        'last_perception_capture_at': '0',
        'last_perception_summary': '',
        'last_long_usage_thought_at': '0',
        'last_long_usage_package': '',
        'last_accessibility_thought_text': '',
        'last_accessibility_thought_at': '0',
        'immersive_room_lease': '0',
        ...journalRuntime,
        },
        localTransferReceipt: receipt,
      );
      },
    );
    return SnapshotImportResult(
      metadata: metadata,
      imported: true,
      duplicate: false,
      completionWarning: outcome.warning,
      recoveryPending: outcome.recoveryPending,
    );
  }

  Future<SnapshotImportResult> _restoreValidatedBackup(
    _ValidatedSnapshot validated, {
    required LegacyResourceMode legacyMode,
    required bool allowLineageReplacement,
    int validationMs = 0,
    Future<void> Function(String)? onStage,
  }) async {
    final metadata = validated.metadata;
    final localDeviceId = await db.ensureDeviceId();
    final localIdentity = await db.transferStateIdentity();
    if (metadata.lineageId != localIdentity.lineageId &&
        !allowLineageReplacement) {
      throw SnapshotLineageMismatch(
        localLineageId: localIdentity.lineageId,
        incomingLineageId: metadata.lineageId,
      );
    }

    final sameInstallation = metadata.sourceDeviceId == localDeviceId;
    final restoredGeneration =
        (localIdentity.generation > metadata.sourceGeneration
                ? localIdentity.generation
                : metadata.sourceGeneration) +
            1;
    final runtime = <String, String>{
      ..._restoredRuntimeSettings,
      'device_id': localDeviceId,
      'state_lineage_id': metadata.lineageId,
      'state_generation': '$restoredGeneration',
      'active_brain': sameInstallation ? '1' : '0',
      'recovery_orchestrator_state':
          sameInstallation ? 'idle_after_backup_restore' : 'standby_after_backup_restore',
      'recovery_orchestrator_last_wake_reason': 'backup_restore',
      'pending_import_snapshot_id': sameInstallation ? '' : metadata.snapshotId,
      'pending_import_lineage_id': sameInstallation ? '' : metadata.lineageId,
      'pending_import_source_device_id':
          sameInstallation ? '' : metadata.sourceDeviceId,
      'pending_import_generation':
          sameInstallation ? '0' : '$restoredGeneration',
      'pending_import_state_sha256':
          sameInstallation ? '' : metadata.stateSha256,
    };

    final watch = Stopwatch()..start();
    var preparedMs = 0;
    var databaseMs = 0;
    await onStage?.call('lock');
    final outcome = await _restoreCoordinator.install(
      onStage: onStage,
      prepare: (id) async {
        await onStage?.call('files');
        return _prepareValidatedFiles(validated, legacyMode: legacyMode, transactionId: id, onStage: onStage);
      },
      commitDatabase: (journalRuntime) async {
        await onStage?.call('database');
        preparedMs = watch.elapsedMilliseconds;
        if (!db.isSimulation) await ValleyPlay.releaseLocal();
        await db.importAll(validated.backup,
          preserveFirstModels: await _keepFirstModels(validated.backup),
          runtimeSettingOverrides: {...runtime, ...journalRuntime,...await _localCollectionSettings(validated.backup)},
        );
        databaseMs = watch.elapsedMilliseconds - preparedMs;
        await onStage?.call('commit');
      },
    );
    try {
      await db.setSetting('backup_restore_timing_v1', jsonEncode({
        'validationMs': validationMs,
        'prepareFilesMs': preparedMs,
        'databaseMs': databaseMs,
        'commitFilesMs': watch.elapsedMilliseconds - preparedMs - databaseMs,
        'at': DateTime.now().millisecondsSinceEpoch,
      }));
    } catch (_) { /* Optional timing must not fail an already restored backup. */ }
    return SnapshotImportResult(
      metadata: metadata,
      imported: true,
      duplicate: false,
      restoredFromBackup: true,
      requiresManualTakeover: !sameInstallation,
      completionWarning: outcome.warning,
      recoveryPending: outcome.recoveryPending,
    );
  }

  Future<SnapshotInstallPlan> _prepareValidatedFiles(
    _ValidatedSnapshot validated, {
    required LegacyResourceMode legacyMode,
    required String transactionId,
    Future<void> Function(String)? onStage,
  }) async {
    // Recheck under the media lease before creating any swap. The selected
    // ZIP and unpacked tree are still on disk. Reserve room for the incoming
    // database and the journal of the database being replaced.
    final mediaPaths = _expectedMediaPaths(validated.backup);
    final local = await blobStorage.localSnapshotExtras(mediaPaths);
    final currentDb = await File((await db.database).path).stat();
    final stateBytes = validated.metadata.stateBytes;
    final journalBytes = currentDb.size > stateBytes ? currentDb.size : stateBytes;
    final portableBytes = legacyMode == LegacyResourceMode.addMissing ? validated.portableBytes : 0;
    await spaceGuard.requireRoom(
      '准备恢复',
      validated.stagedBytes + portableBytes + local.bytes + stateBytes + journalBytes,
      files: validated.entries + local.files + (validated.songs?.included ?? 0),
    );
    await onStage?.call('attachments');
    final attachments = await attachmentStorage.prepareSnapshotInstall(
      extractedAttachments: validated.attachmentsDirectory,
      expectedPaths: _expectedAttachmentPaths(validated.backup),
      snapshotId: transactionId,
    );
    try {
      await onStage?.call('album');
      final album = await albumStorage.prepareSnapshotInstall(
        extractedAlbum: validated.albumDirectory,
        expectedPaths: _expectedAlbumPaths(validated.backup),
        snapshotId: transactionId,
      );
      try {
        await onStage?.call('shared_media');
        final media = await blobStorage.prepareSnapshotInstall(
          extractedMedia: validated.mediaDirectory,
          expectedPaths: mediaPaths,
          snapshotId: transactionId,
        );
        try {
          await onStage?.call('portable');
          final songs = await validated.songs?.prepare(validated.workDirectory, transactionId);
          try {
            final portable = validated.metadata.protocolVersion >= 7
              ? await portableStorage.prepare(
                  Directory(p.join(validated.workDirectory.path, 'portable')),
                  validated.backup['portable_state'],
                  transactionId,
                  legacyMode: legacyMode,
                )
              : null;
            return SnapshotInstallPlan([attachments, album, media], portable: portable, songs: songs);
          } catch (_) {
            await songs?.discard();
            rethrow;
          }
        } catch (_) {
          await media.rollback();
          rethrow;
        }
      } catch (_) {
        await album.rollback();
        rethrow;
      }
    } catch (_) {
      await attachments.rollback();
      rethrow;
    }
  }

  Future<void> _replaceValidatedFiles(_ValidatedSnapshot validated, LegacyResourceMode legacyMode) async {
    final outcome = await _restoreCoordinator.install(
      prepare: (id) => _prepareValidatedFiles(validated, legacyMode: legacyMode, transactionId: id),
      commitDatabase: (runtime) async { await db.setSettingsAtomically(runtime); },
    );
    if (outcome.recoveryPending) throw const SnapshotRecoveryRequired();
  }

  Future<CollectionImportResult> extractLegacyCollection(String file) async {
    final snapshot=await _readValidatedBundle(file,allowLegacy:true);
    try {
      final raw=_settingFromBackup(snapshot.backup,StickerPackStorage.captionOverridesSetting);
      return await CollectedStickerArchive(db).importLegacy(
        Directory(p.join(snapshot.workDirectory.path,'portable','stickers',CollectedStickerStorage.packId)),
        raw.isEmpty ? {} : jsonDecode(raw) as Map);
    } finally {await snapshot.dispose();}
  }

  static Map<String,String> _collectionSettings(Map backup, Map<String,String> local, bool enabled) {
    final settings=(backup['tables'] as Map)['settings'] as List;
    String get(String key,String fallback) {
      final row=settings.whereType<Map>().where((r)=>r['key']==key).firstOrNull;
      return row?['value'] as String? ?? fallback;
    }
    const id=CollectedStickerStorage.packId;
    final edits=Map<String,String>.from(jsonDecode(get(StickerPackStorage.captionOverridesSetting,'{}')) as Map)
      ..removeWhere((k,v)=>k.startsWith('$id:'))
      ..addAll(Map.fromEntries(local.entries.where((e)=>e.key.startsWith('$id:'))));
    final packs=Set<String>.from(jsonDecode(get(StickerPackStorage.enabledPacksSetting,'[]')) as List)..remove(id);
    if(enabled)packs.add(id);
    return {StickerPackStorage.captionOverridesSetting:jsonEncode(edits),StickerPackStorage.enabledPacksSetting:jsonEncode(packs.toList())};
  }

  // Secure activation already kept the local connection when origins
  // differed. Apply the same decision to all three SQLite model names.
  Future<bool> _keepFirstModels(Map backup) async {
    final secure = portableStorage.secure;
    if (secure == null) return false;
    return secure.keepLocalFirstModels(backup['portable_state'] as Map?);
  }

  Future<Map<String,String>> _localCollectionSettings(Map backup) async {
    final packs=StickerPackStorage(db:db);
    return _collectionSettings(backup,await packs.captionOverrides(),
      (await packs.enabledPackIds()).contains(CollectedStickerStorage.packId));
  }

  Future<_ValidatedSnapshot> _readValidatedBundle(
    String zipPath, {
    required bool allowLegacy,
    bool resolveGeneratedImages = false,
  }) async {
    final source = File(zipPath);
    if (!await source.exists()) {
      throw const FormatException('状态包文件不存在');
    }
    _archiveLimits.validateArchiveBytes(await source.length());

    final temp = await getTemporaryDirectory();
    final target = Directory(p.join(
      temp.path,
      'companion_import_${DateTime.now().microsecondsSinceEpoch}',
    ));
    await target.create(recursive: true);

    InputFileStream? input;
    Archive? archive;
    var retainTarget = false;
    try {
      input = InputFileStream(zipPath);
      archive = ZipDecoder().decodeStream(input);
      final seen = <String>{};
      var stateSize = 0;
      var manifestSize = 0;
      var attachmentSize = 0;
      var albumSize = 0;
      var mediaSize = 0;
      var portableSize = 0;
      var songSize = 0;
      final recordings = <String, int>{};
      var totalExpanded = 0;
      final directoryEntries = <String>[];
      const legacyDirectoryEntries = <String>{
        'attachments/',
        'attachments/originals/',
        'attachments/thumbnails/',
        'album/',
        'album/originals/',
        'album/thumbnails/',
        'media/',
        'media/originals/',
        'media/thumbnails/',
      };
      for (final entry in archive.files) {
        final name = entry.name;
        if (entry.isSymbolicLink) {
          throw FormatException('状态包不能包含符号链接：$name');
        }
        if (!entry.isFile && !entry.isDirectory) {
          throw FormatException('状态包包含不受支持的条目类型：$name');
        }
        if (name.contains('\\')) {
          throw FormatException('状态包路径不能包含反斜杠：$name');
        }
        final isDirectoryEntry = entry.isDirectory || name.endsWith('/');
        if (isDirectoryEntry) {
          if (!legacyDirectoryEntries.contains(name)) {
            throw FormatException('状态包包含不受支持的目录：$name');
          }
          directoryEntries.add(name);
        }
        final isAttachment = name.startsWith('attachments/');
        final isAlbum = name.startsWith('album/');
        final isMedia = name.startsWith('media/');
        final isPortable = name.startsWith('portable/');
        final isSong = name.startsWith('songs/');
        if (name != 'state.json' &&
            name != 'manifest.json' &&
            !isAttachment &&
            !isAlbum &&
            !isMedia &&
            !isPortable && !isSong) {
          throw FormatException('状态包含意外文件：$name');
        }
        if (isAttachment && !isDirectoryEntry) {
          MessageAttachmentStorage.requireSafeRelativePath(
            name.substring('attachments/'.length),
          );
        }
        if (isAlbum && !isDirectoryEntry) {
          CompanionAlbumStorage.requireSafeRelativePath(
            name.substring('album/'.length),
          );
        }
        if (isMedia && !isDirectoryEntry) {
          MediaBlobStorage.requireSafeRelativePath(
            name.substring('media/'.length),
          );
        }
        if (isPortable && !isDirectoryEntry) {
          PortableCompanionStorage.archivePath(
            name.substring('portable/'.length),
          );
        }
        if (!seen.add(name)) {
          throw FormatException('状态包包含重复文件：$name');
        }
        _archiveLimits.validateEntryCount(seen.length);
        final size = entry.size;
        if (size < 0) throw const FormatException('状态包文件大小异常');
        if (isSong) {
          recordings[SongSnapshot.checkedName(name, size)] = size;
          songSize += size;
        }
        totalExpanded += size;
        if (name == 'state.json') stateSize = size;
        if (name == 'manifest.json') manifestSize = size;
        if (isAttachment && !isDirectoryEntry) attachmentSize += size;
        if (isAlbum && !isDirectoryEntry) albumSize += size;
        if (isMedia && !isDirectoryEntry) mediaSize += size;
        if (isPortable && !isDirectoryEntry) portableSize += size;
      }
      if (!seen.contains('state.json') || !seen.contains('manifest.json')) {
        throw const FormatException('状态包必须包含 state.json 与 manifest.json');
      }
      _archiveLimits.validatePayload(
        stateBytes: stateSize,
        manifestBytes: manifestSize,
        bundledFileBytes: attachmentSize + albumSize + mediaSize + portableSize + songSize,
        expandedBytes: totalExpanded,
        entryCount: seen.length,
      );

      await spaceGuard.requireRoom('解压备份', totalExpanded, files: seen.length);
      await extractArchiveToDisk(archive, target.path);
      final stateFile = File(p.join(target.path, 'state.json'));
      final manifestFile = File(p.join(target.path, 'manifest.json'));
      if (!await stateFile.exists() || !await manifestFile.exists()) {
        throw const FormatException('状态包缺少 state.json 或 manifest.json');
      }
      if (await stateFile.length() != stateSize ||
          await manifestFile.length() != manifestSize) {
        throw const FormatException('状态包解压结果大小不一致');
      }

      final manifest = await decodeSnapshotManifest(
        manifestFile.path,
        maxBytes: _archiveLimits.maxManifestBytes,
        declaredBytes: manifestSize,
      );
      if (manifest['format'] != 'ai-companion-snapshot-zip') {
        throw const FormatException('状态包格式不正确');
      }
      final zipLayout = manifest['zip_layout']?.toString() ?? '';
      if (zipLayout.isNotEmpty && zipLayout != 'files_only') {
        throw FormatException('状态包 ZIP 布局不受支持：$zipLayout');
      }
      if (zipLayout == 'files_only' && directoryEntries.isNotEmpty) {
        throw const FormatException('files-only 状态包不能包含目录条目');
      }
      final manifestVersion = (manifest['schema_version'] as num?)?.toInt();
      if (manifestVersion == null ||
          manifestVersion < 1 ||
          manifestVersion > AppDatabase.schemaVersion) {
        throw FormatException('状态包版本不受支持：$manifestVersion');
      }
      final decodedState = await decodeSnapshotState(stateFile.path,
        expectedHash: manifest['state_sha256']?.toString() ?? '',
        maxBytes: _archiveLimits.maxStateBytes,
        declaredBytes: (manifest['state_bytes'] as num?)?.toInt(),
      );
      final actual = decodedState.hash;
      final backup = decodedState.state;
      if ((backup['schema_version'] as num?)?.toInt() != manifestVersion) {
        throw const FormatException('manifest 与 state.json 的版本不一致');
      }

      final protocolVersion = (manifest['protocol_version'] as num?)?.toInt() ?? 1;
      if (protocolVersion < 1 || protocolVersion > 9) {
        throw FormatException('状态包协议版本不受支持：$protocolVersion');
      }
      final archiveKind = protocolVersion >= 5
          ? SnapshotArchiveKind.parse(manifest['archive_kind']?.toString() ?? '')
          : SnapshotArchiveKind.takeover;
      if ((protocolVersion == 8) != backup.containsKey(GeneratedImageSnapshot.indexKey) ||
          protocolVersion == 8 && archiveKind != SnapshotArchiveKind.backup) {
        throw const FormatException('轻量图片索引与备份类型不一致');
      }
      SongSnapshot? songs;
      if (protocolVersion == 9) {
        if (archiveKind != SnapshotArchiveKind.backup || recordings.isEmpty) {
          throw const FormatException('录音清单只能用于完整备份');
        }
        songs = SongSnapshot();
        await songs.validate(backup, manifest, recordings, target, _archiveLimits);
        _archiveLimits.validatePayload(
          stateBytes: stateSize, manifestBytes: manifestSize,
          bundledFileBytes: attachmentSize + albumSize + mediaSize + portableSize + songs.installBytes,
          expandedBytes: totalExpanded - songSize + songs.installBytes,
          entryCount: seen.length - recordings.length + songs.included,
        );
      } else if (recordings.isNotEmpty || manifest.containsKey('song_bytes') ||
          backup.containsKey(SongSnapshot.indexKey)) {
        throw const FormatException('旧版或轻量存档不能携带独立录音附件');
      }
      if (protocolVersion >= 7) {
        await PortableCompanionStorage.validatePayload(
          root: Directory(p.join(target.path, 'portable')),
          state: backup['portable_state'],
          rawHashes: manifest['portable_files'],
          declaredBytes: manifest['portable_bytes'],
          observedBytes: portableSize,
        );
      } else if (portableSize != 0 ||
          backup.containsKey('portable_state') ||
          manifest.containsKey('portable_files')) {
        throw const FormatException('旧版状态包不能携带新版可迁移数据');
      }
      _normalizeArchiveStateDomains(backup, protocolVersion);
      QqArchiveSchema.validatePortableCapacity(backup['tables'] as Map, version: manifestVersion);
      await _validateAttachmentPayload(
        target: target,
        manifest: manifest,
        backup: backup,
        protocolVersion: protocolVersion,
        observedAttachmentBytes: attachmentSize,
      );
      await _validateAlbumPayload(
        target: target,
        manifest: manifest,
        backup: backup,
        protocolVersion: protocolVersion,
        observedAlbumBytes: albumSize,
      );
      await _validateMediaPayload(
        target: target,
        manifest: manifest,
        backup: backup,
        protocolVersion: protocolVersion,
        observedMediaBytes: mediaSize,
      );
      if (protocolVersion >= 2) {
        final snapshotId = manifest['snapshot_id'] as String? ?? '';
        final lineageId = manifest['lineage_id'] as String? ?? '';
        final sourceDeviceId = manifest['source_device_id'] as String? ?? '';
        final sourceGeneration = (manifest['source_generation'] as num?)?.toInt() ?? 0;
        final targetActivationGeneration =
            (manifest['target_activation_generation'] as num?)?.toInt() ?? 0;
        if (snapshotId.isEmpty ||
            lineageId.isEmpty ||
            sourceDeviceId.isEmpty ||
            !archiveKind.acceptsSourceGeneration(sourceGeneration)) {
          throw const FormatException('v2 状态包缺少必要身份字段');
        }
        if (targetActivationGeneration != sourceGeneration + 1) {
          throw const FormatException('状态包目标接管代次不连续');
        }
        if (backup['state_lineage_id'] != lineageId ||
            backup['state_generation'] != sourceGeneration ||
            backup['source_device_id'] != sourceDeviceId) {
          throw const FormatException('manifest 与 state.json 的状态身份不一致');
        }
        final pendingSnapshotId =
            _settingFromBackup(backup, 'pending_outbound_snapshot_id');
        final pendingGeneration = int.tryParse(
              _settingFromBackup(backup, 'pending_outbound_generation'),
            ) ??
            0;
        final sharedIdentityMatches =
            _settingFromBackup(backup, 'state_lineage_id') == lineageId &&
                int.tryParse(_settingFromBackup(backup, 'state_generation')) ==
                    sourceGeneration &&
                _settingFromBackup(backup, 'device_id') == sourceDeviceId;
        final archiveIntentMatches = archiveKind == SnapshotArchiveKind.takeover
            ? pendingSnapshotId == snapshotId &&
                pendingGeneration == sourceGeneration
            : pendingSnapshotId.isEmpty &&
                pendingGeneration == 0 &&
                _settingFromBackup(backup, 'transfer_lock') == '0' &&
                _settingFromBackup(backup, 'active_brain') == '1';
        if (!sharedIdentityMatches || !archiveIntentMatches) {
          throw const FormatException('状态包内部 settings、用途与 manifest 身份不一致');
        }
        final createdAt = DateTime.tryParse(manifest['created_at'] as String? ?? '')?.toUtc();
        if (createdAt == null) throw const FormatException('状态包创建时间无效');
        var extraBytes = 0, external = 0, unresolved = 0;
        Map<String, String>? derivedHashes;
        Map<String, Map> index = const {};
        var derivedFiles = 0;
        if (protocolVersion == 8) {
          index = GeneratedImageSnapshot.validate(backup);
          external = index.length;
          if (resolveGeneratedImages) {
            final hashes = Map<String, String>.from(manifest['media_files'] as Map);
            derivedHashes = hashes;
            final resolved = await _images.expand(
              backup: backup, index: index, media: Directory(p.join(target.path, 'media')),
              hashes: hashes,
              maxExtraBytes: _archiveLimits.maxBundledFileBytes -
                  (attachmentSize + albumSize + mediaSize + portableSize + songSize),
            );
            extraBytes = resolved.bytes;
            unresolved = resolved.unresolved;
            _archiveLimits.validatePayload(
              stateBytes: stateSize, manifestBytes: manifestSize,
              bundledFileBytes: attachmentSize + albumSize + mediaSize + portableSize + songSize + extraBytes,
              expandedBytes: totalExpanded + extraBytes,
              entryCount: seen.length + external - unresolved,
            );
            _validateMediaReferences(backup, hashes);
            _requireCompleteMediaDeclaration(_expectedMediaPaths(backup), hashes.keys, const []);
            backup.remove(GeneratedImageSnapshot.indexKey);
          }
        }
        if (resolveGeneratedImages && archiveKind == SnapshotArchiveKind.backup &&
            protocolVersion >= 7 && backup.containsKey(GeneratedImageSnapshot.thumbnailKey)) {
          final hashes = derivedHashes ?? Map<String, String>.from(manifest['media_files'] as Map);
          final used = attachmentSize + albumSize + mediaSize + portableSize +
              (songs?.installBytes ?? 0) + extraBytes;
          final count = seen.length + external - unresolved + (songs?.included ?? 0) - recordings.length;
          final room = _archiveLimits.maxBundledFileBytes - used;
          final expandedRoom = _archiveLimits.maxExpandedBytes - used - stateSize - manifestSize;
          final derived = await GeneratedImageSnapshot.rebuild(backup, target, hashes,
              maxBytes: room < expandedRoom ? room : expandedRoom,
              maxFiles: _archiveLimits.maxArchiveEntries - count);
          derivedFiles = derived.files;
          extraBytes += derived.bytes;
          _validateMediaReferences(backup, hashes);
          _requireCompleteMediaDeclaration(_expectedMediaPaths(backup), hashes.keys, const []);
        }
        final albumSummary = resolveGeneratedImages && archiveKind == SnapshotArchiveKind.backup
            ? SnapshotAlbumSummary.count(
                tables: backup['tables'] as Map,
                mediaFiles: derivedHashes ?? (manifest['media_files'] as Map? ?? const {}),
                albumFiles: manifest['album_files'] as Map? ?? const {},
                previews: index, exporting: false,
              )
            : null;
        retainTarget = true;
        return _ValidatedSnapshot(
          SnapshotMetadata(
            snapshotId: snapshotId,
            lineageId: lineageId,
            sourceDeviceId: sourceDeviceId,
            sourceGeneration: sourceGeneration,
            targetActivationGeneration: targetActivationGeneration,
            stateSha256: actual,
            stateBytes: decodedState.bytes,
            schemaVersion: manifestVersion,
            createdAt: createdAt,
            protocolVersion: protocolVersion,
            archiveKind: archiveKind,
            lightweight: protocolVersion == 8,
            bundledSongCount: songs?.included ?? 0,
            songCount: songs?.total ?? 0,
            missingSongCount: (songs?.total ?? 0) - (songs?.included ?? 0),
            externalImageCount: external,
            unresolvedImageCount: unresolved,
            albumSummary: albumSummary,
            previewOnlyCount: GeneratedImageSnapshot.previewCount(backup['tables'] as Map),
            missingAttachmentFiles: (manifest['missing_attachment_files'] as List? ?? const []).toSet().length,
            missingAlbumFiles: (manifest['missing_album_files'] as List? ?? const []).toSet().length,
          ),
          backup,
          target,
          songs: songs,
          stagedBytes: attachmentSize + albumSize + mediaSize + extraBytes + (songs?.installBytes ?? 0),
          portableBytes: portableSize,
          entries: seen.length + external - unresolved + derivedFiles,
        );
      }

      if (!allowLegacy) {
        throw const FormatException('这是旧版状态包；Nearby 自动顶号要求两台设备都使用 v0.26+。');
      }
      final sourceDeviceId = _settingFromBackup(backup, 'device_id').isEmpty
          ? 'legacy-unknown-device'
          : _settingFromBackup(backup, 'device_id');
      final legacyLineage = 'legacy-${actual.substring(0, 32)}';
      final createdAt = DateTime.tryParse(manifest['created_at'] as String? ?? '')?.toUtc() ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
      retainTarget = true;
      return _ValidatedSnapshot(
        SnapshotMetadata(
          snapshotId: 'legacy-$actual',
          lineageId: legacyLineage,
          sourceDeviceId: sourceDeviceId,
          sourceGeneration: 1,
          targetActivationGeneration: 2,
          stateSha256: actual,
          stateBytes: decodedState.bytes,
          schemaVersion: manifestVersion,
          createdAt: createdAt,
          protocolVersion: 1,
          archiveKind: SnapshotArchiveKind.takeover,
          legacy: true,
        ),
        backup,
        target,
        stagedBytes: attachmentSize + albumSize + mediaSize,
        portableBytes: portableSize,
        entries: seen.length,
      );
    } finally {
      if (archive != null) {
        try {
          await archive.clear();
        } catch (_) {}
      }
      if (input != null) {
        try {
          await input.close();
        } catch (_) {}
      }
      if (!retainTarget && await target.exists()) {
        await target.delete(recursive: true);
      }
    }
  }

  static void _normalizeArchiveStateDomains(
    Map<String, dynamic> backup,
    int protocolVersion,
  ) {
    final rawTables = backup['tables'];
    if (rawTables is! Map) {
      throw const FormatException('state.json 缺少数据表');
    }
    final tables = Map<String, dynamic>.from(rawTables);
    if (protocolVersion >= 6) {
      if (tables['media_blobs'] is! List) {
        throw const FormatException('v6 状态包缺少共享媒体表');
      }
    } else {
      tables['media_blobs'] = const <Object?>[];
      final attachments = tables['message_attachments'];
      if (attachments is List) {
        for (final raw in attachments) {
          if (raw is Map) raw['blob_id'] = '';
        }
      }
      final album = tables['companion_album_candidates'];
      if (album is List) {
        for (final raw in album) {
          if (raw is Map) raw['blob_id'] = '';
        }
      }
    }
    const completeArchiveTables = <String>[
      'autonomous_action_runs',
      'public_web_candidates',
      'companion_browser_visits',
      'companion_album_candidates',
    ];
    if (protocolVersion >= 4) {
      for (final table in completeArchiveTables) {
        if (tables[table] is! List) {
          throw FormatException('v4 状态包缺少完整状态表：$table');
        }
      }
    } else {
      // Protocol 1-3 never promised these domains. Clear them explicitly so a
      // target device cannot retain another relationship's local rows.
      for (final table in completeArchiveTables) {
        tables[table] = const <Object?>[];
      }
    }
    const personalityLearningTables = <String>[
      'personality_learning_candidates',
      'personality_learning_evidence',
    ];
    final schemaVersion = (backup['schema_version'] as num?)?.toInt() ?? 0;
    const interruptedTurnTable = 'interrupted_turn_displays';
    if (schemaVersion >= 48) {
      if (tables[interruptedTurnTable] is! List) {
        throw const FormatException('schema 48 状态包缺少中断回合显示表');
      }
    } else {
      tables[interruptedTurnTable] = const <Object?>[];
    }
    if (schemaVersion >= 42) {
      for (final table in personalityLearningTables) {
        if (tables[table] is! List) {
          throw FormatException('schema 42 状态包缺少人格学习表：$table');
        }
      }
    } else {
      // Schema 1-41 never promised the observation-only learning domain.
      // Import it as empty so an older complete archive cannot inherit rows
      // that already exist on the target device.
      for (final table in personalityLearningTables) {
        tables[table] = const <Object?>[];
      }
    }
    const personalityLearningRevisionTable =
        'personality_learning_evidence_revisions';
    if (schemaVersion >= 44) {
      if (tables[personalityLearningRevisionTable] is! List) {
        throw FormatException(
          'schema 44 状态包缺少人格学习审计表：$personalityLearningRevisionTable',
        );
      }
    } else {
      tables[personalityLearningRevisionTable] = const <Object?>[];
    }
    const selfExperienceTables = <String>[
      'self_review_candidates',
      'self_experiences',
      'desire_events',
    ];
    if (schemaVersion >= 43) {
      for (final table in selfExperienceTables) {
        if (tables[table] is! List) {
          throw FormatException('schema 43 状态包缺少自我体验表：$table');
        }
      }
    } else {
      // Schema 1-42 predates Phase 2A. Explicit empty lists prevent a restore
      // on an existing installation from retaining unrelated local evidence.
      for (final table in selfExperienceTables) {
        tables[table] = const <Object?>[];
      }
    }
    backup['tables'] = tables;
  }

  static Future<void> _validateAttachmentPayload({
    required Directory target,
    required Map<String, dynamic> manifest,
    required Map<String, dynamic> backup,
    required int protocolVersion,
    required int observedAttachmentBytes,
  }) async {
    final expected = _expectedAttachmentPaths(backup);
    if (protocolVersion < 3) {
      if (observedAttachmentBytes != 0 || expected.isNotEmpty) {
        throw const FormatException('旧版状态包不能包含图片附件');
      }
      return;
    }

    final rawHashes = manifest['attachment_files'];
    final rawMissing = manifest['missing_attachment_files'];
    if (rawHashes is! Map || rawMissing is! List) {
      throw const FormatException('状态包缺少图片附件清单');
    }
    final hashes = <String, String>{};
    for (final entry in rawHashes.entries) {
      final relative = MessageAttachmentStorage.requireSafeRelativePath(
        entry.key.toString(),
      );
      final digest = entry.value?.toString() ?? '';
      if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) {
        throw FormatException('图片附件校验值无效：$relative');
      }
      hashes[relative] = digest;
    }
    final missing = <String>{
      for (final item in rawMissing)
        MessageAttachmentStorage.requireSafeRelativePath(item.toString()),
    };
    final included = hashes.keys.toSet();
    final declared = included.union(missing);
    if (included.intersection(missing).isNotEmpty ||
        declared.length != expected.length ||
        !declared.containsAll(expected)) {
      throw const FormatException('图片附件清单与数据库记录不一致');
    }

    final attachmentDirectory = Directory(p.join(target.path, 'attachments'));
    final observed = <String>{};
    var actualBytes = 0;
    if (await attachmentDirectory.exists()) {
      await for (final entity in attachmentDirectory.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File) continue;
        final relative = MessageAttachmentStorage.requireSafeRelativePath(
          p.relative(entity.path, from: attachmentDirectory.path)
              .replaceAll('\\', '/'),
        );
        observed.add(relative);
        actualBytes += await entity.length();
        final digest = await sha256.bind(entity.openRead()).first;
        if (digest.toString() != hashes[relative]) {
          throw FormatException('图片附件 SHA-256 校验失败：$relative');
        }
      }
    }
    if (observed.length != included.length || !observed.containsAll(included)) {
      throw const FormatException('状态包中的图片文件与清单不一致');
    }
    final declaredBytes = (manifest['attachment_bytes'] as num?)?.toInt();
    if (actualBytes != observedAttachmentBytes || declaredBytes != actualBytes) {
      throw const FormatException('图片附件总大小与清单不一致');
    }
  }

  static Future<void> _validateAlbumPayload({
    required Directory target,
    required Map<String, dynamic> manifest,
    required Map<String, dynamic> backup,
    required int protocolVersion,
    required int observedAlbumBytes,
  }) async {
    final expected = _expectedAlbumPaths(backup);
    if (protocolVersion < 4) {
      if (observedAlbumBytes != 0 || expected.isNotEmpty) {
        throw const FormatException('旧版状态包不能包含私人相册图片');
      }
      return;
    }

    final rawHashes = manifest['album_files'];
    final rawMissing = manifest['missing_album_files'];
    if (rawHashes is! Map || rawMissing is! List) {
      throw const FormatException('状态包缺少私人相册文件清单');
    }
    final hashes = <String, String>{};
    for (final entry in rawHashes.entries) {
      final relative = CompanionAlbumStorage.requireSafeRelativePath(
        entry.key.toString(),
      );
      final digest = entry.value?.toString() ?? '';
      if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) {
        throw FormatException('私人相册校验值无效：$relative');
      }
      hashes[relative] = digest;
    }
    final missing = <String>{
      for (final item in rawMissing)
        CompanionAlbumStorage.requireSafeRelativePath(item.toString()),
    };
    final included = hashes.keys.toSet();
    final declared = included.union(missing);
    if (included.intersection(missing).isNotEmpty ||
        declared.length != expected.length ||
        !declared.containsAll(expected)) {
      throw const FormatException('私人相册文件清单与数据库记录不一致');
    }

    final albumDirectory = Directory(p.join(target.path, 'album'));
    final observed = <String>{};
    var actualBytes = 0;
    if (await albumDirectory.exists()) {
      await for (final entity in albumDirectory.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File) continue;
        final relative = CompanionAlbumStorage.requireSafeRelativePath(
          p.relative(entity.path, from: albumDirectory.path)
              .replaceAll('\\', '/'),
        );
        observed.add(relative);
        actualBytes += await entity.length();
        final digest = await sha256.bind(entity.openRead()).first;
        if (digest.toString() != hashes[relative]) {
          throw FormatException('私人相册 SHA-256 校验失败：$relative');
        }
      }
    }
    if (observed.length != included.length || !observed.containsAll(included)) {
      throw const FormatException('状态包中的私人相册文件与清单不一致');
    }
    final declaredBytes = (manifest['album_bytes'] as num?)?.toInt();
    if (actualBytes != observedAlbumBytes || declaredBytes != actualBytes) {
      throw const FormatException('私人相册总大小与清单不一致');
    }
  }

  static Future<void> _validateMediaPayload({
    required Directory target,
    required Map<String, dynamic> manifest,
    required Map<String, dynamic> backup,
    required int protocolVersion,
    required int observedMediaBytes,
  }) async {
    final expected = _expectedMediaPaths(backup);
    if (protocolVersion < 6) {
      if (observedMediaBytes != 0 || expected.isNotEmpty) {
        throw const FormatException('旧版状态包不能包含共享媒体');
      }
      return;
    }
    final rawHashes = manifest['media_files'];
    final rawMissing = manifest['missing_media_files'];
    if (rawHashes is! Map || rawMissing is! List) {
      throw const FormatException('状态包缺少共享媒体清单');
    }
    final hashes = <String, String>{};
    for (final entry in rawHashes.entries) {
      final relative = MediaBlobStorage.requireSafeRelativePath(
        entry.key.toString(),
      );
      final digest = entry.value?.toString() ?? '';
      if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) {
        throw FormatException('共享媒体校验值无效：$relative');
      }
      hashes[relative] = digest;
    }
    final missing = <String>{
      for (final item in rawMissing)
        MediaBlobStorage.requireSafeRelativePath(item.toString()),
    };
    final included = hashes.keys.toSet();
    final declared = included.union(missing);
    if (included.intersection(missing).isNotEmpty ||
        declared.length != expected.length ||
        !declared.containsAll(expected)) {
      throw const FormatException('共享媒体清单与数据库记录不一致');
    }
    final directory = Directory(p.join(target.path, 'media'));
    final observed = <String>{};
    var actualBytes = 0;
    if (await directory.exists()) {
      await for (final entity in directory.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File) continue;
        final relative = MediaBlobStorage.requireSafeRelativePath(
          p.relative(entity.path, from: directory.path).replaceAll('\\', '/'),
        );
        observed.add(relative);
        actualBytes += await entity.length();
        final digest = await sha256.bind(entity.openRead()).first;
        if (digest.toString() != hashes[relative]) {
          throw FormatException('共享媒体 SHA-256 校验失败：$relative');
        }
      }
    }
    if (observed.length != included.length || !observed.containsAll(included)) {
      throw const FormatException('状态包中的共享媒体文件与清单不一致');
    }
    final declaredBytes = (manifest['media_bytes'] as num?)?.toInt();
    if (actualBytes != observedMediaBytes || declaredBytes != actualBytes) {
      throw const FormatException('共享媒体总大小与清单不一致');
    }
    _repairMigratedPreviews(backup);
    _validateMediaReferences(backup, hashes);
  }

  // Old manual deduplication sometimes stored a freshly computed preview on
  // the owner even though the original already had a different one. Repair
  // that exact orphan pattern only in the detached snapshot. Never trust the
  // stale file or rewrite a source ZIP, the live DB or an original reference.
  static void _repairMigratedPreviews(Map<String, dynamic> state) {
    final completed = _settingFromBackup(state, 'media_storage_optimizer_last_completed_at');
    if ((int.tryParse(completed) ?? 0) <= 0) return;
    final tables = state['tables'];
    if (tables is! Map || tables['media_blobs'] is! List) return;
    final blobs = <String, Map>{};
    final used = <String>{};
    for (final row in (tables['media_blobs'] as List).whereType<Map>()) {
      final id = row['id'];
      if (id is String) blobs[id] = row;
      used.add("media/${row['thumbnail_path']}");
      used.add("media/${row['original_path']}");
    }
    final stale = RegExp(r'^media/thumbnails/([0-9a-f]{64})\.png$');
    const albumTable = 'companion_album_candidates';
    bool retained(Map row) =>
        row['lifecycle_state'] == 'saved' || row['lifecycle_state'] == 'soft_deleted';
    for (final name in ['message_attachments', albumTable]) {
      final rows = tables[name];
      if (rows is! List) continue;
      final album = name == albumTable;
      final occupied = <Object?>{
        if (album) for (final row in rows.whereType<Map>().where(retained)) row['content_sha256'],
      };
      List<Object?>? copy;
      for (var i = 0; i < rows.length; i++) {
        final row = rows[i];
        if (row is! Map || (album && !retained(row))) continue;
        final id = row['blob_id'];
        final blob = blobs[id];
        if (blob == null || id is! String || id != blob['original_sha256']) continue;
        final original = blob['original_path'];
        final preview = blob['thumbnail_path'];
        final hash = blob['thumbnail_sha256'];
        final old = row['thumbnail_path'];
        if (old is! String || used.contains(old) ||
            original is! String || !original.startsWith('originals/$id.') ||
            row['original_path'] != 'media/$original' ||
            (preview == original ? hash != id : preview != 'thumbnails/$hash.png')) continue;
        final match = stale.firstMatch(old);
        if (match == null) continue;
        if (album && (row['original_content_sha256'] != id ||
            row['content_sha256'] != match[1] || occupied.contains(hash))) continue;
        if (album) occupied.add(hash);
        copy ??= List<Object?>.of(rows);
        copy[i] = Map<String, Object?>.from(row)
          ..['thumbnail_path'] = 'media/$preview';
        if (album) (copy[i] as Map)['content_sha256'] = hash;
      }
      if (copy != null) tables[name] = copy;
    }
  }

  // Pre-584 island sources can have a 1000px PNG several times larger than
  // the original. Project both sides of those references in the exported
  // snapshot only. A different owner (including a normal user attachment)
  // keeps its original preview. SQL result rows are read-only.
  static void _compactIslandPreviews(Map tables) {
    List<Map> rows(String table) =>
        (tables[table] as List? ?? const []).cast<Map>();
    final albums = rows('companion_album_candidates');
    final attachments = rows('message_attachments');
    final owners = <String, List<Map>>{};
    final other = <String>{};
    final savedHashes = <String, Object?>{};
    void record(Map row, bool island) {
      final id = row['blob_id'];
      if (id is! String || id.isEmpty) return;
      if (island) {
        (owners[id] ??= []).add(row);
      } else {
        other.add(id);
      }
    }
    bool retained(Map row) => row['lifecycle_state'] == 'saved' ||
        row['lifecycle_state'] == 'soft_deleted';
    for (final row in albums) {
      if (!retained(row)) continue;
      savedHashes[row['content_sha256'] as String? ?? ''] = row['blob_id'];
      record(row, row['source_kind'] == 'fishbowl_photo');
    }
    for (final row in attachments) {
      final source = row['source'];
      record(row, source is String &&
          source.startsWith('assistant_album_image:island-'));
    }
    if (owners.isEmpty) return;
    for (final row in rows(CedarMediaSchema.table)) {
      record(row, false);
    }
    for (final row in rows('settings')) {
      if (row['key'] == RoomBackgroundConfig.blobKey ||
          row['key'].toString().startsWith('room_art_media:')) {
        other.add(row['value'].toString());
      }
    }
    final blobs = rows('media_blobs');
    final compact = <String>{};
    for (final blob in blobs) {
      final id = blob['id'];
      final refs = owners[id];
      if (refs == null || other.contains(id) ||
          (savedHashes.containsKey(id) && savedHashes[id] != id) ||
          blob['original_path'] == blob['thumbnail_path']) continue;
      if (refs.every((row) =>
          row['original_path'] == 'media/${blob['original_path']}' &&
          row['thumbnail_path'] == 'media/${blob['thumbnail_path']}')) {
        compact.add(id as String);
      }
    }
    if (compact.isEmpty) return;
    tables['media_blobs'] = [
      for (final blob in blobs)
        if (compact.contains(blob['id'])) {
          ...blob,
          'thumbnail_path': blob['original_path'],
          'thumbnail_sha256': blob['original_sha256'],
          'thumbnail_byte_size': 0,
        } else blob,
    ];
    for (final name in ['message_attachments', 'companion_album_candidates']) {
      tables[name] = [
        for (final row in rows(name))
          if (compact.contains(row['blob_id']) &&
              (name == 'message_attachments' || retained(row))) {
            ...row,
            'thumbnail_path': row['original_path'],
            if (name == 'companion_album_candidates')
              'content_sha256': row['blob_id'],
          } else row,
      ];
    }
  }

  static void _validateMediaReferences(
    Map<String, dynamic> backup,
    Map<String, String> hashes,
  ) {
    final tables = backup['tables'];
    if (tables is! Map) throw const FormatException('state.json 缺少数据表');
    final blobRows = tables['media_blobs'];
    if (blobRows is! List) throw const FormatException('共享媒体表无效');
    final blobs = <String, Map>{};
    for (final raw in blobRows) {
      if (raw is! Map) throw const FormatException('共享媒体数据库记录无效');
      final id = raw['id']?.toString() ?? '';
      final originalSha = raw['original_sha256']?.toString() ?? '';
      final thumbnailSha = raw['thumbnail_sha256']?.toString() ?? '';
      final original = MediaBlobStorage.requireSafeRelativePath(
        raw['original_path']?.toString() ?? '',
      );
      final thumbnail = MediaBlobStorage.requireSafeRelativePath(
        raw['thumbnail_path']?.toString() ?? '',
      );
      if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(id) ||
          originalSha != id ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(thumbnailSha) ||
          hashes[original] != originalSha ||
          hashes[thumbnail] != thumbnailSha ||
          blobs.containsKey(id)) {
        throw const FormatException('共享媒体来源或哈希绑定无效');
      }
      blobs[id] = raw;
    }

    final background = RoomBackgroundConfig.decode(
        _settingFromBackup(backup, RoomBackgroundConfig.settingKey));
    final backgroundId = _settingFromBackup(backup, RoomBackgroundConfig.blobKey);
    if (background.mode == 'custom') {
      final blob = blobs[backgroundId];
      if (blob == null || (blob['width'] as num? ?? 0) <= 0 ||
          (blob['height'] as num? ?? 0) <= 0) {
        throw const FormatException('沉浸背景缺少对应图片');
      }
    } else if (backgroundId.isNotEmpty) {
      throw const FormatException('沉浸背景引用与显示设置不一致');
    }

    void validateOwnerRows(String tableName, {required bool album}) {
      final rows = tables[tableName];
      if (rows is! List) throw FormatException('$tableName 表无效');
      for (final raw in rows) {
        if (raw is! Map) throw FormatException('$tableName 记录无效');
        final id = raw['blob_id']?.toString() ?? '';
        if (id.isEmpty) {
          final original = raw['original_path']?.toString() ?? '';
          final thumbnail = raw['thumbnail_path']?.toString() ?? '';
          if (MediaBlobStorage.isMediaReference(original) ||
              MediaBlobStorage.isMediaReference(thumbnail)) {
            throw FormatException('$tableName 缺少共享媒体来源标识');
          }
          continue;
        }
        if (album) {
          final lifecycle = raw['lifecycle_state']?.toString() ?? '';
          if (lifecycle != 'saved' && lifecycle != 'soft_deleted') continue;
        }
        final blob = blobs[id];
        if (blob == null ||
            raw['original_path']?.toString() !=
                MediaBlobStorage.toReferencePath(
                  blob['original_path']?.toString() ?? '',
                ) ||
            raw['thumbnail_path']?.toString() !=
                MediaBlobStorage.toReferencePath(
                  blob['thumbnail_path']?.toString() ?? '',
                )) {
          throw FormatException('$tableName 的共享媒体引用无效');
        }
      }
    }

    validateOwnerRows('message_attachments', album: false);
    validateOwnerRows('companion_album_candidates', album: true);
    CedarMediaSchema.validate(tables,version:(backup['schema_version'] as num?)?.toInt()??0);
  }

  static Set<String> _expectedAttachmentPaths(Map<String, dynamic> backup) {
    final tables = backup['tables'];
    if (tables is! Map) return const <String>{};
    final rows = tables['message_attachments'];
    if (rows is! List) return const <String>{};
    final result = <String>{};
    for (final raw in rows) {
      if (raw is! Map) throw const FormatException('图片附件数据库记录无效');
      for (final key in const ['original_path', 'thumbnail_path']) {
        final value = raw[key]?.toString() ?? '';
        if (MediaBlobStorage.isMediaReference(value)) continue;
        result.add(MessageAttachmentStorage.requireSafeRelativePath(value));
      }
    }
    return result;
  }

  static Set<String> _expectedAlbumPaths(Map<String, dynamic> backup) {
    final tables = backup['tables'];
    if (tables is! Map) return const <String>{};
    final rows = tables['companion_album_candidates'];
    if (rows is! List) return const <String>{};
    final result = <String>{};
    for (final raw in rows) {
      if (raw is! Map) throw const FormatException('私人相册数据库记录无效');
      final lifecycle = raw['lifecycle_state']?.toString() ?? '';
      final nsfw = (raw['nsfw'] as num?)?.toInt() ?? 0;
      if ((lifecycle == 'saved' || lifecycle == 'soft_deleted') && nsfw == 0) {
        for (final key in const <String>['thumbnail_path', 'original_path']) {
          final value = raw[key]?.toString() ?? '';
          if (value.isNotEmpty && !MediaBlobStorage.isMediaReference(value)) {
            result.add(CompanionAlbumStorage.requireSafeRelativePath(value));
          }
        }
      }
    }
    return result;
  }

  static Set<String> _expectedMediaPaths(Map<String, dynamic> backup) {
    final tables = backup['tables'];
    if (tables is! Map) return const <String>{};
    final rows = tables['media_blobs'];
    if (rows is! List) return const <String>{};
    final result = <String>{};
    for (final raw in rows) {
      if (raw is! Map) throw const FormatException('共享媒体数据库记录无效');
      for (final key in const <String>['original_path', 'thumbnail_path']) {
        final value = raw[key]?.toString() ?? '';
        result.add(MediaBlobStorage.requireSafeRelativePath(value));
      }
    }
    return result;
  }

  static String _settingFromBackup(Map<String, dynamic> backup, String key) {
    final tables = backup['tables'];
    if (tables is! Map) return '';
    final rows = tables['settings'];
    if (rows is! List) return '';
    for (final raw in rows) {
      if (raw is! Map) continue;
      if (raw['key'] == key) return raw['value']?.toString() ?? '';
    }
    return '';
  }

  static void _normalizeBackupRuntimeSettings(Map<String, Object?> backup) {
    final rawTables = backup['tables'];
    if (rawTables is! Map) {
      throw const FormatException('普通备份缺少 settings 表。');
    }
    final rows = rawTables['settings'];
    if (rows is! List) {
      throw const FormatException('普通备份缺少 settings 表。');
    }
    final replacements = <String, String>{
      ..._restoredRuntimeSettings,
      'active_brain': '1',
      'recovery_orchestrator_state': 'idle',
      'recovery_orchestrator_last_wake_reason': 'backup_export',
    };
    // Keep the pending envelope until import can check its committed receipt.
    // Import consumes it in the database transaction: accepted-but-not-active
    // work gets a zero-duration report; an uncommitted stage grants nothing.
    // Runtime leases/grants are still normalized, and the import override
    // below still clears pending rather than restoring execution authority.
    replacements.remove('cedar_timed_play_pending_v1');
    final normalizedRows = <Map<String, Object?>>[];
    final seen = <String>{};
    for (final raw in rows) {
      if (raw is! Map) continue;
      final row = Map<String, Object?>.from(raw);
      final key = row['key']?.toString() ?? '';
      final value = replacements[key];
      if (value != null) {
        row['value'] = value;
        seen.add(key);
      }
      normalizedRows.add(row);
    }
    for (final entry in replacements.entries) {
      if (seen.contains(entry.key)) continue;
      normalizedRows.add(<String, Object?>{
        'key': entry.key,
        'value': entry.value,
      });
    }
    rawTables['settings'] = normalizedRows;
  }

  static const Map<String, String> _restoredRuntimeSettings = <String, String>{
    'snapshot_recovery_pending_v1': '',
    'snapshot_restore_commit_v1': '',
    'snapshot_restore_lease_v1': '0',
    'shared_media_files_lease_v1': '0',
    'runtime_state_epoch_v1': '',
    'immersive_room_lease': '0',
    'transfer_lock': '0',
    'transfer_lock_owner': '',
    'pending_outbound_snapshot_id': '',
    'pending_outbound_generation': '0',
    'pending_import_snapshot_id': '',
    'pending_import_lineage_id': '',
    'pending_import_source_device_id': '',
    'pending_import_generation': '0',
    'pending_import_state_sha256': '',
    'proactive_lease_until': '0',
    'memory_maintenance_lease_until': '0',
    'relationship_assimilation_lease_until': '0',
    'deferred_followup_lease_until': '0',
    'self_drive_lease_until': '0',
    'companion_wish_review_lease_until': '0',
    'deep_reflection_prepare_lease_until': '0',
    'thought_lifecycle_lease_until': '0',
    'thought_consolidation_lease_until': '0',
    'ai_self_reflection_lease_until': '0',
    'conversation_summary_lease_until': '0',
    'long_running_maintenance_lease': '0',
    'post_turn_memory_lease': '0',
    'chat_turn_lease': '0',
    'cedar_toy_action_lease_until': '0',
    'cedar_toy_play_session_v1': '',
        'cedar_timed_play_pending_v1': '',
    'cedar_timed_play_task_lease_v1': '0',
    'cedar_game_attitude_route_signal': 'none',
    'cedar_toy_execution_fence_v1': 'restored',
    'recovery_orchestrator_lease_until': '0',
        'calendar_reminder_followup_lease_until': '0',
        'immersive_archive_lease_until': '0',
        'model_dialogue_archive_lease_until': '0',
        'simulated_phone_refresh_lease_until': '0',
        'simulated_phone_media_lease_until': '0',
    'recovery_orchestrator_last_started_at': '0',
    'recovery_orchestrator_last_completed_at': '0',
    'recovery_orchestrator_cycle_count': '0',
    'recovery_orchestrator_last_proactive_reason': '',
    'recovery_orchestrator_next_wake_at': '0',
    'recovery_orchestrator_next_heartbeat_at': '0',
    'recovery_orchestrator_last_error': '',
    'last_perception_capture_at': '0',
    'last_perception_summary': '',
    'last_long_usage_thought_at': '0',
    'last_long_usage_package': '',
    'last_accessibility_thought_text': '',
    'last_accessibility_thought_at': '0',
  };
}
