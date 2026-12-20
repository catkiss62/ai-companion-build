import 'dart:convert';

/// One capacity contract for writing and reading a complete snapshot.
/// These defaults also match Android's independent PortableBackupZipVerifier.
/// A limit rejects the whole operation; it never truncates relationship data.
class SnapshotArchiveLimits {
  const SnapshotArchiveLimits({
    this.maxArchiveBytes = 8 * 1024 * 1024 * 1024,
    this.maxStateBytes = 480 * 1024 * 1024,
    // A compact entry for an ordinary hash-addressed original or thumbnail
    // uses ~150 bytes. Leave room for 200k entries, still bounded on decode.
    this.maxManifestBytes = 32 * 1024 * 1024,
    this.maxBundledFileBytes = 8 * 1024 * 1024 * 1024,
    this.maxExpandedBytes = 9 * 1024 * 1024 * 1024,
    this.maxArchiveEntries = 200000,
  });

  final int maxArchiveBytes;
  final int maxStateBytes;
  final int maxManifestBytes;
  final int maxBundledFileBytes;
  final int maxExpandedBytes;
  final int maxArchiveEntries;

  void validateArchiveBytes(int bytes) {
    if (bytes <= 0 || bytes > maxArchiveBytes) {
      throw const FormatException('状态包文件大小超出可恢复限制');
    }
  }

  void validateStateBytes(int bytes) {
    if (bytes <= 0 || bytes > maxStateBytes) {
      throw const FormatException('state.json 大小超出可恢复限制');
    }
  }

  void validateEntryCount(int count) {
    if (count < 0 || count > maxArchiveEntries) {
      throw const FormatException('状态包文件数量超出可恢复限制');
    }
  }

  void validateManifestBytes(int bytes) {
    if (bytes <= 0 || bytes > maxManifestBytes) {
      throw FormatException('备份文件清单 manifest.json 超出可恢复限制（$bytes / $maxManifestBytes 字节）');
    }
  }

  /// [header] includes the real metadata, portable files and missing-file
  /// lists, but has empty maps for each group of pending SHA-256 entries.
  /// UTF-8 JSON escaping matters for paths. Each map needs its own commas.
  int projectManifestBytes(
    Map<String, Object?> header,
    Iterable<Iterable<String>> groups,
  ) {
    var bytes = JsonUtf8Encoder().convert(header).length;
    validateManifestBytes(bytes);
    for (final paths in groups) {
      var comma = 0;
      for (final path in paths) {
        // Colon, two quotes and the 64 lowercase hex characters.
        bytes += comma + utf8.encode(jsonEncode(path)).length + 67;
        validateManifestBytes(bytes);
        comma = 1;
      }
    }
    return bytes;
  }

  void validatePayload({
    required int stateBytes,
    required int manifestBytes,
    required int bundledFileBytes,
    required int expandedBytes,
    required int entryCount,
  }) {
    validateStateBytes(stateBytes);
    validateEntryCount(entryCount);
    validateManifestBytes(manifestBytes);
    if (bundledFileBytes < 0 || bundledFileBytes > maxBundledFileBytes ||
        expandedBytes < stateBytes + manifestBytes + bundledFileBytes ||
        expandedBytes > maxExpandedBytes) {
      throw const FormatException('状态包解压后大小超出可恢复限制');
    }
  }
}
