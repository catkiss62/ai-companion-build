import 'dart:convert';

import 'island_client.dart' show islandMicros;
import 'island_wallet.dart';

/// Created only from the current private turn. Never sent to the plugin or
/// reconstructed from a model response or conversation history.
final class IslandVehicleSession {
  IslandVehicleSession._(this.model, this.messageId, this.at, this.plateOnly);
  final String model, messageId;
  final DateTime at;
  final bool plateOnly;
  int? _balance;
  final _prices = <int>{}, _fees = <int>{};
  final _listings = <String>{}, _shops = <String>{};
  bool _owned = false, _plated = false, _ambiguous = false;
  String? _binding;
  bool get verifiedUnplated => _owned && !_plated && _unplated;
  bool _unplated = false;

  static String _name(Object? value) => value is String
      ? value.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase()
      : '';
  String get key => _name(model);

  static final _prefix = RegExp(
    r'^(?:(?:小鲸鱼|亲爱的|老婆|那就|那你|你|现在|直接|赶紧|帮我|给自己|我要你|我同意你|我允许你|我授权你|允许你|授权你|请|可以|就|去|到|在|上|鱼缸岛|鲸鱼岛|岛上|岛里|车行|用鲸币|给你自己|给你|把)[，,\s]*)*',
  );
  static final _buy = RegExp(
    r'^(?:购买|买下|买)(?:一辆|辆|一台|台|一部|部)?\s*(?:车[，,:：\s]+)?(?:(?:名字|车名|车型|名)?(?:是|叫|为)[：:\s]*)?',
  );
  static final _plate = RegExp(
    r'^(?:给|为)?(.+?)\s*(?:继续|补办|办理|去)?(?:上牌照?|车牌)吧?$',
  );
  static final _suffix = RegExp(
    r'(?:[，,\s]*(?:这辆车|这款车|这台车|的车|这辆|这款|买回来|买来|买回去|回来|回去|然后|之后|再|并|去|给你|你|自己|开着用|开吧|开车|开|用|上牌照?|吧|啦|哦|了))+$',
  );

  static IslandVehicleSession? fromOwner(
    String user, {
    required String messageId,
    required DateTime at,
  }) {
    var s = user.trim().replaceFirst(RegExp(r'[。！!~～\s]+$'), '');
    if (messageId.isEmpty ||
        s.isEmpty ||
        s.length > 160 ||
        RegExp(
          r'[\n？?；;。]|假如|如果|能否|能不能|要不要|不买|先别|不用|不要|别买|暂缓|等等|等我|能买|吗$|么$|试试能|还是|或者|两辆|多辆|明天|下次|只看|报价|预算|至多|最多|不超过|鲸币以内',
        ).hasMatch(s)) {
      return null;
    }
    // Buying coffee, tickets or a gift must not enter the car path.
    if (!RegExp(r'辆|购车|车行|买车|车款|车型|车名|这台车|这款车|的车|上牌|自己开|给你开').hasMatch(s)) {
      return null;
    }
    s = s.replaceFirst(_prefix, '');
    final buy = _buy.firstMatch(s);
    final plate = buy == null ? _plate.firstMatch(s) : null;
    if (buy == null && plate == null) return null;
    final raw = buy == null ? plate![1]!.trim() : s.substring(buy.end).trim();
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
    return IslandVehicleSession._(name, messageId, at, plate != null);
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
      '主人这轮指定的车名是「$model」。${plateOnly ? "只补办该车首次上牌，不能购车" : "只授权你买一辆同名现车自用，按需要接着办首次上牌"}。'
      '用官方查看工具查「我的」「怎么做」「店」或「价」中的实际报价，按岛服现场步骤行动。只用现有鲸币，不能换币、借款、换车型或登记新车型。'
      '有重名、缺价或缺钱就告诉主人。已买过就不再买。购车和首次上牌不占日常额度，每次提交前刷新「我的」。'
      '买到后如需上牌用 {"do":"build","car":"指定车名","plate":true}。按每一步回执分别说明，提交待核对不等于已完成。';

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
      if (!ambiguous && _fees.length == 1) '首次上牌鲸币': coins(_fees.single),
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
      if (_name(name) == key) {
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
      if (_name(name) == key || depth == 0 && topic == '怎么做') {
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
    final op = _name(w['do']);
    final plate = op == 'build' && w['car'] != null;
    const carTypes = {'car', 'vehicle', '车', '私家车', '汽车', '车型'};
    final target = _name(w['what'] ?? w['asset']);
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
    if (!plate && !buy) {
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
        if (w.containsKey(k)) _name(w[k]),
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
    final kind = plate ? 'plate' : 'car';
    IslandVehicleStep fail(String why) =>
        IslandVehicleStep._(this, w, kind, why);
    if (plateOnly && !plate || !plate && _owned || plate && _plated) {
      return fail('已有车辆或授权仅限补牌，请核对「我的」，不重复购买或上牌。');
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
      'plate',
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
        (plate
            ? w['plate'] != true || _name(w['car']) != key
            : w.containsKey('plate'))) {
      return fail('本次只可买一辆现车或单独首次上牌，不能附带其他操作。');
    }
    final price = (plate ? _fees : _prices).singleOrNull;
    if (price == null ||
        !plate && price == 0 ||
        [
          'price_coin',
          'cost_coin',
          'amount_coin',
        ].any((k) => w.containsKey(k) && islandMicros(w[k]) != price)) {
      return fail('请先查店铺或「怎么做」核对${plate ? "上牌费" : "指定车型的鲸币售价"}，不采用估价。');
    }
    if (_balance == null || _balance! < price) {
      return fail(
        _balance == null ? '需重新查「我的」核实现有鲸币，再继续该步骤。' : '现有鲸币不足，不用饭票补兑。',
      );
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
