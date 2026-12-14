import 'dart:convert';

import 'island_client.dart' show islandMicros;
import 'island_wallet.dart';

String _modelKey(Object? value) => value is String
    ? value.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase()
    : '';

/// Mirrors the named-car branch of DSH isCarBuild / carWhat. This is a
/// correlation key for the car, never validation of the island's confirmation
/// protocol. DSH forwards the complete world. Only the island can interpret
/// its options, verify ownership and settle a fee.
String? islandPlateKey(Map row) {
  if (_modelKey(row['do']) != 'build') return null;
  final key = _modelKey(row['car']);
  return key.isEmpty ? null : key;
}

/// Only used for a final plate receipt lacking an explicit settled total.
String? islandPlateAmount(Map row, String fish) {
  final fee = islandMicros(row['plate_fee_coin']);
  final tax = islandMicros(row['purchase_tax_coin']);
  var total = 0;
  if (fee != null && tax != null) {
    total = fee + tax;
  } else {
    final parts = row['receipts'];
    if (parts is! List || parts.isEmpty) return null;
    final bills = <String, int>{};
    for (final r in parts) {
      if (r is! Map ||
          r['ok'] != true ||
          r['state'] != 'done' ||
          r['receipt_pending'] == true ||
          r['stale'] == true ||
          r['_staleRead'] == true ||
          r['fish_id'] != null && r['fish_id'] != fish ||
          r['paid_by'] != null &&
              (r['paid_by'] is! Map || r['paid_by']['fish_id'] != fish)) {
        return null;
      }
      final id = r['receipt_id'];
      final cost = islandMicros(r['spent_coin'] ?? r['amount_coin']);
      if (id is! String ||
          id.isEmpty ||
          cost == null ||
          bills.containsKey(id) && bills[id] != cost) {
        return null;
      }
      bills[id] = cost;
    }
    total = bills.values.fold(0, (sum, n) => sum + n);
  }
  return '${total ~/ 1000000}.${(total % 1000000).toString().padLeft(6, '0')}';
}

/// Structured-only pages can be blank in the plugin's text rendering.
/// Expose only car names and registration state to the private planner.
List<Map<String, Object>> islandGarage(Map page) {
  if (page['ok'] == false || page['topic'] != null && page['topic'] != '我的') {
    return const [];
  }
  final garage = <String, Map<String, Object>>{};
  for (final group in [page, page['data']].whereType<Map>()) {
    for (final field in ['cars', 'vehicles', 'car', 'vehicle']) {
      final value = group[field];
      for (final item in (value is List ? value : [value])) {
        final row = item is Map ? item : {'name': item};
        final name = row['name'] ?? row['car'] ?? row['model'];
        if (name is! String || name.trim().isEmpty || row['owned'] == false) {
          continue;
        }
        final plated = row['plated'] ?? row['plate'];
        garage[_modelKey(name)] = {
          '车名': name.trim(),
          if (plated is bool) '已上牌': plated,
        };
      }
    }
  }
  return garage.values.toList();
}

const islandDrivingHint =
    '自己的车可自主首次上牌、开车或停车，无需再次征求主人同意。'
    '按岛服资料确认车名，首次上牌按岛服最新示例原样填写，保留确认值的类型，例如 {"do":"build","car":"实际车名","plate":"yes"}。报价不代表已扣款，上牌费和购置税单独结算。'
    '若开车提示需先上牌，可直接办，核实上牌后再出行。同一项已在途或待核对时勿重发。';

/// Created only from the current private turn. Never sent to the plugin or
/// reconstructed from a model response or conversation history.
final class IslandVehicleSession {
  IslandVehicleSession._(this.model, this.messageId, this.at);
  final String model, messageId;
  final DateTime at;
  int? _balance;
  final _prices = <int>{}, _fees = <int>{};
  final _listings = <String>{}, _shops = <String>{};
  bool _owned = false, _plated = false, _ambiguous = false;
  String? _binding;
  bool get verifiedUnplated => _owned && !_plated && _unplated;
  bool _unplated = false;

  String get key => _modelKey(model);

  static final _prefix = RegExp(
    r'^(?:(?:小鲸鱼|亲爱的|老婆|那就|那你|你|现在|直接|赶紧|帮我|给自己|我要你|我同意你|我允许你|我授权你|允许你|授权你|请|可以|就|去|到|在|上|鱼缸岛|鲸鱼岛|岛上|岛里|车行|用鲸币|给你自己|给你|把)[，,\s]*)*',
  );
  static final _buy = RegExp(
    r'^(?:购买|买下|买)(?:一辆|辆|一台|台|一部|部)?\s*(?:车[，,:：\s]+)?(?:(?:名字|车名|车型|名)?(?:是|叫|为)[：:\s]*)?',
  );
  static final _suffix = RegExp(
    r'(?:[，,\s]*(?:这辆车|这款车|这台车|的车|这辆|这款|买回来|买来|买回去|回来|回去|然后|之后|再|并|去|给你|你|自己|开着用|开吧|开车|开|用|上牌照?|吧|啦|哦|了))+$',
  );

  static IslandVehicleSession? fromOwner(
    String user, {
    required String messageId,
    required DateTime at,
  }) {
    final text = user.trim().replaceFirst(RegExp(r'[。！!~～\s]+$'), '');
    if (messageId.isEmpty ||
        text.isEmpty ||
        RegExp(
          r'假如|假设|比如|举例|能否|能不能|要不要|不买|先别|不用|不要|别买|暂缓|等等|等我|能买|试试能|两辆|多辆|明天|下次|只看|报价|预算|至多|最多|不超过|鲸币以内|转告|告诉|转发|私信|再买|另买|取消|撤回',
        ).hasMatch(text)) {
      return null;
    }
    // A separate travel preference is not part of the purchase instruction.
    // Only the current owner's words may supply the model, never history.
    final s = text
        .split(
          RegExp(
            r'[，,。；;！!\n]\s*(?:之后|以后|然后|后面|买完|买来|买回来|接下来)(?=[^。]*?(?:开车|自己开|步行|散步|出行|上牌))',
          ),
        )
        .first;
    if (RegExp(r'如果|还是|或者|[？?]|吗$|么$').hasMatch(s) ||
        !RegExp(
          r'辆|购车|车行|买车|车款|车型|车名|车的名字|这台车|这款车|的车|上牌|自己开|给你开',
        ).hasMatch(text)) {
      return null;
    }
    final declaration = RegExp(
      r'(?:^|[，,。；;])\s*(?:车的名字|车名|车型)(?:是|叫|为|[：:])\s*([^，,。；;！!]+)',
    ).allMatches(s).toList();
    String raw;
    if (declaration.length == 1 &&
        RegExp(
          r'(?:^|[，,。；;])\s*(?:我(?:已经)?授权(?:了|你)?[，,]?)?(?:你)?(?:现在|直接|赶紧|可以)*(?:去)?(?:购买|买下|买)(?:它|这辆车?|吧|了)*$',
        ).hasMatch(s)) {
      raw = declaration.single[1]!.trim();
    } else {
      // Split a location from an imperative, keeping quoted model names intact.
      final sentence = s.split(RegExp(r'[。！!\n]')).last.trim();
      final start = _prefix.firstMatch(sentence)!.end;
      var instruction = sentence.substring(start);
      if (RegExp('去|到|在').hasMatch(sentence.substring(0, start))) {
        instruction = instruction.replaceFirst(
          RegExp(r'^[^，,。！？?]{1,60}?(?:这个店里|这家店里?|店里|车行里?|4[Ss]店?)(?=购?买)'),
          '',
        );
      }
      final buy = _buy.firstMatch(instruction);
      if (buy == null) return null;
      raw = instruction.substring(buy.end).trim();
    }
    final quoted = RegExp(
      r'''^(?:「([^」]+)」|“([^”]+)”|《([^》]+)》|『([^』]+)』|"([^"]+)"|'([^']+)')''',
    ).firstMatch(raw);
    String name;
    if (quoted != null) {
      if (raw
          .substring(quoted.end)
          .replaceFirst(_suffix, '')
          .trim()
          .isNotEmpty) {
        return null;
      }
      name = quoted
          .groups([1, 2, 3, 4, 5, 6])
          .whereType<String>()
          .single
          .trim();
    } else {
      name = raw.replaceFirst(_suffix, '').trim();
      if (RegExp(
        r'''[，,、：“”「」『』《》"'\/]|再买|也买|帮我|买车|给我|你说|有没有|好不好|怎么样|的话|之前|一辆|想买|这辆|那辆|那款|这款|指定的|随便|喜欢|自己选|你选|任意|哪辆|便宜|推荐|元以内''',
      ).hasMatch(name)) {
        return null;
      }
    }
    if (name.isEmpty ||
        name.length > 60 ||
        const {
          '车',
          '汽车',
          '一台车',
          '私家车',
          '辆车',
          '那个',
          '它',
          '辆',
          '这台',
          '那台',
          '新车',
          '车子',
        }.contains(name) ||
        RegExp(r'[\x00-\x1f{}\[\]]').hasMatch(name)) {
      return null;
    }
    return IslandVehicleSession._(name, messageId, at);
  }

  bool matches(String binding, String message, DateTime now) {
    final age = now.difference(at);
    if (message != messageId ||
        age < const Duration(minutes: -1) ||
        age > const Duration(minutes: 15)) {
      return false;
    }
    _binding ??= binding;
    return _binding == binding;
  }

  String get hint =>
      '主人这轮只授权你买一辆「$model」现车自用。使用现有鲸币，不能换币、借款、换车型或登记新车型。'
      '按岛服给出的实际操作购买，重名时核对车行。买到后可接着办首次上牌，按每一步回执分别说明。';

  // DSH renders only the text of a look page. Structured-only pages may be
  // displayed as empty. Give just this turn's planner the verified fields.
  Map<String, Object> get planningEvidence {
    String coins(int value) {
      final fraction = (value % 1000000)
          .toString()
          .padLeft(6, '0')
          .replaceFirst(RegExp(r'0+$'), '');
      return '${value ~/ 1000000}${fraction.isEmpty ? "" : ".$fraction"}';
    }

    final ambiguous =
        _ambiguous ||
        _prices.length > 1 ||
        _listings.length > 1 ||
        _shops.length > 1;
    return {
      '指定车名': model,
      if (_balance != null) '现有鲸币': coins(_balance!),
      if (_owned) '名下已有此车': true,
      if (_plated) '已有车牌': true,
      if (verifiedUnplated) '尚未上牌': true,
      if (ambiguous) '报价或车行不唯一': true,
      if (!ambiguous && _prices.length == 1) '售价鲸币': coins(_prices.single),
      if (!ambiguous && _fees.length == 1) '上牌费鲸币': coins(_fees.single),
      if (!ambiguous && _listings.length == 1) '车型编号': _listings.single,
      if (!ambiguous && _shops.length == 1) '车行': _shops.single,
    };
  }

  void invalidateWallet() {
    _balance = null;
    _unplated = false;
  }

  /// Only authenticated, fresh look responses enter here. Do not extract
  /// prices from model-supplied arguments, conversations or arbitrary notices.
  void observe(String topic, Map response) {
    final mine = topic == '我的';
    if (mine) invalidateWallet();
    if (response['ok'] == false ||
        response['stale'] == true ||
        response['_staleRead'] == true ||
        response['topic'] != null && response['topic'] != topic ||
        !const {'我的', '店', '价', '怎么做', '车行', '车', '车型'}.contains(topic)) {
      return;
    }
    if (mine) {
      _balance = islandMicros(
        IslandWallet.snapshot(response, null)['coinBalance'],
      );
    }
    void amount(Set<int> dest, Object? v) {
      final n = islandMicros(v);
      if (n != null && n >= 0) dest.add(n);
    }

    int matches = 0;
    void scan(Map row, String shop, int depth, {bool owned = false}) {
      if (depth > 4 ||
          row['stale'] == true ||
          row['_staleRead'] == true ||
          row['ok'] == false ||
          row['available'] == false ||
          row['stock'] == 0 ||
          row['sold_out'] == true ||
          const {
            'ad',
            'announcement',
            'notice',
            'promo',
            'board',
          }.contains(row['kind'])) {
        return;
      }
      final here = row['spot'] ?? row['shop'] ?? row['shop_id'] ?? shop;
      final name =
          row['car'] ??
          row['model'] ??
          row['name'] ??
          row['item'] ??
          row['good'];
      if (_modelKey(name) == key) {
        if (mine && (owned || row['owned'] == true)) {
          _owned = true;
          _unplated |= row['plated'] == false || row['plate'] == false;
          _plated |=
              row['plated'] == true ||
              row['plate'] == true ||
              row['plate_no'] is String &&
                  (row['plate_no'] as String).isNotEmpty;
        }
        if (!mine) {
          if (++matches > 1) _ambiguous = true;
          for (final k in [
            'price_coin',
            'cost_coin',
            'amount_coin',
            'price_coins',
            'coin_price',
          ]) {
            amount(_prices, row[k]);
          }
          if (const {'coin', '鲸币'}.contains(row['unit'] ?? row['currency'])) {
            amount(_prices, row['price']);
          }
          final id =
              row['model_id'] ?? row['car_id'] ?? row['item_id'] ?? row['id'];
          if (id != null) _listings.add('$id');
          if ('$here'.isNotEmpty) _shops.add('$here');
        }
      }
      if (_modelKey(name) == key || depth == 0 && topic == '怎么做') {
        for (final k in [
          'plate_fee_coin',
          'plate_cost_coin',
          'plate_price_coin',
        ]) {
          amount(_fees, row[k]);
        }
      }
      for (final k in const [
        'items',
        'cars',
        'vehicles',
        'models',
        'shops',
        'listings',
        'goods',
        'car',
        'vehicle',
        'data',
        'catalog',
        'products',
      ]) {
        final child = row[k];
        for (final entry
            in (child is List ? child : [child]).whereType<Map>()) {
          scan(
            entry,
            '$here',
            depth + 1,
            owned:
                owned ||
                const {'cars', 'vehicles', 'car', 'vehicle'}.contains(k),
          );
        }
      }
    }

    scan(response, '', 0);
    if (const {
      'ad',
      'announcement',
      'notice',
      'promo',
      'board',
    }.contains(response['kind'])) {
      return;
    }
    final text = response['text'];
    if (text is! String) return;
    final label = RegExp.escape(model);
    final price = RegExp(
      r'^(?:[-•·]\s*)?(?:车名|车型|私家车|在售)?[：:\s]*[「“《]?' +
          label +
          r'[」”》]?(?:[：:，,|·—\s]+)(?:售价|价格|标价|售)?[：:\s]*(\d[\d,]*(?:\.\d+)?)\s*(?:枚)?鲸币(?:[。；;]|$)',
      caseSensitive: false,
    );
    final fee = RegExp(
      r'^(?:首次)?上牌(?:费|费用|需要|需|收费)?[：:\s]*(免费|\d[\d,]*(?:\.\d+)?\s*(?:枚)?鲸币)[。]?$',
    );
    for (final line in text.split(RegExp(r'[\n\r]+'))) {
      if (!mine) {
        final p = price.firstMatch(line.trim())?[1];
        if (p != null) amount(_prices, p.replaceAll(',', ''));
      }
      final f = fee.firstMatch(line.trim())?[1];
      if (f != null) {
        amount(_fees, f == '免费' ? 0 : f.replaceAll(RegExp('[,枚鲸币\\s]'), ''));
      }
    }
  }

  static Map? world(Map input) {
    Object? w = input['world'] ?? input;
    if (w is String) {
      try {
        w = jsonDecode(w);
      } on FormatException {
        return null;
      }
    }
    if (w is Map && w['world'] is Map) w = w['world'];
    return w is Map ? w : null;
  }

  IslandVehicleStep? review(Map input) {
    final w = world(input);
    if (w == null) return null;
    final op = _modelKey(w['do']);
    const carTypes = {'car', 'vehicle', '车', '私家车', '汽车', '车型'};
    final target = _modelKey(w['what'] ?? w['asset']);
    final buy = const {
      'buy_car',
      'car_buy',
      'buy_vehicle',
      'vehicle_buy',
      '买车',
      'buy',
      'purchase',
      'acquire',
    }.contains(op);
    if (!buy) {
      if (op == 'fx_buy') {
        return IslandVehicleStep._(this, w, '', '本次购车只使用现有鲸币，不额外兑换。');
      }
      return null;
    }
    final names = [
      for (final k in [
        'car',
        'model',
        'vehicle',
        'item',
        'name',
        'car_name',
        'model_name',
        'goods',
        'good',
        'product',
      ])
        if (w.containsKey(k)) _modelKey(w[k]),
      if (target.isNotEmpty && !carTypes.contains(target)) target,
    ];
    final identifiers = [
      for (final k in ['model_id', 'car_id', 'item_id', 'product_id'])
        if (w.containsKey(k)) '${w[k]}',
    ];
    final sites = [
      for (final k in ['spot', 'shop', 'shop_id', 'store'])
        if (w.containsKey(k)) '${w[k]}',
    ];
    // The grant scopes the specified car only. A normal shop purchase in
    // the same conversation still belongs to the ordinary allowance.
    final ordinaryVerb = const {'buy', 'purchase', 'acquire'}.contains(op);
    final carSelector =
        carTypes.contains(target) ||
        const {
          'car',
          'car_id',
          'car_name',
          'vehicle',
          'vehicle_id',
          'vehicle_name',
          'model',
          'model_id',
          'model_name',
        }.any(w.containsKey) ||
        names.contains(key) ||
        identifiers.any(_listings.contains) ||
        sites.any(_shops.contains);
    if (ordinaryVerb && !carSelector) return null;
    const kind = 'car';
    IslandVehicleStep fail(String why) =>
        IslandVehicleStep._(this, w, kind, why);
    if (_owned) {
      return fail('已有此车，不重复购买。需要时可直接办首次上牌。');
    }
    if (_ambiguous ||
        names.any((n) => n != key) ||
        names.isEmpty && identifiers.isEmpty ||
        identifiers.any((id) => !_listings.contains(id)) ||
        sites.any((s) => _shops.isNotEmpty && !_shops.contains(s)) ||
        _shops.length > 1 ||
        _listings.length > 1) {
      return fail('只能办理主人指定的唯一车型「$model」。名称、编号或车行无法唯一对应，请先核对。');
    }
    const fields = {
      'do',
      'car',
      'vehicle',
      'model',
      'name',
      'item',
      'car_name',
      'model_name',
      'goods',
      'good',
      'product',
      'what',
      'asset',
      'spot',
      'shop',
      'shop_id',
      'store',
      'model_id',
      'car_id',
      'item_id',
      'product_id',
      'qty',
      'quantity',
      'count',
      'n',
      'price_coin',
      'cost_coin',
      'amount_coin',
    };
    if (w.entries.any(
          (e) => !fields.contains(e.key) || e.value is Map || e.value is List,
        ) ||
        w.containsKey('what') && w.containsKey('asset') ||
        [
          'qty',
          'quantity',
          'count',
          'n',
        ].any((k) => w.containsKey(k) && w[k] != 1) ||
        w.containsKey('plate')) {
      return fail('本次只可买一辆现车，不能附带其他操作。');
    }
    // A name is sufficient even when the shop publishes prose only.
    // A quote in the tool arguments cannot override a known listing.
    final price = _prices.singleOrNull;
    if (_prices.length > 1 ||
        price != null &&
            [
              'price_coin',
              'cost_coin',
              'amount_coin',
            ].any((k) => w.containsKey(k) && islandMicros(w[k]) != price)) {
      return fail('车行报价不一致，请核对指定车型。');
    }
    return IslandVehicleStep._(this, w, kind, null);
  }
}

/// Single flat action verified twice (at the tool and immediately before HTTP).
final class IslandVehicleStep {
  IslandVehicleStep._(this.session, Map w, this.kind, this.error)
    : _world = Map.unmodifiable({...w, 'do': w['do'].toString().trim()});
  final IslandVehicleSession session;
  final String kind;
  final String? error;
  final Map _world;
  bool matches(Map row) =>
      error == null &&
      row.length == _world.length &&
      _world.entries.every(
        (e) =>
            row.containsKey(e.key) &&
            (e.key == 'do' ? row[e.key].toString().trim() : row[e.key]) ==
                e.value,
      );
}
