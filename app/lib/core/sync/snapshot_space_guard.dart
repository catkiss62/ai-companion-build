import 'dart:io';

import 'package:path/path.dart' as p;

import '../platform/android_bridge.dart';

/// Sample the remaining space at each materialization boundary. The picker
/// copy, files already extracted and existing database are already charged to
/// the filesystem. Count only the *additional* peak at the current stage.
class SnapshotSpaceGuard {
  const SnapshotSpaceGuard({this.availableBytes});

  final Future<int?> Function()? availableBytes;
  static const _mib = 1024 * 1024;
  static const reserve = 64 * _mib;

  /// All paths come from the same validated sets as the subsequent copy.
  /// Resolve the root once, without a platform round trip per thumbnail.
  static Future<({int bytes, Set<String> missing})> inventory(
    Set<String> paths,
    Directory directory,
  ) async {
    var bytes = 0;
    final missing = <String>{};
    for (final path in paths) {
      final file = File(p.joinAll([directory.path, ...path.split('/')]));
      final stat = await file.stat();
      if (stat.type == FileSystemEntityType.file) {
        bytes += stat.size;
      } else {
        missing.add(path);
      }
    }
    return (bytes: bytes, missing: missing);
  }

  // Source images may be effectively incompressible. Allow for deflate,
  // central-directory entries, and block rounding of many small files.
  static int zipEstimate(int expanded, int entries) =>
      expanded + (expanded + 99) ~/ 100 + entries * 1024;

  Future<void> requireRoom(String stage, int extraBytes, {int files = 0}) async {
    final probe = availableBytes;
    final int? free;
    if (probe != null) {
      free = await probe();
    } else if (Platform.isAndroid) {
      free = await AndroidBridge.snapshotAvailableBytes();
    } else {
      return;
    }
    // Unknown is distinct from a real full filesystem. Existing I/O errors,
    // validation and rollback still apply if the host has no reading.
    if (free == null || free < 0) return;
    final need = extraBytes + files * 4095 + reserve;
    if (free < need) {
      throw FileSystemException(
        '本机可用空间不足，已停止$stage。预计需 ${(need + _mib - 1) ~/ _mib} MiB，'
        '当前剩余 ${free ~/ _mib} MiB。请清理空间后重试。',
      );
    }
  }
}
