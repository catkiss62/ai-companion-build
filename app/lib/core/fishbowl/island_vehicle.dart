import 'dart:convert';

import 'island_client.dart' show islandMicros;
import 'island_nickname.dart' show islandNameQuotes;
import 'island_wallet.dart';

String _modelKey(Object? value) => value is String
    ? value.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase()
    : '';

/// Mirrors the named-car branch of DSH isCarBuild / carWhat. This is a
/// correlation key for the car, never validation of the island's confirmation
/// protocol. DSH forwards the complete world. Only the island can interpret
/// its options, verify ownership and settle a fee.
String? islandPlateKey(Map row) {
  if (_modelKey(row['do']) != 'build' || row['car'] == null) return null;
  // The plugin uses a non-null selector. Only the server interprets a new
  // selector format. A non-null key only marks separate billing here.
  return _modelKey(row['car']);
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
    '若开车提示需先上牌，按提示确认即可，核实上牌后继续原行程。旧记录待核对时查岛服现状，仍未上牌就可以继续办理，已办妥的无需重复。';

/// Created only from the current private turn. Never sent to the plugin or
/// reconstructed from a model response or conversation history.
final class IslandVehicleSession {
  IslandVehicleSession._(this.model, this.messageId);
  final String model, messageId;
  int? _balance;
  final _prices = <int>{}, _fees = <int>{};
  final _listings = <String>{}, _shops = <String>{};
  // A model, a car and a store item can share a numeric ID without being
  // the same listing. Only associate aliases found together on a fresh row.
  static const _idFields = [
    'model_id',
    'car_id',
    'vehicle_id',
    'item_id',
    'product_id',
  ];
  final _catalog = <(String, String), Set<String>>{};
  static String _id(Object? value) =>
      value is String || value is int ? '$value'.trim() : '';

  Set<String> _modelsFor(String field, String id) =>
      _catalog[(field, id)] ?? _catalog[('id', id)] ?? const {};
  bool _owned = false, _plated = false;
  String? _binding;
  bool get verifiedUnplated => _owned && !_plated && _unplated;
  bool _unplated = false;

  String get key => _modelKey(model);

  // Ignore verbs and clause separators inside names and relayed messages.
  // Resolve a literal only when the owner's imperative selects it as a model.
  static final _quoted = RegExp(
    {...islandNameQuotes, '《': '》'}.entries
        .map((e) {
          final close = RegExp.escape(e.value);
          return '${RegExp.escape(e.key)}[^$close]*$close';
        })
        .join('|'),
  );
  static final _nameLiteral = RegExp(r'^\uE000(\d+)\uE001');
  static final _prefix = RegExp(
    r'^(?:(?:小鲸鱼|亲爱的|老婆|那就|那你|你|现在|直接|赶紧|帮我|给自己|我要你|我同意你|我允许你|我授权你|允许你|授权你|请|可以|就|去|到|在|上|鱼缸岛|鲸鱼岛|岛上|岛里|车行|用鲸币|给你自己|给你|把)[，,\s]*)*',
  );
  static final _buy = RegExp(
    r'^(?:购买|买下|买)(?:一辆|辆|一台|台|一部|部)?\s*(?:车[，,:：\s]+)?(?:(?:名字|车名|车型|名)?(?:是|叫|为)[：:\s]*)?',
  );
  static final _suffix = RegExp(
    r'(?:[，,\s]*(?:这辆车|这款车|这台车|的车|这辆|这款|买回来|买来|买回去|回来|回去|然后|之后|再|并|去|给你|你|自己|开着用|开吧|开车|开|用|上牌照?|吧|啦|哦|了))+$',
  );

  // Check the owner's remaining clauses before extracting the model name.
  // A leading conjunction or an explicit purchase subject does not turn a
  // condition into a new errand. Quoted names and messages are masked first.
  static final _transition = RegExp(r'^(?:但是?|不过|可是|那就)');
  static final _purchaseSubject = RegExp(
    r'^(?:请|我|先)?(取消|撤销|撤回|作废)?'
    r'(?:(?:本次|这次|这笔|刚才|之前)的?)?(?:购车|下单|订单|车型|车名)(?:的?授权)?(?:之?前)?',
  );
  static final _purchaseHold = RegExp(
    r'^(?:请|还是|暂时|我)?(?:需要?|要|得|必须)?先?(?:'
    r'算了|等一等|等等|等我(?:确认|同意|决定)|稍等|别急|'
    // A request for consent is not consent. Keep explicit sequencing tied
    // to the purchase so that "先问我再上牌" only affects registration.
    r'问(?:问|过|一下)?我吧?$|我(?:确认|同意|决定)之?后$|'
    r'(?:问(?:问|过|一下)?我|我(?:确认|同意|决定))(?:之?后|了)?(?:再|才)能?(?:下单|购车|买车|买吧?$)|'
    r'(?:(?:本次|这次)?授权)?(?:已经?)?(?:取消|撤销|撤回|作废)'
    r'(?:(?:刚才|之前|这次|本次)?的?(?:授权|购车|下单|订单))?(?:了|吧)?$|'
    r'(?:车型|车名)?(?:改成|改为|换成|换为)|'
    r'只?(?:询价|问价|报价)(?:吧|就好)?$|'
    r'只?(?:给我看|让我看|看|查|报|问问?)(?:看|一下)?(?:这辆车的?|车的?)?(?:报价|价格|价钱|多少钱|车价))',
  );

  static IslandVehicleSession? fromOwner(
    String user, {
    required String messageId,
  }) {
    if (messageId.isEmpty ||
        user.isEmpty ||
        user.contains(RegExp(r'[\uE000\uE001]'))) {
      return null;
    }
    final literals = <String>[];
    final text = user
        .trim()
        .replaceFirst(RegExp(r'[。！!~～\s]+$'), '')
        .replaceAllMapped(_quoted, (match) {
          final value = match[0]!;
          literals.add(value.substring(1, value.length - 1).trim());
          return '\uE000${literals.length - 1}\uE001';
        });
    // Scope the grant to a direct command, not to keywords elsewhere in the
    // message. A budget, a different errand or future travel plans may share
    // this turn. Quoted messages, forecasts and discussions cannot grant it.
    if (!RegExp(
      r'辆|购车|车行|买车|车款|车型|车名|车的名字|这台车|这款车|的车|上牌|自己开|给你开',
    ).hasMatch(text)) {
      return null;
    }

    final sentences = text.split(RegExp(r'[。！!；;\n]+'));
    final buying = RegExp(r'购买|买下|买(?:一?[辆台部]|车)|买\s*\uE000');
    final instructions = sentences.where(buying.hasMatch).toList();
    if (instructions.length > 1 ||
        RegExp(
          r'(?:先别|别|不(?:要|用|许|必)?|暂缓|取消|撤回)(?:再|去|给自己|在岛上)?(?:购买|买|下单|提交|购车)|(?:两|二|多|[2-9])辆|(?:另|再)买(?:一?[辆台部]|车)',
        ).hasMatch(text)) {
      return null;
    }
    final s = (instructions.singleOrNull ?? sentences.last).trim();
    // A purchase embedded in a relayed message must never grant permission.
    final offset = buying.firstMatch(s)?.start ?? s.indexOf('买');
    if (offset < 0) return null;
    // Inspect the continuation before the parser discards later clauses.
    // A separate relay or trip has its own cancellation scope.
    final rest = text.substring(text.indexOf(s) + offset);
    var purchaseScope = true;
    for (final piece in rest.split(RegExp(r'[，,。；;！!\n]+')).skip(1)) {
      final clause = piece
          .replaceAll(RegExp(r'\s+'), '')
          .replaceFirst(_transition, '');
      final subject = _purchaseSubject.firstMatch(clause);
      if (subject != null) {
        // An explicit vehicle instruction can resume this scope after a
        // separate errand. Revocation can precede or follow the object.
        if (subject[1] != null) return null;
        purchaseScope = true;
      }
      final instruction = clause.substring(subject?.end ?? 0);
      if (purchaseScope && _purchaseHold.hasMatch(instruction)) return null;
      if (RegExp(r'私信|带话|发消息|约见|出行|前往|出发|目的地').hasMatch(instruction)) {
        purchaseScope = false;
      }
    }
    final lead = s.substring(0, offset);
    if (RegExp(r'(?:^|[，,])\s*(?:假如|假设|比如|举例|如果|明天|下次|等我)').hasMatch(lead)) {
      return null;
    }
    final relay = RegExp('告诉|转告|转发|私信|说').allMatches(lead).lastOrNull;
    if (relay != null &&
        !lead.substring(relay.end).contains('\uE001') &&
        !RegExp(
          r'(?:别|不要|不用|不必)(?:发|给她发)?$',
        ).hasMatch(lead.substring(0, relay.start))) {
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
      // Keep a quoted model and optional dealer location together. Strip
      // later clauses, not the owner's own condition or question.
      final request = s
          .substring(1 + s.lastIndexOf(RegExp('[，,]'), offset))
          .trim();
      final start = _prefix.firstMatch(request)!.end;
      var instruction = request.substring(start);
      if (RegExp('去|到|在').hasMatch(request.substring(0, start))) {
        instruction = instruction.replaceFirst(
          RegExp(r'^[^，,。！？?]{1,60}?(?:这个店里|这家店里?|店里|车行里?|4[Ss]店?)(?=购?买)'),
          '',
        );
      }
      final buy = _buy.firstMatch(instruction);
      if (buy == null) return null;
      raw = instruction.substring(buy.end).trim();
      final sep = raw.indexOf(RegExp('[，,]'));
      if (sep >= 0) {
        if (RegExp(
          r'^[，,]\s*(?:还是|或|换成|改成|先等|稍等|等我|等等|别急|明天再|下次再|先别下单|先不买|不要提交|有条件才|可以吗|行吗|好吗|好不)',
        ).hasMatch(raw.substring(sep))) {
          return null;
        }
        raw = raw.substring(0, sep);
      }
      if (RegExp(r'如果|还是|或者|[？?]|吗$|么$').hasMatch(raw)) return null;
    }
    final quoted = _nameLiteral.firstMatch(raw);
    String name;
    if (quoted != null) {
      if (raw
          .substring(quoted.end)
          .replaceFirst(_suffix, '')
          .trim()
          .isNotEmpty) {
        return null;
      }
      name = literals[int.parse(quoted[1]!)];
    } else {
      if (raw.contains('\uE000')) return null;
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
    return IslandVehicleSession._(name, messageId);
  }

  bool matches(String binding, String message) {
    // A grant is bound to this message and island binding, not a countdown.
    // Cancellation and restore epochs are checked by the active call.
    if (message != messageId) return false;
    _binding ??= binding;
    return _binding == binding;
  }

  String get hint =>
      '主人这轮授权你买一辆「$model」自用。按需换鲸币，不能借款、换车型或经营车行。'
      '按岛服给出的实际操作购买。买到后可接着办首次上牌，按每一步回执分别说明。';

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

    return {
      '指定车名': model,
      if (_balance != null) '现有鲸币': coins(_balance!),
      if (_owned) '名下已有此车': true,
      if (_plated) '已有车牌': true,
      if (verifiedUnplated) '尚未上牌': true,
      if (_prices.length > 1) '见过的售价鲸币': _prices.map(coins).toList(),
      if (_prices.length == 1) '售价鲸币': coins(_prices.single),
      if (_fees.length == 1) '上牌费鲸币': coins(_fees.single),
      if (_listings.length == 1) '车型编号': _listings.single,
      if (_shops.length == 1) '车行': _shops.single,
    };
  }

  void invalidateWallet() {
    _balance = null;
    _owned = _plated = _unplated = false;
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
      final rowModel = _modelKey(name);
      if (!mine && rowModel.isNotEmpty) {
        final ids = {
          for (final field in _idFields)
            if (_id(row[field]).isNotEmpty) field: _id(row[field]),
        };
        if (ids.isEmpty && _id(row['id']).isNotEmpty) {
          ids['id'] = _id(row['id']);
        }
        for (final e in ids.entries) {
          (_catalog[(e.key, e.value)] ??= <String>{}).add(rowModel);
        }
        if (rowModel == key && ids.isNotEmpty) _listings.add(ids.values.first);
      }
      if (rowModel == key) {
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
    Object? w = input['world'];
    if (w is String) {
      try {
        w = jsonDecode(w);
      } on FormatException {
        w = null;
      }
    }
    if (w is Map && w['world'] is Map) w = w['world'];
    // DSH worldOf falls back to the flat command when the wrapper is invalid.
    return w is Map
        ? w
        : input['do'] != null
        ? input
        : null;
  }

  IslandVehicleStep? review(Map input) {
    final w = world(input);
    if (w == null) return null;
    final action = _modelKey(w['do'] ?? w['action']);
    final op = action.startsWith('shop_')
        ? action.substring(5)
        : action == 'act'
        ? _modelKey(w['what'])
        : action;
    const carTypes = {'car', 'vehicle', '车', '私家车', '汽车', '车型'};
    final target = _modelKey(
      action == 'act' ? w['asset'] : w['what'] ?? w['asset'],
    );
    final ordinaryVerb = const {'buy', 'purchase', 'acquire'}.contains(op);
    if (!ordinaryVerb &&
        !const {
          'buy_car',
          'car_buy',
          'buy_vehicle',
          'vehicle_buy',
          '买车',
        }.contains(op)) {
      return null;
    }
    final names = [
      for (final k in [
        'car',
        'model',
        'vehicle',
        'vehicle_name',
        'item',
        'name',
        'car_name',
        'model_name',
        'goods',
        'good',
        'product',
      ])
        if (_modelKey(w[k]).isNotEmpty) _modelKey(w[k]),
      if (target.isNotEmpty && !carTypes.contains(target)) target,
    ];
    final identifiers = [
      for (final k in _idFields)
        if (_id(w[k]).isNotEmpty) _modelsFor(k, _id(w[k])),
    ];
    // A dealer can sell ordinary items too. Quote amounts, multiple shops
    // selling the same model, or a cached garage never grant or veto a buy.
    final carSelector =
        carTypes.contains(target) ||
        carTypes.contains(_modelKey(w['asset'])) ||
        const {
          'car',
          'car_id',
          'car_name',
          'vehicle',
          'vehicle_id',
          'vehicle_name',
        }.any((k) => w[k] != null && w[k] != '') ||
        names.contains(key) ||
        identifiers.any((models) => models.contains(key));
    if (ordinaryVerb && !carSelector) return null;
    const kind = 'car';
    IslandVehicleStep fail(String why) => IslandVehicleStep._(this, kind, why);
    if (identifiers.any((models) => models.any((model) => model != key))) {
      return fail('车行返回的编号与指定车型有冲突。请重新核对「$model」的在售记录，再用对应车名或编号购买。');
    }
    if (names.isNotEmpty
        ? names.any((n) => n != key)
        : identifiers.isEmpty || identifiers.any((models) => models.isEmpty)) {
      return fail('本次只授权购买主人指定的「$model」。请按车名或岛服给出的对应编号购买。');
    }
    // An owner grant covers one car. Do not prescribe the dealer's
    // confirmation fields or require every extension to be a scalar.
    if (const {
      'qty',
      'quantity',
      'count',
      'n',
    }.any((k) => w[k] != null && islandMicros(w[k]) != 1000000)) {
      return fail('本次只授权购买一辆。');
    }
    return IslandVehicleStep._(this, kind, null);
  }
}

/// The purchase must still refer to the same owner-authorized model when
/// DSH dispatches it. Dealer metadata may change during the round trip.
final class IslandVehicleStep {
  IslandVehicleStep._(this.session, this.kind, this.error);
  final IslandVehicleSession session;
  final String kind;
  final String? error;

  bool matches(Map row) {
    if (error != null || kind != 'car') return false;
    final current = session.review(row);
    return current != null && current.kind == kind && current.error == null;
  }
}
