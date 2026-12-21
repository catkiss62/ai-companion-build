import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../database/app_database.dart';
import '../database/brain_work_fence.dart';

/// Ordinary recall owns only ordinary-<SHA256>.sqlite in the app cache.
/// The foreground and background Flutter engines share a native process but
/// not Dart statics. Pin each open independently, including time spent waiting
/// for a remote embedding. A timeout never invalidates a live reader.
class OriginalIndexLease {
  OriginalIndexLease._(this.db, this.fence, this.path, this._pin, this._owner);
  final AppDatabase db;
  final BrainWorkFence fence;
  final String path;
  final File _pin;
  final RandomAccessFile _owner;
  static final _name = RegExp(r'^ordinary-[0-9a-f]{64}\.sqlite$');
  static final _reader = RegExp(r'^(\d+)-[0-9a-f-]{36}$');
  static String? _lastPath;

  static Future<OriginalIndexLease?> acquire(
    AppDatabase db, BrainWorkFence fence, String cachePath,
  ) async {
    final path = p.normalize(cachePath);
    if (!_name.hasMatch(p.basename(path))) return null;
    final dir = Directory('$path.readers');
    final pin = File(p.join(dir.path, '$pid-${const Uuid().v4()}'));
    // Serialize opening and eviction through the same source transaction.
    // An old worker cannot reopen a retired index after a restore.
    return db.readSourceSnapshot<OriginalIndexLease>(
      workFence: fence,
      read: (_) async {
        if (await FileSystemEntity.isLink(dir.path)) {
          throw const FileSystemException('Unsafe index directory');
        }
        await dir.create();
        await pin.create(exclusive: true);
        RandomAccessFile? owner;
        try {
          owner = await pin.open(mode: FileMode.append);
          await owner.lock(FileLock.exclusive);
          return OriginalIndexLease._(db, fence, path, pin, owner);
        } catch (_) {
          await owner?.close();
          await pin.delete();
          rethrow;
        }
      },
    );
  }

  Future<void> release({bool discard = false}) async {
    try {
      await _owner.close();
      await _pin.delete();
      if (discard) {
        await _retire(path);
        return;
      }
      if (_lastPath == path) return;
      // Scan only on first use or a change of generation/model/reset. Keep
      // listing the cache root outside the database lock. Retry any busy
      // generations on the next search, and cap the work per turn.
      var complete = true;
      final candidates = <String>[];
      await for (final file in File(path).parent.list(followLinks: false)) {
        if (file is! File || p.equals(file.path, path) ||
            !_name.hasMatch(p.basename(file.path))) continue;
        if (candidates.length == 4) {
          complete = false;
          break;
        }
        candidates.add(file.path);
      }
      for (final target in candidates) {
        if (!await _retire(target)) complete = false;
      }
      _lastPath = complete ? path : null;
    } catch (_) {
      // Reclamation is optional. It must never change a successful answer.
    }
  }

  Future<bool> _retire(String target) async {
    return await db.readSourceSnapshot<bool>(
      workFence: fence,
      read: (_) async {
        final dir = Directory('$target.readers');
        if (await FileSystemEntity.isLink(dir.path)) return false;
        if (await dir.exists()) {
          await for (final pin in dir.list(followLinks: false)) {
            final match = _reader.firstMatch(p.basename(pin.path));
            if (pin is! File || match == null || match[1] == '$pid') {
              return false;
            }
            // POSIX locks are per process. Same-process readers are
            // protected by the check above. A different PID may still be
            // alive, so only reap its pin after a nonblocking lock succeeds.
            final probe = await pin.open(mode: FileMode.append);
            try {
              await probe.lock(FileLock.exclusive);
            } on FileSystemException {
              return false;
            } finally {
              await probe.close();
            }
            await pin.delete();
          }
          await dir.delete();
        }
        // No plain-text source, exam or app database is eligible here. Delete
        // the main file last so an interrupted sweep can resume next time.
        for (final suffix in const ['-shm', '-wal', '-journal', '']) {
          final file = File('$target$suffix');
          if (await FileSystemEntity.type(file.path, followLinks: false) ==
              FileSystemEntityType.file) {
            await file.delete();
          }
        }
        return true;
      },
    ) ?? false;
  }
}
