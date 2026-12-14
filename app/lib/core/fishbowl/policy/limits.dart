part of 'island_policy.dart';

// Same micro-unit fixed point as the durable ledger. The product of an
// amount and today's exchange rate may exceed a native 64-bit integer.
final _scale = BigInt.from(1000000);
final _decimal = RegExp(r'^\d{1,12}(?:\.\d{1,6})?$');
BigInt? _micros(Object? raw) {
  final s = raw.toString();
  if (!_decimal.hasMatch(s)) return null;
  final chunks = s.split('.');
  return BigInt.parse(chunks.first) * _scale +
      (chunks.length == 1
          ? BigInt.zero
          : BigInt.parse(chunks.last.padRight(6, '0')));
}

String _amount(BigInt n) {
  final tail = (n % _scale)
      .toString()
      .padLeft(6, '0')
      .replaceFirst(RegExp(r'0+$'), '');
  return tail.isEmpty ? (n ~/ _scale).toString() : '${n ~/ _scale}.$tail';
}

class _Price {
  _Price({BigInt? coin, BigInt? yuan, this.open = false})
    : coin = coin ?? BigInt.zero,
      yuan = yuan ?? BigInt.zero;

  final BigInt coin, yuan;
  final bool open;
  bool get free => !open && coin == BigInt.zero && yuan == BigInt.zero;
  Map<String, Object?> get amounts => {
    if (coin > BigInt.zero) 'coin': _amount(coin),
    if (yuan > BigInt.zero) 'yuan': _amount(yuan),
    if (coin > BigInt.zero && yuan > BigInt.zero) 'additiveYuan': true,
  };
}

/// Quote provenance is always a server packet or a catalog supplied by the
/// host. Model fields such as free, max, price and fee have no authority.
class _Prices {
  _Prices(this.packet, this.context) {
    final isle = _map(packet['isle']);
    final ask = _map(isle['ask'] ?? packet['ask']);
    // A DSH packet may publish the current seat menu as a labelled JSON
    // message rather than a dedicated property. Parse only complete frames.
    final messages = packet['messages'];
    if (messages is List) {
      for (final msg in messages.whereType<Map>()) {
        final content = msg['content'];
        if (msg['role'] != 'user' || content is! String) continue;
        for (final label in const ['【情况】', '【材料】', '【等你回】']) {
          if (!content.startsWith(label)) continue;
          final data = _decode(content.substring(label.length));
          if (label != '【等你回】' && data is Map) {
            scenes.add(_map(data));
          } else if (label == '【等你回】' && (data is Map || data is List)) {
            scenes.add({
              '等你回': data is List ? data : [data],
            });
          }
        }
      }
    }
    for (final src in [packet, isle, ask, ...scenes, context]) {
      for (final key in const [
        'offers',
        'options',
        'doors',
        'jobs',
        'events',
        'questions',
        'actions',
        'stops',
        '_queryOffers',
        '等你回',
      ]) {
        final entries = src[key];
        if (entries is! List) continue;
        for (final item in entries.whereType<Map>()) {
          final offer = <String, dynamic>{
            ..._map(item),
            ..._map(item['world']),
          };
          if (offer['expired'] == true ||
              offer['available'] == false ||
              const {
                'expired',
                'closed',
                'cancelled',
              }.contains(offer['state'])) {
            continue;
          }
          final replies = offer['replies'];
          if (replies is List) {
            offers.addAll(replies.whereType<Map>().map(_map));
          }
          offers.add(offer);
        }
      }
    }
  }
  final _Fields packet, context;
  final offers = <_Fields>[];
  final scenes = <_Fields>[];

  _Fields event(_Fields row) {
    // A rental may name only the listing. Use its published kind even if
    // the proposed action omits or misstates that field.
    if (_word(row['do'] ?? row['action']) == 'rent_unit') {
      for (final offer in offers) {
        if (_Boundary._commercialUnit(offer) && _sameRental(row, offer)) {
          return offer;
        }
      }
      return const {};
    }
    final ref = row['ref'];
    if (ref == null) return const {};
    return offers.where((e) => e['ref'] == ref).firstOrNull ?? const {};
  }

  // Do not reuse a different unit's quote. The two island plugins leave
  // listing selectors up to the server. An unknown listing stays unquoted.
  static bool _sameRental(_Fields row, _Fields offer) {
    final op = _word(offer['do'] ?? offer['action'] ?? offer['kind']);
    if (!const {'rent_unit', 'bed', 'stall'}.contains(op)) return false;
    const selectors = [
      'unit_id',
      'unit',
      'offer_id',
      'offer',
      'id',
      'ref',
      'building_id',
      'building',
      'go',
    ];
    for (final key in selectors) {
      final id = offer[key];
      if (id is! num && (id is! String || id.trim().isEmpty)) continue;
      if (key == 'unit' &&
          const {'coin', 'coins', 'yuan', '鲸币', '元'}.contains(id)) {
        continue;
      }
      if (row[key] != null) return row[key].toString() == id.toString();
    }
    // A generic bed option with no address may itself carry the tariff.
    return _word(row['kind']) == 'bed' &&
        _word(offer['kind']) == 'bed' &&
        !selectors.any((key) => offer.containsKey(key) || row.containsKey(key));
  }

  static const _selectors = {
    'go',
    'to',
    'how',
    'car',
    'what',
    'id',
    'spot',
    'item',
    'item_id',
    'shop',
    'shop_id',
    'q',
    'game',
    'target',
    'game_id',
    'match_id',
    'door_id',
    'job_id',
    'run_id',
    'machine',
    'activity',
    'activity_id',
    'option',
    'place',
    'venue',
    'venue_id',
    'style',
    'size',
    'good',
    'good_id',
    'svc',
    'tries',
    'quote',
    'recipe',
    'studio',
    'event_id',
  };
  bool _matches(String op, _Fields row, _Fields offer) {
    if (op == 'rent_unit') {
      return _sameRental(row, offer) &&
          (offer['days'] == null ||
              offer['days'].toString() == row['days'].toString());
    }
    if (op == 'reply' && row['q'] != null) {
      return (offer['q'] ?? offer['id']) == row['q'];
    }
    final type = _word(offer['do'] ?? offer['action'] ?? offer['kind']);
    if (type != op) return false;
    if (op == 'act' &&
        (row['what'] != offer['what'] || row['go'] != offer['go'])) {
      return false;
    }
    for (final key in _selectors) {
      if (offer.containsKey(key) && offer[key] != row[key]) return false;
    }
    return true;
  }

  static final _qualified = RegExp(
    r'^(?:price_|fee_|ticket_|cost_|amount_|total_)?(coin|coins|yuan|cents|鲸币)$',
  );
  static const _plain = {
    'total',
    '总价',
    'fee',
    'seat_fee',
    'entry_fee',
    'ticket_price',
    'price',
    'cost',
    'amount',
    '费用',
    '价格',
    '门票',
  };

  _Price? _extract(_Fields row, {int units = 1}) {
    final values = <String, BigInt>{};
    final currencyName = _word(row['unit'] ?? row['currency'] ?? row['币种']);
    // Bare amount/total may just describe how many seats or items exist.
    // Only totals identified as money override a unit price.
    final total = row.keys.any(
      (k) =>
          k == '总价' ||
          k == 'total' && currencyName.isNotEmpty ||
          k.startsWith('total_') && _qualified.hasMatch(k),
    );
    for (final key in row.keys) {
      if (total && key != '总价' && key != 'total' && !key.startsWith('total_')) {
        continue;
      }
      final label = _qualified.firstMatch(key)?.group(1);
      if (label == null && !_plain.contains(key)) continue;
      if (row[key] == null || row[key] == '') continue;
      final unit = label ?? currencyName;
      if ((key == 'amount' || key == 'total') && unit.isEmpty) continue;
      final value = _micros(row[key]);
      if (value == null) return _Price(open: true);
      final currency = switch (unit) {
        'coin' || 'coins' || '鲸币' => 'coin',
        'yuan' || 'cny' || '人民币' || '元' || 'cents' => 'yuan',
        _ => '',
      };
      if (currency.isEmpty && value != BigInt.zero) return _Price(open: true);
      final amount =
          (unit == 'cents' ? value ~/ BigInt.from(100) : value) *
          BigInt.from(total ? 1 : units);
      if (values.containsKey(currency) && values[currency] != amount) {
        return _Price(open: true);
      }
      values[currency] = amount;
    }
    if (values.isEmpty) {
      if (row['paid'] == true || row['free'] == false) {
        return _Price(open: true);
      }
      return row['free'] == true ? _Price() : null;
    }
    final p = _Price(coin: values['coin'], yuan: values['yuan']);
    if (p.free && (row['free'] == false || row['paid'] == true)) {
      return _Price(open: true);
    }
    return p;
  }

  _Price? lookup(String op, _Fields row, {int units = 1}) {
    final matches = offers.where((e) => _matches(op, row, e));
    _Price? price;
    for (final e in matches) {
      final seats =
          op == 'invite' && row['treat'] == true && e.containsKey('seat_fee')
          ? 2
          : units;
      final p = _extract(e, units: seats);
      if (p == null) continue;
      if (price != null &&
          (p.coin != price.coin ||
              p.yuan != price.yuan ||
              p.open != price.open)) {
        return _Price(open: true);
      }
      price = p;
    }
    if (price != null) return price;
    // §3h lists yuan per ticket for trips; other social prices are per order.
    final (section, item) = switch (op) {
      'gift' => ('礼物', row['item']),
      'note' || 'paper_note' => ('心意', row['size'] ?? '一行'),
      'trip' => ('出游', row['place']),
      'party' => ('组局', row['venue']),
      'cafe' => ('请客', row['item']),
      'photo' => ('拍照', row['style'] ?? 'plain'),
      'song' => ('点歌', null),
      'paint' => ('画画', row['venue_id']),
      _ => ('', null),
    };
    if (section.isEmpty) return null;
    for (final source in [
      for (final scene in scenes) ...[scene['能花的'], scene['社交']],
      packet['能花的'],
      packet['社交'],
      packet['social'],
      context['social'],
    ]) {
      final menu = _map(source);
      final catalog =
          menu[op] ??
          menu[section] ??
          switch (op) {
            'gift' => menu['送礼'],
            'photo' => menu[row['style'] == 'art' ? '艺术照' : '普通照'],
            _ => null,
          };
      final detail = op == 'cafe'
          ? _map(catalog)[row['shop']] ?? catalog
          : catalog;
      final entry = _map(detail)[item] ?? detail;
      final p = _extract(
        entry is Map ? _map(entry) : {'yuan': entry},
        units: units,
      );
      if (entry != null && p != null) return p;
    }
    return null;
  }
}

class _Limits {
  _Limits(this.profile, this.prices);
  final _Fields profile;
  final _Prices prices;
  final media = <String>[];
  final _parts = <Map<String, Object?>>[];
  var _coin = BigInt.zero;
  var _yuan = BigInt.zero;
  var _open = false;
  Map<String, Object?>? get charge {
    if (_parts.isEmpty) return null;
    final observed = !_open && _coin == BigInt.zero && _yuan == BigInt.zero;
    return {
      'kind': _open || observed ? 'open' : 'known',
      if (observed) 'receiptOnly': true,
      ..._Price(coin: _coin, yuan: _yuan).amounts,
      'parts': List.unmodifiable(_parts),
    };
  }

  String? _generation(String op, _Fields row) {
    final photo = row['photo'];
    // DSH treats collecting a completed craft (harvest) separately
    // from ordering a new photo of it. Only the latter is generation.
    if (op == 'photo') {
      return switch (row['style']) {
        'art' => 'art',
        null || '' || 'plain' => 'photo',
        _ => null,
      };
    }
    if (op == 'song') return 'song';
    if (const {
      'paint',
      'paint_social',
      'paint_commission',
      'gallery_confirm',
    }.contains(op)) {
      return 'paint';
    }
    if (op == 'post' && photo == 'new') return 'photo';
    if ((op == 'trip' || op == 'party') &&
        (photo == 'plain' ||
            photo == 'art' ||
            photo == 'new' ||
            photo == true)) {
      return photo == 'art' ? 'art' : 'photo';
    }
    return null;
  }

  // DSH prompt.js identifies purchases by the operation, e.g. treating
  // a visitor vs simply inviting one, playing a machine vs an ordinary
  // game turn, or starting a craft vs collecting it. Never use title,
  // speech, a destination, or a model-supplied price to infer payment.
  static bool _purchase(String op, String slot, _Fields row) {
    if (op == 'invite') return const {true, 'true', 1}.contains(row['treat']);
    if (op == 'play') return slot == 'arcade' || slot == 'turn';
    if (op == 'start') return slot == 'make' || slot == 'turn';
    return const {
      'buy',
      'purchase',
      'acquire',
      'pay',
      'payment',
      'treat_self',
      'cafe',
      'gift',
      'trip',
      'party',
      'paper_note',
      'meal',
      'arcade',
      'fish',
      'swim',
      'cook',
      'sprite_set',
    }.contains(op);
  }

  // Skip creating an order record for pure navigation and speech. This
  // list never grants or denies permission. New actions are forwarded and
  // linked for late receipts regardless of price or spending reference.
  static const _noOrder = {
    '',
    'none',
    'agency',
    'settings',
    'owner_upload',
    'gallery',
    'photo/rate',
    'card',
    'report',
    'sprite_tall',
    'walk',
    'drive',
    'look',
    'read',
    'field_quote',
    'bless',
    'signup_cancel',
    'visit',
    'cancel',
    'leave',
    'phone',
    'meet',
    'say',
    'hi',
    'no',
    'like',
    'post',
    'reply',
    'replies',
    'review',
    'club_say',
    'gossip',
    'door_step',
    'job',
    'work',
    'speech',
    'event_answer',
    'home',
    'live',
    'rest',
    'sleep',
    'wait',
    'return',
    'message',
    'talk',
    'chat',
    'answer',
    'end',
    'paint_done',
    'album/delete',
  };

  String? accept(
    String op,
    _Fields row, {
    required String slot,
    required String turn,
    required _Fields event,
  }) {
    if (op.isEmpty ||
        op == 'none' ||
        const {'fx_buy', 'fx_sell', 'fx_cancel'}.contains(op)) {
      return null;
    }
    // Only a standalone generation request consumes the owner's weekly
    // slots. Keep an outing or post (and its options) intact, and account
    // for any incidental debit separately in the receipt ledger.
    final generation = _generation(op, row);
    final category = const {'trip', 'party', 'post'}.contains(op)
        ? null
        : generation;
    if (category != null) {
      final left = _map(profile['mediaLeft'])[category];
      if (left is int && media.where((c) => c == category).length >= left) {
        return 'M01 本周媒体次数已用完（$category）';
      }
    }

    final pending = <(String, _Price)>[];
    void add(String verb, _Price p) {
      if (!p.free) pending.add((verb, p));
    }

    var receiptOnly = false;
    final units =
        op == 'trip' &&
            (turn == 'visit' ||
                row['with'] != null ||
                row['names'] is List && (row['names'] as List).isNotEmpty)
        ? 2
        : 1;
    final quote = prices.lookup(op, row, units: units);
    final guestPurchase = op == 'reply' && _map(row['value'])['go'] == true;
    if (op == 'event_answer' && row['yes'] == true) {
      add(op, prices._extract(event) ?? _Price());
    } else if (op == 'reply' && !guestPurchase) {
      // Declining or answering a customer question makes no purchase.
    } else if (quote != null) {
      add(op, quote);
    } else if (guestPurchase ||
        _purchase(op, slot, row) ||
        category != null && op != 'post') {
      add(op, _Price(open: true));
    } else if (!_noOrder.contains(op) && op != 'invite') {
      receiptOnly = true;
    }
    if (generation != null && category == null) {
      final style = generation == 'art' ? 'art' : 'plain';
      add(
        'photo',
        prices.lookup('photo', {'style': style}) ?? _Price(open: true),
      );
    }

    // Prices describe the order. Only the island decides whether to accept it.
    if (category != null) media.add(category);
    if (receiptOnly) _parts.add({'op': op, 'receiptOnly': true});
    for (final (verb, p) in pending) {
      _open |= p.open;
      _coin += p.coin;
      _yuan += p.yuan;
      _parts.add({'op': verb, ...p.amounts});
    }
    return null;
  }
}
