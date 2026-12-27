import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'snapshot_directory_swap.dart';
import 'snapshot_song_install.dart';

/// Private write-ahead record. Never included in an exported state bundle.
/// SQLite's transaction marker decides rollback versus completion on restart.
class SnapshotRestoreJournal {
  SnapshotRestoreJournal(this.directory);
  final Directory directory;
  File get file => File(p.join(directory.path, 'snapshot_restore_v1.json'));

  Future<Map<String, dynamic>?> read() async {
    if (!await file.exists()) return null;
    if (await file.length() > 1024 * 1024) {
      throw const FormatException('恢复日志大小异常，已保留现场');
    }
    final record = Map<String, dynamic>.from(jsonDecode(await file.readAsString()) as Map);
    if (record['version'] != 1 || record['id'] is! String ||
        !RegExp(r'^[a-zA-Z0-9_-]{1,100}$').hasMatch(record['id']) ||
        record['swaps'] is! List) {
      throw const FormatException('恢复日志格式异常，已保留现场');
    }
    return record;
  }

  // Called under SharedMediaLock after verifying there is no pending restore.
  // These three target names and UUID/microsecond tokens are created by the
  // snapshot preparers. Never follow links or touch live/previous directories.
  static final _mediaStage = RegExp(
    r'^\.(chat_attachments|companion_album|media_blobs)\.snapshot-'
    r'[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}_\d{15,17}\.staged$',
  );
  static final _checked = <String>{};
  Future<void> cleanAbandonedMediaStages() async {
    if (_checked.contains(directory.path) || !await directory.exists()) return;
    try {
      await for (final item in directory.list(followLinks: false)) {
        if (item is! Directory) continue;
        if (SnapshotSongInstall.scratchName.hasMatch(p.basename(item.path))) {
          await item.delete(recursive: true);
          continue;
        }
        if (!_mediaStage.hasMatch(p.basename(item.path))) continue;
        final previous = p.setExtension(item.path, '.previous');
        if (await FileSystemEntity.type(previous, followLinks: false) != FileSystemEntityType.notFound) continue;
        await item.delete(recursive: true);
      }
      _checked.add(directory.path);
    } on FileSystemException {
      // Cleanup is optional. Retry at the next recovery entry if storage was busy.
    }
  }

  Future<void> write(Map<String, dynamic> record) async {
    if (await file.exists()) throw StateError('上次恢复尚未完成');
    await directory.create(recursive: true);
    final temporary = File('${file.path}.writing');
    final bytes = utf8.encode(jsonEncode(record));
    // A journal must always fit the recovery reader before any rename starts.
    if (bytes.length > 1024 * 1024) {
      throw const FormatException('恢复项目过多，请保留本机资源后重试');
    }
    await temporary.writeAsBytes(bytes, flush: true);
    await temporary.rename(file.path);
  }

  Future<void> recoverDirectories(Map<String, dynamic> record, {
    required bool committed,
  }) async {
    await SnapshotSongInstall.recover(directory, record, committed);
    final swaps = (record['swaps'] as List).cast<Map>();
    for (final raw in committed ? swaps : swaps.reversed) {
      await PreparedDirectorySwap.recover(Map<String, dynamic>.from(raw),
          committed: committed);
    }
  }

  Future<void> clear() async {
    if (await file.exists()) await file.delete();
  }
}
