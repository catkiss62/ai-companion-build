import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../../features/singing/singing_service.dart';
import '../storage/snapshot_song_install.dart';
import 'snapshot_archive_limits.dart';
import 'snapshot_space_guard.dart';

/// A take belongs to an immutable (request, attempt) pair. The archive never
/// supplies an absolute path. Store identical WAVs once, even for several cards.
class SongSnapshot {
  static const indexKey = 'song_files_v1';
  static const _prefix = 'singing_record_v1:';
  static final _entry = RegExp(r'^songs/([0-9a-f]{64})\.wav$');
  static const maxTake = 256 * 1024 * 1024;
  static String archiveName(String digest) => 'songs/$digest.wav';

  final sizes = <String, int>{};
  final _records = <String, SingingJob>{};
  final _bundled = <String>{};
  int total = 0;
  int verified = 0;
  int bytes = 0;
  int installBytes = 0;
  int get included => _bundled.length;
  bool contains(Object? key) => _bundled.contains(key);

  static String checkedName(String path, int bytes) {
    final match = _entry.firstMatch(path);
    if (match == null || match.end != path.length || bytes < 46 || bytes > maxTake) {
      throw const FormatException('歌曲附件名称或大小无效');
    }
    return match.group(1)!;
  }

  static Future<Directory> _root() async {
    final support = await getApplicationSupportDirectory();
    await SnapshotSongInstall.checkRoot(support);
    return Directory(p.join(support.path, 'singing', 'songs'));
  }

  // Keep old, unparseable cards intact. Never trust a path from a settings row.
  Future<void> _readRecords(Map tables, {bool upgrade = false}) async {
    final rows = tables['settings'] as List;
    Directory? root;
    List? updated;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      if (row is! Map) continue;
      final key = row['key'];
      if (key is! String || !key.startsWith(_prefix)) continue;
      root ??= await _root();
      SingingJob? card;
      Map<String, dynamic> data;
      try {
        data = jsonDecode(row['value'] as String) as Map<String, dynamic>;
        if (data['status'] != 'completed') continue;
        card = SingingJob.fromMap(data, root.path);
      } catch (_) {
        total++;
        continue;
      }
      total++;
      if (card == null || key != '$_prefix${card.id}' || _records.containsKey(key)) {
        continue;
      }
      if (upgrade && card.outputSha256.isEmpty) {
        final take = File(card.outputPath);
        if (await _valid(take, card)) {
          // Older versions have no digest. Derive it from this exact private
          // take, never from a title in Downloads. Only update the export.
          final sha = (await sha256.bind(take.openRead()).first).toString();
          card = card.update(outputSha256: sha);
          updated ??= List.of(rows);
          updated[i] = {...row, 'value': jsonEncode({...data, 'outputSha256': sha})};
        }
      }
      if (card.hasRecordingKey) _records[key] = card;
    }
    if (updated != null) tables['settings'] = updated;
  }

  static Future<bool> _valid(File file, SingingJob job, {bool digest = true}) async {
    if (await FileSystemEntity.type(file.path, followLinks: false) != FileSystemEntityType.file ||
        await file.length() > maxTake) return false;
    return await SingingService.recordingDuration(
      file, job, verifyDigest: digest, refreshDigest: digest,
    ) != null;
  }

  Future<void> export(Map<String, dynamic> backup, Directory work,
      SnapshotSpaceGuard space, SnapshotArchiveLimits limits,
      {required bool lightweight}) async {
    await _readRecords(backup['tables'] as Map, upgrade: true);
    final library = <String, bool>{};
    for (final entry in _records.entries) {
      final card = entry.value;
      final hash = card.outputSha256;
      final inLibrary = library[hash] ??= await SongLibrary.verifyForBackup(card);
      if (inLibrary) verified++;
      if (lightweight) continue;
      final target = File(p.join(work.path, archiveName(hash)));
      if (!sizes.containsKey(hash)) {
        final local = File(card.outputPath);
        File? scratch;
        try {
          File source = local;
          if (!await _valid(source, card)) {
            if (!inLibrary) continue;
            await local.parent.create(recursive: true);
            scratch = File('${local.path}.${const Uuid().v4()}.local');
            if (!await SongLibrary.copyForBackup(card, scratch) ||
                !await _valid(scratch, card)) continue;
            source = scratch;
          }
          final size = await source.length();
          if (bytes + size > limits.maxBundledFileBytes) {
            throw const FormatException('歌曲总量超出完整存档上限，请使用轻量备份并保留歌曲库');
          }
          await space.requireRoom('打包录音', size, files: 1);
          await target.parent.create(recursive: true);
          await source.copy(target.path);
          if (!await _valid(target, card) || await target.length() != size) {
            throw const FileSystemException('录音在备份中发生变化，请重试');
          }
          sizes[hash] = size;
          bytes += size;
        } finally {
          if (scratch != null && await scratch.exists()) await scratch.delete();
        }
      }
    }
    if (sizes.isNotEmpty) {
      backup[indexKey] = sizes;
      await _match(work, limits);
    }
  }

  Future<void> _match(Directory work, SnapshotArchiveLimits limits) async {
    final seen = <String>{};
    for (final entry in _records.entries) {
      final job = entry.value;
      final hash = job.outputSha256;
      final size = sizes[hash];
      if (size == null) continue;
      installBytes += size;
      if (installBytes > limits.maxBundledFileBytes) {
        throw const FormatException('还原录音所需空间超出存档限制');
      }
      final wav = File(p.join(work.path, archiveName(hash)));
      if (await wav.length() != size ||
          !await _valid(wav, job, digest: seen.add(hash))) {
        throw const FormatException('录音与存档中的校验信息或时长不匹配');
      }
      _bundled.add(entry.key);
    }
    if (seen.length != sizes.length) {
      throw const FormatException('存档存在无对应歌曲记录的录音');
    }
  }

  Future<void> validate(Map backup, Map manifest, Map<String, int> found,
      Directory work, SnapshotArchiveLimits limits) async {
    final index = backup[indexKey];
    if (index is! Map || index.isEmpty || index.length != found.length) {
      throw const FormatException('完整存档歌曲清单与文件数量不匹配');
    }
    for (final item in found.entries) {
      if (index[item.key] is! int || index[item.key] != item.value) {
        throw const FormatException('完整存档歌曲清单与文件大小不匹配');
      }
      sizes[item.key] = item.value;
      bytes += item.value;
    }
    if (manifest['song_bytes'] is! int || manifest['song_bytes'] != bytes) {
      throw const FormatException('完整存档的歌曲总量不匹配');
    }
    await _readRecords(backup['tables'] as Map);
    await _match(work, limits);
    backup.remove(indexKey);
  }

  Future<SnapshotSongInstall?> prepare(Directory work, String transactionId) async {
    if (_bundled.isEmpty) return null;
    return SnapshotSongInstall.prepare(
      await getApplicationSupportDirectory(), transactionId,
      Directory(p.join(work.path, 'songs')),
      {for (final k in _bundled)
        p.basename(_records[k]!.outputPath): _records[k]!.outputSha256},
    );
  }
}
