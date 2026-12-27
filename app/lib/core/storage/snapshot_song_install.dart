import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// A rollback can revisit old takes, so never swap out the user's entire song
/// directory. Only newly installed, validated files belong to this transaction.
/// A missing staged file and an existing stage directory prove a rename ran.
class SnapshotSongInstall {
  SnapshotSongInstall._(this.support, this.id, this.pending);
  final Directory support;
  final String id;
  final Map<String, String> pending;
  Directory get _stage => Directory(p.join(support.path, '.song_import_$id.staged'));
  Directory get _live => Directory(p.join(support.path, 'singing', 'songs'));
  static const _uuid = r'[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}';
  static final _take = RegExp('^$_uuid[.]$_uuid' r'\.wav$');
  static final _digest = RegExp(r'^[a-f0-9]{64}$');
  static final _token = RegExp('^$_uuid\$');
  static final scratchName = RegExp('^[.]song_import_$_uuid' r'\.staged$');

  static Future<FileSystemEntityType> _type(String path) =>
      FileSystemEntity.type(path, followLinks: false);
  static Future<void> checkRoot(Directory support) async {
    for (final name in ['singing', 'singing/songs']) {
      final type = await _type(p.join(support.path, name));
      if (type != FileSystemEntityType.directory && type != FileSystemEntityType.notFound) {
        throw const FileSystemException('本地录音目录异常');
      }
    }
  }

  static Future<String> _hash(File f) async =>
      (await sha256.bind(f.openRead()).first).toString();

  void _validate() {
    if (!_token.hasMatch(id) || pending.entries.any((e) =>
        !_take.hasMatch(e.key) || !_digest.hasMatch(e.value))) {
      throw const FormatException('录音恢复记录无效');
    }
  }

  static Future<SnapshotSongInstall?> prepare(Directory support, String id,
      Directory source, Map<String, String> requested) async {
    await checkRoot(support);
    final plan = SnapshotSongInstall._(support, id, Map.of(requested));
    plan._validate();
    if (await _type(plan._stage.path) != FileSystemEntityType.notFound) {
      throw const FileSystemException('录音暂存目录冲突');
    }
    try {
      for (final entry in requested.entries) {
        final target = File(p.join(plan._live.path, entry.key));
        final type = await _type(target.path);
        if (type != FileSystemEntityType.notFound) {
          if (type != FileSystemEntityType.file || await _hash(target) != entry.value) {
            throw const FileSystemException('本机存在同一录音的不同文件，已停止恢复以保留原件');
          }
          plan.pending.remove(entry.key);
          continue;
        }
        await plan._stage.create(recursive: true);
        final file = await File(p.join(source.path, '${entry.value}.wav'))
            .copy(p.join(plan._stage.path, entry.key));
        if (await _hash(file) != entry.value) {
          throw const FileSystemException('录音暂存校验失败');
        }
      }
      return plan.pending.isEmpty ? null : plan;
    } catch (_) {
      await plan.discard();
      rethrow;
    }
  }

  Future<void> activate() async {
    await checkRoot(support);
    await _live.create(recursive: true);
    for (final name in pending.keys) {
      final dest = p.join(_live.path, name);
      if (await _type(dest) != FileSystemEntityType.notFound) {
        throw const FileSystemException('录音目录已变化，请重新恢复');
      }
      await File(p.join(_stage.path, name)).rename(dest);
    }
  }

  Future<void> discard() async {
    if (await _type(_stage.path) == FileSystemEntityType.directory) {
      await _stage.delete(recursive: true);
    }
  }

  static Future<void> recover(Directory support, Map record, bool committed) async {
    if (!record.containsKey('new_songs')) return;
    final plan = SnapshotSongInstall._(support, record['id'] as String,
        Map<String, String>.from(record['new_songs'] as Map));
    plan._validate();
    if (await _type(plan._stage.path) != FileSystemEntityType.directory) return;
    if (!committed) {
      await checkRoot(support);
      for (final e in plan.pending.entries) {
        if (await _type(p.join(plan._stage.path, e.key)) != FileSystemEntityType.notFound) continue;
        final target = File(p.join(plan._live.path, e.key));
        if (await _type(target.path) == FileSystemEntityType.file &&
            await _hash(target) == e.value) {
          await target.delete();
        }
      }
    }
    await plan.discard();
  }
}
