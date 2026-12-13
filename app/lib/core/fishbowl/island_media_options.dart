part of 'island_service.dart';

// Only outstanding +578 recipe and studio charges use a separate coin row.
Future<void> _settlePhotoOption(
  DatabaseExecutor tx,
  String fish,
  String ref,
  Map data,
  String phase,
) async {
  final row = (await tx.query(
    'island_coin_orders',
    where: "fish=? AND turn=? AND kind IN ('media_recipe','media_studio')",
    whereArgs: [fish, ref],
  )).firstOrNull;
  if (row == null) return;
  if (const {'cancelled', 'refused', 'refunded'}.contains(phase)) {
    await tx.rawUpdate(
      "UPDATE island_coin_orders SET phase=? WHERE fish=? AND turn=? AND phase IN ('reserved','sent','done')",
      [phase == 'refunded' ? 'refund' : 'cancelled', fish, ref],
    );
    return;
  }
  if (row['phase'] != 'sent' || phase != 'done' && phase != 'making') return;
  final key = row['kind'] == 'media_recipe' ? 'recipe' : 'studio';
  final applied = data[key];
  final note = data['${key}_note'];
  final fee = applied is Map
      ? islandMicros(applied['fee'] ?? applied['fee_coin'])
      : null;
  final spent = islandMicros(data['spent_coin'] ?? data['amount_coin']);
  // An in-progress studio fee is a renewed estimate. The final amount
  // may still change, even if the base ticket was already paid.
  if (phase == 'making' && (spent == null || spent == 0)) {
    if (fee != null) {
      await tx.update(
        'island_coin_orders',
        {'coins': fee},
        where: "fish=? AND turn=? AND phase='sent'",
        whereArgs: [fish, ref],
      );
    }
    return;
  }
  final charged = spent != null && spent > 0 ? spent : fee ?? spent;
  if (charged == null &&
      !(applied == null && note is String && note.trim().isNotEmpty)) {
    return;
  }
  await tx.update(
    'island_coin_orders',
    {'phase': 'done', 'paid_day': row['day'], 'paid_coins': charged ?? 0},
    where: "fish=? AND turn=? AND phase='sent'",
    whereArgs: [fish, ref],
  );
}
