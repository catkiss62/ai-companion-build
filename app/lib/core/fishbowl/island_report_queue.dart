part of 'island_service.dart';

// Only explicit private requests get a completion message. Autonomous orders,
// other devices' purchases and historical receipts never populate this table.
Future<void> createIslandReports(Database db) async {
  await db.execute(
    'CREATE TABLE IF NOT EXISTS island_report_attempts (fish TEXT NOT NULL,ref TEXT NOT NULL,n INTEGER NOT NULL,retry_at INTEGER NOT NULL,PRIMARY KEY(fish,ref))',
  );
  await db.execute(
    'CREATE TABLE IF NOT EXISTS island_private_effects (fish TEXT NOT NULL, message TEXT NOT NULL, family TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY(fish,message))',
  );
  await db.execute(
    "CREATE TABLE IF NOT EXISTS island_media_reports (fish TEXT NOT NULL, ref TEXT NOT NULL, binding TEXT NOT NULL, epoch INTEGER NOT NULL, born INTEGER NOT NULL, report TEXT NOT NULL DEFAULT 'pending', PRIMARY KEY(fish,ref))",
  );
}

extension IslandReportQueue on IslandService {
  Future<void> islandImagesDelivered(
    String nonce,
    Iterable<String> albumIds,
  ) async {
    final ids = albumIds.where((id) => id.isNotEmpty).toSet();
    if (ids.isEmpty) return;
    final b = await _require(nonce, enabled: true);
    final fish = b['id'] as String;
    await (await store.db).transaction((txn) async {
      for (final id in ids) {
        await txn.rawUpdate(
          "UPDATE island_media_reports SET report='sent' WHERE fish=? AND binding=? AND report='pending' "
          "AND epoch=(SELECT epoch FROM fish WHERE id=island_media_reports.fish AND enabled=1) "
          "AND ref IN (SELECT m.ref FROM island_media_requests m JOIN island_album_inbox a "
          "ON a.fish=m.fish AND a.oid=m.oid WHERE m.fish=? AND a.album=? AND a.oid!='' "
          "AND m.phase NOT IN ('refused','refunded','cancelled'))",
          [fish, nonce, fish, id],
        );
        await txn.rawUpdate(
          'UPDATE island_stories SET shared=-1 WHERE fish=? AND shared=0 AND EXISTS '
          '(SELECT 1 FROM island_album_inbox a WHERE a.fish=? AND a.album=? AND '
          "(a.rid=island_stories.rid OR (a.oid!='' AND island_stories.rid IN "
          "('event:media:'||a.oid,'event:paint_commission:'||a.oid))))",
          [fish, fish, id],
        );
      }
    });
  }
}
