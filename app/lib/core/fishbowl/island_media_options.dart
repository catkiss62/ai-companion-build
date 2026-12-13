part of 'island_service.dart';

// DSH social-tools: "recipe" (R- + ten hex digits) and "studio"
// (P- + eight). Use one only. The server silently prefers recipe if sent both.
final _photoChoice = RegExp(
  r'(?<![a-zA-Z0-9_-])(?:R-[a-f0-9]{10}|P-[a-f0-9]{8})(?![a-zA-Z0-9_-])',
  caseSensitive: false,
);

String _normalizePhotoOption(String raw) =>
    raw[0].toUpperCase() + raw.substring(1).toLowerCase();

void _photoOptions(Map args, Map<String, Object?> wire, String? request) {
  if (args['recipe'] != null && args['studio'] != null) {
    throw const IslandError('一张照片只选方子或摄影店其中一项，没有提交。');
  }
  final requested = request == null
      ? <String>{}
      : _photoChoice
            .allMatches(request)
            .map((m) => _normalizePhotoOption(m[0]!))
            .toSet();
  final key = args['recipe'] != null ? 'recipe' : 'studio';
  final raw = args[key];
  if (raw != null &&
      (raw is! String ||
          _photoChoice.matchAsPrefix(raw)?.end != raw.length ||
          raw[0].toUpperCase() != (key == 'recipe' ? 'R' : 'P'))) {
    throw const IslandError('没有核实方子号或摄影店号，我没下单。');
  }
  final id = raw is String
      ? _normalizePhotoOption(raw)
      : requested.singleOrNull;
  if (requested.length > 1 || requested.isNotEmpty && !requested.contains(id)) {
    throw const IslandError('指定的拍照选项和订单不一致，我没下单。');
  }
  if (request != null) {
    final studio = RegExp('摄影店|摄影馆|拍照店|照相馆|影楼|摄影棚|店号').hasMatch(request);
    final recipe = request.contains('方子');
    // A number in an exclusion is never a chosen add-on. Dropping it
    // silently would also let an automatic studio pick violate the request.
    if ((studio || recipe || requested.isNotEmpty || id != null) &&
        RegExp(
          r'(?:排除|避开|跳过|不要|不用|不去|不指定|不选|别去|别用|除了?|以外|其他家|换一家|换别家)',
        ).hasMatch(request)) {
      throw const IslandError('有需要避开的拍照选项，无法确认指定店家或方子，未下单。');
    }
    if (recipe && id?.startsWith('R-') != true ||
        !recipe && studio && id?.startsWith('P-') != true ||
        id != null && requested.isEmpty && !recipe && !studio) {
      throw const IslandError('拍照选项与这次请求不符，我没下单。');
    }
  }
  if (id != null) wire[id.startsWith('R-') ? 'recipe' : 'studio'] = id;
}

/// Price the optional coin add-on independently of the ordinary CNY quote.
/// Only typed menu slots are evidence. Never scan DMs, captions or a model
/// draft for a rate or infer which studio is available from a name fragment.
class _PhotoOption {
  _PhotoOption(this.key, this.id);
  final String key, id;
  bool verified = false;
  int? fee;
  String get kind => 'media_$key';
  String get label => key == 'recipe' ? '方子' : '摄影店';

  void inspect(Map page) {
    final names = key == 'recipe'
        ? const ['recipe', 'recipes', '方子', '画廊方子', '拍照方子']
        : const [
            'studio',
            'studios',
            'photo_studios',
            '照相馆',
            '摄影店',
            '拍照店',
            '摄影店家',
            '拍照店家',
          ];
    void add(Object? item, {String? byId}) {
      if (item is! Map || item['_staleRead'] == true || item['stale'] == true) {
        return;
      }
      final ids = [
        byId,
        item[key],
        item['${key}_id'],
        if (key == 'studio') item['spot'],
        if (key == 'recipe') item['方子号'] else item['店号'],
      ].whereType<String>().toList();
      if (ids.isEmpty && item['id'] is String) ids.add(item['id'] as String);
      if (ids.isEmpty || ids.any((v) => v.toLowerCase() != id.toLowerCase())) {
        return;
      }
      if (item['open'] == false ||
          item['available'] == false ||
          item['closed'] == true) {
        throw IslandError('选中的$label当前不可用，没有下单。');
      }
      verified = true;
      final raw =
          item['fee_coin'] ?? item['extra_coin'] ?? item['加价鲸币'] ?? item['fee'];
      if (raw == null || item['fee_from'] != null) return;
      final n = islandMicros(raw);
      if (n == null || fee != null && fee != n) {
        throw IslandError('选中的$label加价信息不一致，我没提交。');
      }
      fee = n;
    }

    void menu(Map block) {
      for (final name in names) {
        final slot = block[name];
        if (slot is List) {
          for (final item in slot) {
            add(item);
          }
        } else if (slot is Map) {
          add(slot);
          if (slot[id] is Map) add(slot[id], byId: id);
        }
      }
    }

    menu(page);
    for (final k in [
      '拍照点歌',
      '拍照',
      'media',
      'photo',
      '社交',
      '画廊',
      'media_prices',
    ]) {
      final block = page[k];
      if (block is! Map) continue;
      menu(block);
      if (block['拍照'] is Map) menu(block['拍照'] as Map);
      if (block['拍照点歌'] is Map) menu(block['拍照点歌'] as Map);
    }
    if (page['topic'] == '店' || page['topic'] == '价') {
      final items = page['items'];
      if (items is List) {
        for (final item in items.whereType<Map>()) {
          add(item);
          menu(item);
        }
      }
    }
  }

  Future<void> reserve(
    Transaction tx,
    String fish,
    String ref,
    int epoch,
    DateTime now,
    int base,
    int left,
    int? ownerLimit,
  ) async {
    final budget = await IslandCoinLedger.summary(tx, fish, now);
    final rate = islandMicros(
      budget['coinRateDay'] ?? budget['coinRateEstimate'],
    );
    final cost = fee;
    if (cost == null && ownerLimit != null ||
        cost != null && cost > 0 && rate == null) {
      throw IslandError('无法核实$label加价是否符合限额，我没提交。');
    }
    // Round upwards, using integers to avoid a float error at the ceiling.
    final addOn = cost == null || cost == 0
        ? BigInt.zero
        : (BigInt.from(cost) * BigInt.from(rate!) + BigInt.from(999999)) ~/
              BigInt.from(1000000);
    final total = BigInt.from(base) + addOn;
    if (total > BigInt.from(left) ||
        ownerLimit != null && total > BigInt.from(ownerLimit) ||
        cost == null && base >= left) {
      throw IslandError('加上$label费用会超过可用额度，我没有提交。');
    }
    final stamp = now.millisecondsSinceEpoch;
    await tx.insert('island_coin_orders', {
      'fish': fish,
      'turn': ref,
      'epoch': epoch,
      'day': _islandSpendDay(now),
      'expires': stamp + 60000,
      'checked': stamp,
      'kind': kind,
      'coins': cost,
      'phase': 'reserved',
    });
  }
}

// Keep the base CNY hold and studio/recipe fee distinct, but share a stable
// reference with the bill. A quote is a hold, never proof of a paid fee.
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

String _photoOptionDetail(_PhotoOption choice, Map ack) {
  final value = ack[choice.key];
  final note = ack['${choice.key}_note'];
  if (note is String && note.trim().isNotEmpty) {
    final text = IslandPhotoLibrary.safeText(note, 100);
    if (text.isNotEmpty) return '岛服说明：$text';
  }
  if (value is! Map || value.isEmpty) return '指定的${choice.label}是否采用，岛服尚未确认。';
  final reported =
      value[choice.key] ?? value['${choice.key}_id'] ?? value['id'];
  if (reported is String && reported.toLowerCase() != choice.id.toLowerCase()) {
    return '岛服返回的${choice.label}编号与指定的不同，没有重新下单。';
  }
  final fee = islandAmount(value['fee'] ?? value['fee_coin']);
  return '岛服确认采用指定${choice.label}${fee.isEmpty ? '' : '，加价 $fee 鲸币'}。';
}
