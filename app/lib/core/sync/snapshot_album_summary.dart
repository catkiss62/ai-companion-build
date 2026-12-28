import 'generated_image_snapshot.dart';

/// One count per saved original. Only used to explain this operation to the
/// user. Nothing here is serialized or used to authorize an image replacement.
class SnapshotAlbumSummary {
  const SnapshotAlbumSummary({
    required this.bundled,
    required this.local,
    required this.missing,
    this.unresolved = 0,
    this.pendingDeletion = 0,
    this.duplicates = 0,
    this.outsidePreviews = 0,
    this.outsideUnresolved = 0,
  });

  final int bundled;
  // Verified copies used for a light save, or originals actually found on import.
  final int local;
  final int missing;
  // Of the missing originals, those we tried to find during this restore.
  final int unresolved;
  final int pendingDeletion;
  final int duplicates;
  final int outsidePreviews;
  final int outsideUnresolved;
  int get available => bundled + local;
  int get total => available + missing;

  /// Use only the already checked file inventories. On export the rows point
  /// at substituted previews; after expansion all successful rows point back
  /// at the original. A previous failed restore can also be saved again.
  static SnapshotAlbumSummary count({
    required Map tables,
    required Map mediaFiles,
    required Map albumFiles,
    required Map<String, Map> previews,
    required bool exporting,
  }) {
    Iterable<Map> rows(String key) => (tables[key] as List? ?? const []).whereType<Map>();
    const marker = GeneratedImageSnapshot.marker;
    final marked = <String, String>{};
    for (final setting in rows('settings')) {
      final key = setting['key'];
      if (key is String && key.startsWith(marker)) {
        marked[key.substring(marker.length)] = setting['value']?.toString() ?? '';
      }
    }
    final originalIds = {for (final item in previews.values) item['sha256']};
    final all = <String>{}, bundled = <String>{}, local = <String>{}, unresolved = <String>{};
    var pending = 0, saved = 0;
    for (final row in rows('companion_album_candidates')) {
      if ((row['nsfw'] ?? 0) != 0) continue;
      if (row['lifecycle_state'] == 'soft_deleted') pending++;
      if (row['lifecycle_state'] != 'saved') continue;
      saved++;
      final blob = row['blob_id']?.toString() ?? '';
      final path = (row['original_path']?.toString() ?? '').replaceAll('\\', '/');
      final declared = row['original_content_sha256']?.toString() ?? '';
      if (blob.isEmpty) {
        // Pre-blob archives may not have an original_status. A thumbnail
        // alone never proves that the original is present.
        final digest = path.startsWith('originals/') ? albumFiles[path] : null;
        if (digest is String && digest.isNotEmpty && (declared.isEmpty || declared == digest)) {
          all.add(digest);
          bundled.add(digest);
        } else {
          all.add(declared.isNotEmpty ? declared : path.isNotEmpty ? path : 'row:$saved');
        }
        continue;
      }
      final indexed = previews[blob]?['sha256'] as String?;
      final id = indexed ?? marked[blob] ?? blob;
      all.add(id.isEmpty ? blob : id);
      if (marked.containsKey(blob) || (!exporting && indexed != null)) {
        if (indexed != null) unresolved.add(indexed);
        continue;
      }
      if (row['original_status'] != 'stored' || declared != blob ||
          !path.startsWith('media/') || mediaFiles[path.substring(6)] != blob) {
        continue;
      }
      if (indexed != null || originalIds.contains(blob)) {
        local.add(id);
      } else {
        bundled.add(id);
      }
    }
    // Count non-album previews by membership, not by subtracting local
    // restorations: a bundled legacy alias can win over a shared preview.
    var outside = 0, outsideMissing = 0;
    for (final entry in previews.entries) {
      if (all.contains(entry.value['sha256'])) continue;
      outside++;
      if (marked.containsKey(entry.key)) outsideMissing++;
    }
    local.removeAll(bundled);
    unresolved.removeAll(bundled);
    unresolved.removeAll(local);
    return SnapshotAlbumSummary(
      bundled: bundled.length,
      local: local.length,
      missing: all.length - bundled.length - local.length,
      unresolved: unresolved.length,
      pendingDeletion: pending,
      duplicates: saved - all.length,
      outsidePreviews: outside,
      outsideUnresolved: outsideMissing,
    );
  }
}
