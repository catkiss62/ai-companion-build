import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'singing_models.dart';
import 'song_source.dart';

/// Only a verified, completely downloaded recording may seed the native stages.
/// Names are derived from local identities; paths in receipts are never followed.
class SingingCheckpointStore {
  SingingCheckpointStore(
    this.root, {
    this.ttl = const Duration(hours: 24),
    this.maxJobs = 2,
    this.maxBytes = 512 * 1024 * 1024,
  });
  final Directory root;
  final Duration ttl;
  final int maxJobs, maxBytes;
  static const reserveBytes = 256 * 1024 * 1024;

  static String _digest(List<Object?> values) =>
      sha256.convert(utf8.encode(jsonEncode(values))).toString();

  static String key(SingingJob job) => _digest([
    'source-v1',
    job.id,
    job.scope,
    for (final key in job.executionIdentity.keys.toList()..sort())
      [key, job.executionIdentity[key]],
    job.modelIdentity,
    job.title,
    job.requestedArtist,
    job.sourceLink,
    job.selectedTitle,
    job.selectedArtist,
    job.selectedLink,
    job.allowMuxed,
    job.aCappella,
    job.pitchMode,
  ]);

  Directory directory(SingingJob job) => Directory('${root.path}/${key(job)}');
  Future<void> invalidate(SingingJob job) async {
    final receipt = File('${directory(job).path}/source.json');
    if (await receipt.exists()) await receipt.delete();
  }

  Future<void> forget(SingingJob job) => _remove(directory(job));

  Future<({SongRecording track, String hash})?> read(SingingJob job) async {
    final dir = directory(job);
    final manifest = File('${dir.path}/source.json');
    final file = File('${dir.path}/source.audio');
    try {
      if (await FileSystemEntity.type(manifest.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await FileSystemEntity.type(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await manifest.length() > 65536 ||
          DateTime.now().difference(await manifest.lastModified()) >= ttl) {
        return null;
      }
      final meta = jsonDecode(await manifest.readAsString());
      if (meta is! Map ||
          meta['v'] != 1 ||
          meta['owner'] != key(job) ||
          meta['bytes'] is! int ||
          meta['bytes'] <= 0 ||
          await file.length() != meta['bytes'] ||
          meta['hash'] is! String ||
          meta['title'] is! String ||
          meta['artist'] is! String ||
          meta['provider'] is! String ||
          meta['pageUrl'] is! String ||
          (job.pageUrl.isNotEmpty && job.pageUrl != meta['pageUrl'])) {
        return null;
      }
      final hash = (await sha256.bind(file.openRead()).first).toString();
      if (hash != meta['hash']) return null;
      await manifest.setLastModified(DateTime.now());
      final track = SongRecording(
        file: file,
        title: meta['title'],
        artist: meta['artist'],
        provider: meta['provider'],
        pageUrl: meta['pageUrl'],
        durationMs: meta['durationMs'] is int ? meta['durationMs'] : null,
      );
      return (track: track, hash: hash);
    } on FormatException {
      return null;
    } on FileSystemException {
      return null;
    }
  }

  Future<({SongRecording track, String hash})> publish(
    SingingJob job,
    SongRecording downloaded,
  ) async {
    final dir = directory(job);
    // The caller has drained the previous worker. A bad receipt also invalidates
    // derived native stages, even when the next provider returns the same title.
    await forget(job);
    await dir.create(recursive: true);
    final file = File('${dir.path}/source.audio');
    final bytes = await downloaded.file.length();
    if (bytes <= 0) throw const FormatException('没有可用的完整参考音频');
    final hash = (await sha256.bind(downloaded.file.openRead()).first)
        .toString();
    await downloaded.file.rename(file.path);
    final part = File('${dir.path}/source.pending');
    await part.writeAsString(
      jsonEncode({
        'v': 1,
        'owner': key(job),
        'hash': hash,
        'bytes': bytes,
        'title': downloaded.title,
        'artist': downloaded.artist,
        'provider': downloaded.provider,
        'pageUrl': downloaded.pageUrl,
        'durationMs': downloaded.durationMs,
      }),
      flush: true,
    );
    await part.rename('${dir.path}/source.json');
    return (
      track: SongRecording(
        file: file,
        title: downloaded.title,
        artist: downloaded.artist,
        provider: downloaded.provider,
        pageUrl: downloaded.pageUrl,
        durationMs: downloaded.durationMs,
      ),
      hash: hash,
    );
  }

  Future<Directory> nativeDirectory(SingingJob job, String hash) async {
    final base = Directory('${directory(job).path}/native');
    await base.create(recursive: true);
    final key = _digest([
      'render-v1',
      hash,
      job.segmentMode,
      job.segmentStartMs,
      job.segmentEndMs,
      job.aCappella,
      job.pitchMode,
    ]);
    final dir = Directory('${base.path}/$key');
    await for (final entry in base.list(followLinks: false)) {
      if (entry.path != dir.path) await _remove(entry);
    }
    await dir.create(recursive: true);
    return dir;
  }

  /// Discard invalid owners first, then oldest idle jobs until both limits and
  /// the optional free-space reserve are met. Never reap the running job.
  Future<Duration?> sweep(
    Set<String> live, {
    String? active,
    int? availableBytes,
  }) async {
    if (!await root.exists()) return null;
    final idle = <({Directory directory, DateTime updated, int bytes})>[];
    int count = 0, bytes = 0;
    final now = DateTime.now();
    await for (final item in root.list(followLinks: false)) {
      final name = item.path.split(Platform.pathSeparator).last;
      if (name == active && item is Directory) {
        count++;
        bytes += await _treeBytes(item);
        continue;
      }
      if (item is! Directory || !live.contains(name)) {
        await _remove(item);
        continue;
      }
      try {
        final manifest = File('${item.path}/source.json');
        final updated = await manifest.lastModified();
        if (now.difference(updated) >= ttl) {
          await _remove(item);
          continue;
        }
        final size = await _treeBytes(item);
        idle.add((directory: item, updated: updated, bytes: size));
        bytes += size;
        count++;
      } on FileSystemException {
        await _remove(item);
      }
    }
    idle.sort((a, b) => a.updated.compareTo(b.updated));
    var free = availableBytes ?? 0;
    final knownSpace = availableBytes != null && availableBytes >= 0;
    for (final item in idle) {
      if (count <= maxJobs &&
          bytes <= maxBytes &&
          (!knownSpace || free >= reserveBytes)) {
        return item.updated.add(ttl).difference(now);
      }
      await _remove(item.directory);
      bytes -= item.bytes;
      count--;
      free += item.bytes;
    }
    return null;
  }

  static Future<int> _treeBytes(Directory dir) async {
    var size = 0;
    await for (final entry in dir.list(recursive: true, followLinks: false)) {
      if (entry is File) size += await entry.length();
    }
    return size;
  }

  static Future<void> _remove(FileSystemEntity entry) async {
    try {
      if (await entry.exists()) await entry.delete(recursive: true);
    } on FileSystemException {
      // Android can reclaim cache concurrently. Reconcile leftovers on next use.
    }
  }
}
