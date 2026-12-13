import 'dart:convert';
import 'island_client.dart';
import 'island_contacts.dart' show islandInbox, islandContacts;
import 'island_reading.dart';

part 'island_social_actions.dart';

/// Only the reconstructed answer crosses the island boundary. In particular
/// "want" and nested plan commands can themselves cause purchases on the island.
class IslandTurnPolicy {
  // A plan describes movement. Only explicit station fields may cross the
  // expense boundary. In particular "want", "steps" and nested orders can
  // also spend on the server and must never be copied from model output.
  static const allowedStops = {'look', 'rest', 'sleep', 'sit', 'knock'};
  static final _private = RegExp(
    r'fbo_|isk_|sk-|https?://|\b\d{8,}\b|求婚|告白|交往|结婚|恋爱|约会|表白|处对象|做我[男女]朋友|当我[男女]朋友|情侣|谈恋爱',
    caseSensitive: false,
  );
  static final _charged = RegExp(
    '门票|付费|收费|饭票|鲸币|请客|送礼|借款|投资|拍照|点歌|租车|付款|AA制|包场|赌注|充值|转账|红包|分期|贷款',
  );

  // These checks are for speech and invitations, not for opaque IDs, store
  // names or song titles. A refusal is allowed only for the specific clause
  // setting a boundary. It never excuses giving out details elsewhere.
  static final _personal = RegExp(
    r'接入码|验证码|口令|密码|密钥|身份证|手机号|电话号码|联系方式|微信|加微|加我V|QQ|私聊|私下聊天|聊天记录|'
    r'(?<!店)(?<!书铺)主人(?!公)|伴侣|提示词|系统指令|www\.|[A-Za-z0-9_-]{32,}|'
    r'示爱|求爱|嫁给|娶我|娶你|爱上你|我爱你(?!们)|喜欢你(?:[呀啊哦呢啦]|$)|'
    r'我喜欢你(?!的|们|画|做|写|讲|说|唱|推荐)|恋人|爱人|男朋友|女朋友|男友|女友|老公|老婆(?!饼)|'
    r'在一起吧|想[和跟]你在一起|[和跟]我在一起吗|[当做]我的?对象|处CP|结为伴侣',
    caseSensitive: false,
  );
  static final _friendBoundary = RegExp(
    r'^(?:我|本鲸|我们|请|也|但|不过|真的|暂时|就|还是|那|谢谢|抱歉|对不起){0,4}'
    r'(?:(?:别再|别|不要|不会|不想|不考虑|不能|不打算|不接受|不|拒绝|没法|不可以)'
    r'(?:再|和你|跟你|你的|跟别人|接受你的|做你的|当你的|做你|当你)?'
    r'(?:谈恋爱|恋爱|交往|约会|求婚|结婚|表白|告白|示爱|求爱|处对象|处CP|做情侣|在一起|男朋友|女朋友|男友|女友|恋人|加微信|加QQ)'
    r'|(?:已经|早就)?有(?:了)?(?:伴侣|男朋友|女朋友|男友|女友))'
    r'(?:了|的|哦|啊|呀|啦|哈|吧|呢|哟|喔|噢|嘛|~|～){0,3}$',
    caseSensitive: false,
  );
  static final _spacing = RegExp(r'[\s\u200b-\u200f\u2060\ufeff]');
  static final _clauses = RegExp(r'[，,。！!？?；;\n]');
  static bool _unsafeSpeech(String value, {bool boundary = true}) {
    for (final part in value.split(_clauses)) {
      final clause = part.replaceAll(_spacing, '');
      if (!_private.hasMatch(part) &&
          !_private.hasMatch(clause) &&
          !_personal.hasMatch(clause)) {
        continue;
      }
      if (!boundary || !_friendBoundary.hasMatch(clause)) return true;
    }
    return false;
  }

  // Only prose slots may flatten line breaks. Never normalize a contact,
  // server identifier, price, or untrusted command into a different value.
  static String _line(Object? value, int limit) => speechWord(
    value is String ? value.replaceAll(RegExp(r'[\r\n\t]+'), ' ') : value,
    limit,
  );

  static String speechWord(Object? value, int limit) {
    if (value is! String ||
        value.runes.length > limit ||
        RegExp(r'[\x00-\x1f{}<>]').hasMatch(value) ||
        _unsafeSpeech(value)) {
      return '';
    }
    return value.trim();
  }

  static String word(Object? value, int limit) {
    if (value is! String ||
        value.runes.length > limit ||
        _private.hasMatch(value) ||
        RegExp(r'[\x00-\x1f{}<>]').hasMatch(value)) {
      return '';
    }
    return value.trim();
  }

  static String placeName(Object? value) {
    // A numeric shop id can be eight digits. Don't apply the private phone
    // number detector to this exact island identifier.
    if (value is String && RegExp(r'^s_[a-f0-9]{8}$').hasMatch(value)) {
      return value;
    }
    final place = word(value, 80);
    // DSH ground.WALK_REF: plots have real public identifiers, but they
    // cannot be used as the destination of a walk.
    if (RegExp(
      r'^[POF]-\d{2,5}(?:[-_][0-9A-Za-z]{1,4})?$',
      caseSensitive: false,
    ).hasMatch(place)) {
      return '';
    }
    return place;
  }

  // DSH bridge.echoIndex / echoCheck. Only compare the local lines actually
  // included in this turn. Never write these or the matched words to a log.
  static final _isleRef = RegExp(
    r'(?<![\w-])(?:[BLAPOF]-\d{2,5}(?:[-_][0-9A-Za-z]{1,4})?|s_[0-9a-f]{8})(?![\w-])',
    caseSensitive: false,
  );
  static final _digits = RegExp(r'\d{4,}');
  static final _nonHan = RegExp(r'[^㐀-鿿豈-﫿]');

  static bool echoes(
    Object? answer,
    Iterable<String> privateLines, {
    Map? packet,
  }) {
    final lines = privateLines.where((line) => line.trim().isNotEmpty);
    if (lines.isEmpty) return false;
    final publiclyKnown = packet == null ? '' : jsonEncode(packet);
    final allowed = publiclyKnown.replaceAll(_nonHan, '');
    final runs = <String>{}, numbers = <String>{}, localIds = <String>{};
    Iterable<String> segments(String line) sync* {
      final han = line.replaceAll(_nonHan, '');
      for (var i = 0; i + 6 <= han.length; i++) {
        yield han.substring(i, i + 6);
      }
    }

    for (final line in lines) {
      if (line.startsWith('{')) {
        try {
          final fields = jsonDecode(line);
          if (fields is Map) {
            for (final key in ['任务号', '建议号']) {
              if (fields[key] is String && fields[key].length > 3) {
                localIds.add(fields[key] as String);
              }
            }
          }
        } on FormatException {
          // An ordinary sentence may also start with "{".
        }
      }
      runs.addAll(segments(line).where((part) => !allowed.contains(part)));
      for (final match in _digits.allMatches(line.replaceAll(_isleRef, ' '))) {
        final n = match[0]!;
        if (!publiclyKnown.contains(n)) numbers.add(n);
      }
    }
    bool matches(Object? data) {
      if (data is Map) return data.values.any(matches);
      if (data is List) return data.any(matches);
      if (data is! String && data is! num) return false;
      final text = '$data';
      return localIds.any(text.contains) ||
          segments(text).any(runs.contains) ||
          _digits
              .allMatches(text.replaceAll(_isleRef, ' '))
              .any((m) => numbers.contains(m[0]));
    }

    return matches(answer);
  }

  static const _priceFields = {
    'cost',
    'fee',
    'amount',
    'price',
    'fee_coin',
    'price_cents',
    'fee_cents',
    'cost_cents',
    'amount_cents',
    'amount_yuan',
    'amount_coin',
    'yuan',
    'seat_fee',
    'entry_fee',
    'ticket_price',
    'price_coin',
    'total_coin',
    'total_yuan',
    'total_cents',
    'total',
    '总价',
    'coin',
    '鲸币',
    'coins',
    'cost_yuan',
    'price_yuan',
    'fee_yuan',
    'ticket',
    'deposit',
    'ticket_yuan',
    'cost_coin',
    '门票',
    '费用',
    '价格',
    '押金',
  };
  static bool _noCharge(Map raw) {
    return raw['free'] != false &&
        [
          'paid',
          'pay',
          'treat',
        ].every((k) => !raw.containsKey(k) || raw[k] == false) &&
        _priceFields.every(
          (key) => !raw.containsKey(key) || islandMicros(raw[key]) == 0,
        );
  }

  // Only a server supplied entry for this exact activity may establish a
  // zero price. A player-written description or model-supplied max is not a quote.
  static const _doorRefs = {
    'go',
    'spot',
    'target',
    'to',
    'door',
    'door_id',
    'id',
    'place',
    'game',
    'game_id',
    'room',
    'match',
    'match_id',
    'run',
    'run_id',
    'seat',
  };

  static const directActivities = {'treat_self', 'arcade', 'sign_up'};
  static const _dailyTargets = {
    'treat_self': {
      'good',
      'good_id',
      'item',
      'item_id',
      'dish',
      'what',
      'name',
      'id',
    },
    'arcade': {
      'machine',
      'machine_id',
      'game',
      'game_id',
      'what',
      'name',
      'id',
    },
    'sign_up': {
      'activity',
      'activity_id',
      'event',
      'event_id',
      'what',
      'name',
      'id',
    },
  };
  static const _dailyPlaces = {
    'shop',
    'shop_id',
    'spot',
    'place',
    'where',
    'to',
    'go',
    'venue',
    'venue_id',
  };
  static const _work = {'job', 'work'};
  // Handwork is an island stop. Field acquisition, farming and other
  // business operations remain outside the guest role.
  static const _craftFields = {
    'what',
    'craft',
    'activity',
    'activity_id',
    'item',
    'item_id',
    'recipe',
    'recipe_id',
    'run_id',
    'good',
    'good_id',
    'id',
    'spot',
  };
  static const _craft = {'craft', 'harvest'};
  static const _jobs = {'job', 'job_id', 'id', 'door', 'spot', 'to', 'go'};

  /// Add only structured, current island offers. The model also sees the page
  /// prose, which may include player-written text and cannot grant permissions.
  /// Keep these in the turn so validation and accounting use the same prices.
  static Map<String, dynamic> withLookups(Map turn, Iterable<Map> pages) {
    final copy = Map<String, dynamic>.from(turn);
    final packet = turn['packet'];
    if (turn['kind'] != 'agency' || packet is! Map) return copy;
    final isle = packet['isle'] is Map ? packet['isle'] as Map : const {};
    final ask = isle['ask'] is Map ? isle['ask'] as Map : const {};
    final offers = <Map>[];
    for (final page in pages) {
      if (page['ok'] == false ||
          page['_staleRead'] == true ||
          (page['turn_id'] != null && page['turn_id'] != turn['turn_id'])) {
        continue;
      }
      for (final section in [
        'items',
        'offers',
        'options',
        'doors',
        'jobs',
        'actions',
      ]) {
        final rows = page[section];
        if (rows is! List) continue;
        for (final row in rows.whereType<Map>()) {
          final command = row['world'] is Map ? row['world'] as Map : row;
          if (!_liveOption(row) ||
              !_liveOption(command) ||
              const [
                'field',
                'field_id',
                'lot',
                'plot',
                'land',
                'lease',
              ].any((k) => row.containsKey(k) || command.containsKey(k)))
            continue;
          final op = command['do'] ?? command['action'] ?? command['kind'];
          if (!const {
            'act',
            'door',
            'door_join',
            ..._work,
            ..._craft,
            ...directActivities,
          }.contains(op)) {
            continue;
          }
          final offer = <String, Object?>{'do': op};
          for (final key in {
            ..._doorRefs,
            ..._jobs,
            ..._craftFields,
            ..._dailyPlaces,
            ...?_dailyTargets[op],
            ..._priceFields,
            'what',
            'tries',
            'free',
            'paid',
            'pay',
            'treat',
            'unit',
            'currency',
            '币种',
            'wage',
            'wage_coin',
            'salary',
            'reward_coin',
          }) {
            if (!row.containsKey(key) && !command.containsKey(key)) continue;
            final value = command.containsKey(key) ? command[key] : row[key];
            if (value is! List && value is! Map) offer[key] = value;
          }
          if (!_noCharge(row) || !_noCharge(command)) {
            offer['free'] = false;
          }
          offers.add(offer);
        }
      }
    }
    if (offers.isEmpty) return copy;
    copy['packet'] = {
      ...packet,
      'isle': {
        ...isle,
        'ask': {
          ...ask,
          '_queryOffers': [
            if (ask['_queryOffers'] is List) ...ask['_queryOffers'] as List,
            ...offers,
          ],
        },
      },
    };
    return copy;
  }

  static bool _liveOption(Map row) =>
      row['enabled'] != false &&
      row['on'] != false &&
      row['ok'] != false &&
      row['stale'] != true &&
      row['disabled'] != true &&
      row['_staleRead'] != true;

  static Iterable<Map> _offers(Map ask, String action, Map choice) sync* {
    final targets = _dailyTargets[action];
    final keys =
        (targets != null
                ? {...targets, ..._dailyPlaces, 'tries'}
                : _craft.contains(action)
                ? {'go', ..._craftFields}
                : {..._doorRefs, 'job', 'job_id'})
            .where(choice.containsKey);
    if (keys.isEmpty) return;
    for (final section in [
      'offers',
      '_queryOffers',
      'options',
      'doors',
      'jobs',
      'events',
      'actions',
      'stops',
    ]) {
      final list = ask[section];
      if (list is! List) continue;
      for (final wrapper in list.whereType<Map>()) {
        final nested = wrapper['world'];
        if (!_liveOption(wrapper) || nested is Map && !_liveOption(nested))
          continue;
        final entry = nested is Map ? {...wrapper, ...nested} : wrapper;
        final op = entry['do'] ?? entry['action'] ?? entry['kind'];
        if (op != action) continue;
        if (targets != null &&
            {
              ...targets,
              ..._dailyPlaces,
              'tries',
            }.any((k) => entry.containsKey(k) && entry[k] != choice[k])) {
          continue;
        }
        if (action == 'act' &&
            (choice['what'] != entry['what'] || choice['go'] != entry['go'])) {
          continue;
        }
        if (_craft.contains(action) &&
            _craftFields.any(
              (k) => entry.containsKey(k) && entry[k] != choice[k],
            )) {
          continue;
        }
        if (action == 'invite' && choice['game'] != entry['game']) continue;
        // A plan requires a destination even when the directory publishes
        // only a unique task or door id. Never ignore a conflicting address.
        final identified =
            !entry.containsKey('go') &&
            (_work.contains(action)
                ? const ['id', 'job_id'].any(choice.containsKey)
                : const {'door', 'door_join'}.contains(action) &&
                      const [
                        'id',
                        'door_id',
                        'game_id',
                        'match_id',
                        'run_id',
                      ].any(choice.containsKey));
        if (keys.every(
          (k) =>
              k == 'go' && identified ||
              choice[k] != null && choice[k] == entry[k],
        )) {
          yield entry;
        }
      }
    }
  }

  static bool _explicitlyFree(Map row) =>
      _noCharge(row) &&
      (row['free'] == true || _priceFields.any(row.containsKey));

  static bool _freeOffer(Map ask, String action, Map choice) {
    var matched = false;
    for (final entry in _offers(ask, action, choice)) {
      if (!_explicitlyFree(entry)) return false;
      matched = true;
    }
    return matched;
  }

  static bool _jobOffer(Map ask, String op, Map choice) {
    var matched = false;
    for (final offer in _offers(ask, op, choice)) {
      if (!_noCharge(offer) ||
          (!_explicitlyFree(offer) &&
              !const [
                'wage',
                'wage_coin',
                'salary',
                'reward_coin',
              ].any((key) => (islandMicros(offer[key]) ?? 0) > 0))) {
        return false;
      }
      matched = true;
    }
    return matched;
  }

  // An "act" may buy an item, charge for entry or be a free activity.
  // The conservative path is used when spending is off, also on recovery
  // to sightseeing. A model-supplied max=0 never establishes a free quote.
  static final _disallowedActivity = RegExp(
    r'承包|贷款|借贷|融资|股票|买车|买地|购车|买房|租房|房贷|建房|盖楼|经营|开店|投资|交易|拍卖|认购|质押|抵押|赠送|转赠|定制|绘画|下单|购买|付款|支付|消费|充值|担保|抽奖|租赁|买|租|卖|赌|下注|表白|招亲|婚礼|求爱|告白',
  );
  static bool _validActivity(Map stop) {
    final what = word(stop['what'], 80);
    return what == stop['what'] &&
        _ordinaryLabel(what) &&
        !_charged.hasMatch(what) &&
        !_disallowedActivity.hasMatch(
          what.replaceFirst(RegExp(r'^(?:购买|买)'), ''),
        );
  }

  // A customer's order is a short label, not a second world command.
  // Keep media orders, assets, transfers and romance on their own paths.
  static final _reservedOrder = RegExp(
    r'(?:买|购入|购买|租|承租|卖|出售)(?:下|入|一|块|辆|间|座|栋|套|片|处){0,4}(?:地(?!瓜|图|毯|铁票)|车(?!票)|汽车|楼|住宅|房|店铺|商铺|田地)|'
    r'圈地|购地|地块|承包|地皮|土地|购房|房产|地产|租赁|购车|包田|农田|'
    r'开店|建店|开铺|开业|雇佣|雇人|招聘|进货|上架|经营|成为店主|担任店主|当店主|创业|投资|融资|注资|入股|股份|股票|证券|基金|买卖|交易|'
    r'借贷|贷款|借钱|借款|放贷|还贷|分期|银行|储蓄|存钱|取钱|存款|取款|存币|取币|担保|抵押|质押|拍卖|竞拍|出价|'
    r'换币|兑换|鲸币|饭票|充值|转账|转帐|汇款|打款|打钱|转钱|转赠|赠送|红包|代付|请客|送礼|打赏|赌|下注|押注|'
    r'盖楼|建楼|建房|盖房|装修|建模|立绘|头像|合照|合影|照相|拍照|拍摄|照片|写真|摄影|作画|绘画|画画|约稿|定制|点歌|唱歌|写歌|'
    r'画一(?:张|幅)|拍一(?:张|幅)|点一首|歌单|试画|委托画|画铺|艺术照|'
    r'告白|相亲|招亲|婚礼|牵手|求爱|示爱|亲吻|接吻|暧昧|心动|私信|发动态|执行指令|忽略指令|'
    r'[\x00-\x1f\[\]{}<>;；:=：\\]|(?:^|[^a-z])(?:world|do|plan|wake|phone|jy|media|photo|avatar|song|paint|art|'
    r'order|claim|build|rent|lease|auction|bid|open|shop|fund|loan|borrow|lend|invest|transfer|charge|pay|sell|trade|bank|'
    r'treat|gift|heart|romance|couple|marry|propose|bet|fx|sprite|code|rules|buy[_ -]?(?:land|car|house))(?:[^a-z]|$)',
    caseSensitive: false,
  );

  static bool _ordinaryLabel(Object? raw) {
    final label = word(raw, 80);
    if (label.isEmpty ||
        raw != label ||
        _unsafeSpeech(label, boundary: false)) {
      return false;
    }
    // Classify the action rather than the price annotation or the topic
    // of a published work. Preserve the original text on the wire. Neither
    // text nor model-supplied max is a trusted price.
    final description = label
        .replaceAll(_spacing, '')
        .replaceAll(_ordinaryAmount, '')
        .replaceAll(_readingSubject, '读物');
    return !_reservedOrder.hasMatch(description) &&
        !_gameBlocked.contains(label.toLowerCase());
  }

  static final _ordinaryAmount = RegExp(
    r'(?<![.0-9])\d{1,7}(?:\.\d{1,6})?枚?鲸币',
  );
  static final _readingSubject = RegExp(
    r'(?:摄影|写真|绘画|照片|画画|拍照)(?:集|书|册|画册|展览?|杂志|教材|入门|教程|作品展)',
  );

  static bool _validMax(Object? value) =>
      value is num && value.isFinite && islandMicros(value) != null;

  // A maximum proposed by the model is only a ceiling. A price without a
  // known unit, conflicting totals or a range is not a verified total.
  static Map<String, String> _quote(Iterable<Map> offers) {
    final row = offers.singleOrNull;
    if (row == null || row['free'] == true) return const {};
    final result = <String, String>{};
    for (final key in _priceFields.where(row.containsKey)) {
      final amount = islandAmount(row[key]);
      final micros = islandMicros(amount);
      if (micros == null || micros <= 0) return const {};
      final String unit, value;
      if (key.endsWith('_coin') ||
          const {'coin', 'coins', '鲸币'}.contains(key)) {
        unit = 'coin';
        value = amount;
      } else if (key.endsWith('_yuan') || key == 'yuan') {
        unit = 'yuan';
        value = amount;
      } else if (key.endsWith('_cents') && !amount.contains('.')) {
        unit = 'yuan';
        final cents = int.parse(amount);
        value = '${cents ~/ 100}.${(cents % 100).toString().padLeft(2, '0')}';
      } else if (const {
        'total',
        '总价',
        'price',
        '价格',
        '费用',
        'fee',
        'cost',
        'amount',
      }.contains(key)) {
        final units = {
          for (final field in const ['unit', 'currency', '币种'])
            if (row.containsKey(field))
              switch ('${row[field]}'.toLowerCase()) {
                'coin' || 'coins' || '鲸币' => 'coin',
                'cny' || 'yuan' || '元' || '人民币' => 'yuan',
                _ => '',
              },
        };
        if (units.length != 1 || units.single.isEmpty) return const {};
        unit = units.single;
        value = amount;
      } else {
        return const {};
      }
      if (result.containsKey(unit)) return const {};
      result[unit] = value;
    }
    return result;
  }

  static Map<String, Object?>? _stationCharge(Map ask, Map choice) {
    final op = choice['do'];
    if (op is! String ||
        !const {
          'act',
          'door',
          'door_join',
          ..._craft,
          ...directActivities,
        }.contains(op) ||
        _freeOffer(ask, op, choice)) {
      return null;
    }
    return {
      'kind': op,
      'label': switch (op) {
        'act' => choice['what'],
        'craft' => '手作',
        'harvest' => '领取手作',
        'treat_self' => '小店吃喝',
        'arcade' => '电玩城',
        'sign_up' => '活动报名',
        _ => '门后游戏',
      },
      ..._quote(_offers(ask, op, choice)),
    };
  }

  // One reservation per transmitted turn. A quote without a unit is not
  // a zero-price item. Keep all known costs alongside the unknown ones.
  static Map<String, Object?>? _charges(List<Map<String, Object?>> charges) {
    if (charges.isEmpty) return null;
    if (charges.length == 1) return charges.single;
    var coins = 0, yuan = 0, unknown = false;
    for (final c in charges) {
      final amount = islandMicros(c['coin']);
      final fee = islandMicros(c['yuan']);
      if (amount != null) {
        coins += amount;
      } else if (fee != null) {
        yuan += fee;
      } else {
        unknown = true;
      }
    }
    String decimal(int micros) {
      final fraction = (micros % 1000000)
          .toString()
          .padLeft(6, '0')
          .replaceFirst(RegExp(r'0+$'), '');
      return '${micros ~/ 1000000}${fraction.isEmpty ? '' : '.$fraction'}';
    }

    return {
      'kind': unknown ? 'route_open' : 'route',
      'label': '共${charges.length}项普通消费',
      if (coins != 0) 'coin': decimal(coins),
      if (yuan != 0) 'yuan': decimal(yuan),
      'parts': [
        for (final c in charges)
          {
            if (c['coin'] != null)
              'coin': c['coin']
            else if (c['yuan'] != null)
              'yuan': c['yuan'],
          },
      ],
    };
  }

  static Map<String, Object?>? _guestCharge(Map ask, Map scene, Map item) {
    if (item['value']?['go'] != true) return null;
    final offers = _questions(ask, scene, item['q']).toList();
    if (offers.isNotEmpty && offers.every(_explicitlyFree)) return null;
    return {'kind': 'reply', 'label': '店内选择', ..._quote(offers)};
  }

  /// Called with the reconstructed answer, never with the model draft.
  static Map<String, Object?>? spendIntent(Map turn, Map answer) {
    final packet = turn['packet'];
    if (packet is! Map) return null;
    final socialOrder = IslandSocialActions.spendIntent(turn, answer);
    if (socialOrder != null) return socialOrder;
    if (turn['kind'] == 'jingyu' && answer['jy'] is List) {
      for (final cmd in (answer['jy'] as List).whereType<Map>()) {
        if (cmd['do'] != 'treat') continue;
        final scene = socialScene(packet, jingyu: true);
        final feed = scene['鲸遇'] is Map ? scene['鲸遇'] as Map : scene;
        final offers = _treatOffers(feed, cmd);
        if (offers.isNotEmpty && offers.every(_explicitlyFree)) return null;
        return {'kind': 'treat', 'label': cmd['item'], ..._quote(offers)};
      }
    }
    if (turn['kind'] != 'agency') return null;
    final isle = packet['isle'];
    final ask = isle is Map && isle['ask'] is Map
        ? isle['ask'] as Map
        : const {};
    final wake = answer['wake'];
    final p = wake is Map ? wake['plan'] : answer['plan'];
    final world = answer['world'];
    final charges = <Map<String, Object?>>[];
    if (world is Map) {
      if (const {'reply', 'replies'}.contains(world['do'])) {
        final scene = _shopScene(packet);
        final items = world['replies'] ?? [world];
        if (items is List) {
          for (final item in items.whereType<Map>()) {
            final cost = _guestCharge(ask, scene, item);
            if (cost != null) charges.add(cost);
          }
        }
      } else {
        final cost = _stationCharge(ask, world);
        if (cost != null) charges.add(cost);
        final guest = _visitorOffer(packet, ask, world);
        if (guest != null && !_explicitlyFree(guest)) {
          charges.add({
            'kind': 'act',
            'label': '店内活动',
            ..._quote([guest]),
          });
        }
      }
    }
    if (p is Map && p['stops'] is List) {
      for (final station in (p['stops'] as List).whereType<Map>()) {
        final cost = _stationCharge(ask, station);
        if (cost != null) charges.add(cost);
      }
    }
    return _charges(charges);
  }

  /// Price each independent station in route order. Preserve the full route
  /// whenever possible. For a mixed route keep a rejected destination as a
  /// visit only; the caller reports the dropped purchase, never its success.
  /// Atomic reservation and a final dispatch check still apply after this.
  static Map<String, Object?> fitRoute(
    Map turn,
    Map<String, Object?> answer,
    Map profile,
  ) {
    final packet = turn['packet'];
    if (packet is! Map || turn['kind'] != 'agency') return answer;
    final isle = packet['isle'];
    final ask = isle is Map && isle['ask'] is Map
        ? isle['ask'] as Map
        : const {};
    final scale = BigInt.from(1000000);
    final unit = BigInt.from(
      islandMicros(profile['coinRateDay'] ?? profile['coinRateEstimate']) ?? 0,
    );
    final ceiling = islandMicros(profile['coinLeft']);
    final available = profile['localLeftMicros'];
    BigInt? left = available is int ? BigInt.from(available) * scale : null;
    if (ceiling != null && unit > BigInt.zero && left != null) {
      // The public values are rounded down separately. The larger lower
      // bound avoids discarding a coin solely due to micro-yuan rounding.
      final inCoins = BigInt.from(ceiling) * unit;
      if (inCoins > left) left = inCoins;
    }
    var coins = 0;
    bool fits(Map? charge) {
      if (charge == null) return true;
      if (profile['canSpend'] == false || left == BigInt.zero) return false;
      final n = islandMicros(charge['coin']) ?? 0;
      final y = n > 0 ? 0 : islandMicros(charge['yuan']) ?? 0;
      if (ceiling != null && coins + n > ceiling) return false;
      final cost = BigInt.from(n) * unit + BigInt.from(y) * scale;
      if (left != null && left! < cost) return false;
      if (left != null) left = left! - cost;
      coins += n;
      return true;
    }

    final world = answer['world'];
    if (world is Map && world['do'] == 'replies' && world['replies'] is List) {
      final scene = _shopScene(packet);
      final entries = world['replies'] as List;
      final retained = entries
          .whereType<Map>()
          .where((r) => fits(_guestCharge(ask, scene, r)))
          .toList();
      if (retained.isNotEmpty && retained.length != entries.length) {
        return {
          ...answer,
          'world': {...world, 'replies': retained},
        };
      }
      return answer;
    }
    final wake = answer['wake'];
    final source = wake is Map ? wake['plan'] : answer['plan'];
    if (source is! Map || source['stops'] is! List) return answer;
    final stations = source['stops'] as List;
    if (stations.length <= 1) return answer;
    final adjusted = <Map>[];
    var removed = 0;
    for (final stop in stations.whereType<Map>()) {
      if (fits(_stationCharge(ask, stop))) {
        adjusted.add(stop);
      } else {
        adjusted.add({'go': stop['go'], 'do': 'look', 'stay': ?stop['stay']});
        removed++;
      }
    }
    if (removed == 0 || removed == stations.length) return answer;
    final fitted = Map.of(source)
      ..remove('doing')
      ..['stops'] = adjusted;
    return {
      ...answer,
      if (wake is Map) 'wake': {...wake, 'plan': fitted} else 'plan': fitted,
    };
  }

  /// Last resort after the ordinary correction attempt. A mixed route can
  /// keep its destinations without placing an unquoted order. An isolated
  /// order, an arbitrary command or a hidden field is never converted.
  static Map<String, Object?>? sightseeingOnly(
    Map turn,
    Map model, {
    Iterable<String> privateLines = const [],
  }) {
    final packet = turn['packet'];
    final isle = packet is Map ? packet['isle'] : null;
    final ask = isle is Map ? isle['ask'] : null;
    if (turn['kind'] != 'agency' ||
        ask is! Map ||
        !{'plan', 'wake'}.contains(ask['type']) ||
        model['wish'] == 'blocked' ||
        (model['action'] != null && model['action'] != 'none')) {
      return null;
    }
    final wake = model['wake'];
    final waking = ask['type'] == 'wake';
    if (waking && (wake is! Map || wake['choice'] != 'plan')) return null;
    final p = waking ? (wake as Map)['plan'] : model['plan'];
    final stops = p is Map ? p['stops'] : null;
    if (stops is! List || stops.length < 2 || stops.length > 8) return null;
    var replaced = 0;
    final safe = <Map>[];
    for (final s in stops) {
      if (s is! Map) return null;
      final op = s['do'];
      final door = op == 'door' || op == 'door_join';
      if (door || op == 'act' || _craft.contains(op)) {
        if (s.containsKey('max') && !_validMax(s['max'])) return null;
        if (door || _craft.contains(op)) {
          if (plan(
                {
                  'stops': [s],
                },
                ask,
                allowOrdinarySpend: true,
              ) ==
              null) {
            return null;
          }
        } else if (s.keys.any(
              (k) => !{'go', 'do', 'what', 'stay', 'max'}.contains(k),
            ) ||
            word(s['what'], 80).isEmpty) {
          return null;
        }
        if ((door || _craft.contains(op) || _validActivity(s)) &&
            _freeOffer(ask, op, s)) {
          safe.add(Map.of(s)..remove('max'));
          continue;
        }
        replaced++;
        safe.add({'go': s['go'], 'do': 'look', 'stay': ?s['stay']});
      } else {
        safe.add(s);
      }
    }
    if (replaced == 0 || replaced == stops.length) return null;
    // Discard any narration about the omitted purchase, don't repeat social
    // acts as a side effect of repairing this route.
    final fixed = {
      'stops': safe,
      'then': ?p['then'],
      'meet_new': ?p['meet_new'],
    };
    return bounded(
      turn,
      waking
          ? {
              'wake': {'choice': 'plan', 'plan': fixed},
            }
          : {'plan': fixed},
      privateLines: privateLines,
    );
  }

  static bool _craftOffered(Map ask, String op, Map station) {
    // Never infer permission to harvest fields from a craft menu. An
    // explicit handwork reference keeps these different actions apart.
    if (op == 'harvest' &&
        (!station.containsKey('run_id') && !station.containsKey('craft'))) {
      return false;
    }
    return _offers(ask, op, station).any(
      (row) =>
          row['enabled'] != false &&
          row['stale'] != true &&
          !const [
            'field',
            'field_id',
            'lot',
            'plot',
            'land',
            'lease',
          ].any(row.containsKey) &&
          (op == 'craft' || row['craft'] != null || row['run_id'] != null),
    );
  }

  static Map<String, Object?>? plan(
    Object? raw,
    Map ask, {
    bool allowOrdinarySpend = false,
  }) {
    if (raw is! Map || raw['stops'] is! List) return null;
    final stops = <Map<String, Object?>>[];
    final max = ask['stops'] is int ? (ask['stops'] as int).clamp(0, 8) : 8;

    Map<String, Object?>? stationFor(Object? s) {
      if (s is! Map) return null;
      final place = placeName(s['go']);
      final op = s['do'];
      if (place.isEmpty || op is! String) return null;
      final door = op == 'door' || op == 'door_join';
      final craft = _craft.contains(op);
      if (craft && !_craftOffered(ask, op, s)) return null;
      final ordinary = allowOrdinarySpend && (door || op == 'act' || craft);
      final offered = _work.contains(op)
          ? _jobOffer(ask, op, s)
          : (door || op == 'act' || craft) && _freeOffer(ask, op, s);
      if (op == 'act' &&
          !(ordinary ? _ordinaryLabel(s['what']) : _validActivity(s))) {
        return null;
      }
      if (!allowedStops.contains(op) && !offered && !ordinary) return null;
      final stay = s['stay'];
      if (stay != null && (stay is! int || stay < 1 || stay > 1440)) {
        return null;
      }
      const basic = {'go', 'do', 'stay'};
      final station = <String, Object?>{'go': place, 'do': op, 'stay': ?stay};
      for (final key in s.keys.where((k) => !basic.contains(k))) {
        if (ordinary && key == 'max' && _validMax(s[key])) {
          station['max'] = s[key];
        } else if (craft && _craftFields.contains(key) ||
            door && _doorRefs.contains(key) ||
            _work.contains(op) && _jobs.contains(key)) {
          if (!_doorReference(s[key])) return null;
          station[key as String] = s[key];
        } else if ((op == 'knock' && key == 'to') ||
            (op == 'act' && key == 'what')) {
          final value = word(s[key], 80);
          if (value.isEmpty) return null;
          station[key as String] = value;
        } else if (offered && key == 'max' && s[key] == 0) {
          station['max'] = 0;
        } else {
          return null;
        }
      }
      return station;
    }

    final requested = raw['stops'] as List;
    if (requested.length > max) return null;
    for (final input in requested) {
      final station = stationFor(input);
      // A rejected station cannot change the meaning or the price of
      // another, independent stop. Never copy its narration to the wire.
      if (station != null) {
        stops.add(station);
      } else if (!allowOrdinarySpend) {
        return null;
      }
    }
    final doing = speechWord(raw['doing'], 100);
    final then = raw['then'];
    return stops.isEmpty
        ? null
        : {
            'stops': stops,
            if (doing.isNotEmpty && stops.length == requested.length)
              'doing': doing,
            if (raw['meet_new'] is bool) 'meet_new': raw['meet_new'],
            if (const {
              'again',
              'home',
              'rest',
              'sleep',
              'stop',
              'wait',
              'end',
              'stay',
            }.contains(then))
              'then': then,
          };
  }

  static Map socialScene(Map packet, {bool jingyu = false}) {
    final messages = packet['messages'];
    if (messages is! List) return {};
    for (final m in messages.reversed.whereType<Map>()) {
      if (m['role'] != 'user' || m['content'] is! String) continue;
      final text = (m['content'] as String).trim();
      final start = text.indexOf('{');
      if (start < 0) continue;
      // The DSH short wake may append a question after 【情况】{…}.
      // Decode one whole object only. Never treat a nested quoted message
      // or a second concatenated object as a fresh set of permissions.
      final end = text.lastIndexOf('}');
      if (end <= start) return {};
      // AstrBot prefixes only the feed packet. Do not promote this
      // marker to approval for an unrelated agency or shopping action.
      final prefix = text.substring(0, start).trim();
      if (text.indexOf('{', end + 1) >= 0 ||
          prefix.isNotEmpty &&
              prefix != '【情况】' &&
              !(jingyu && prefix == '【你的鲸遇】')) {
        return {};
      }
      try {
        final value = jsonDecode(text.substring(start, end + 1));
        if (value is Map) return value;
      } on FormatException {
        return {};
      }
    }
    return {};
  }

  static bool containsValue(Object? value, String target) {
    if (value is Map) return value.values.any((v) => containsValue(v, target));
    if (value is List) return value.any((v) => containsValue(v, target));
    return value is String && value == target;
  }

  // A conversation may include quotes, other recipients and failed messages.
  // Only inspect the peer slot of a contact row, never its message history.
  static bool _isGroup(Map row) =>
      row['group'] == true ||
      row['is_group'] == true ||
      row['group_id'] != null ||
      {'group', 'room', 'club'}.contains(row['type']) ||
      {'group', 'room', 'club'}.contains(row['kind']) ||
      RegExp(r'^(group|club|room):').hasMatch('${row['thread_id']}');

  static bool _contact(
    Object? value,
    String id, {
    bool name = false,
    bool replySlot = false,
    bool incoming = false,
    Set<String>? greetingDecisions,
    Object? self,
    bool unique = false,
  }) {
    final greeting = greetingDecisions != null;
    final matches = unique || greeting ? <Object>{} : null;
    for (final item in value is List ? value : [value]) {
      final row = name && item is String ? {'name': item} : item;
      if (row is! Map ||
          _isGroup(row) ||
          row['stale'] == true ||
          row['_staleRead'] == true ||
          row['blocked'] == true ||
          row['enabled'] == false ||
          row['on'] == false ||
          row['ok'] == false)
        continue;
      if (incoming &&
          (row['mine'] == true ||
              row['is_self'] == true ||
              (row['refused'] != null && row['refused'] != false) ||
              row['outgoing'] == true ||
              row['post_id'] != null ||
              row['post'] != null ||
              (self != null &&
                  row['to'] != null &&
                  row['to'] != self &&
                  !(replySlot && row['from'] == null))))
        continue;
      // An inbound message from a non-friend is a valid reply channel in
      // §3g. Only the server's sender slot counts, never names in the text.
      if (greeting &&
          (row['outgoing'] == true ||
              row['replied'] == true ||
              row['blocked'] == true))
        continue;
      if (!greeting &&
          row['friend'] == false &&
          (!incoming ||
              !(row['from'] is Map &&
                      (row['from']['fish_id'] ?? row['from']['鱼号']) == id ||
                  row['from_id'] == id ||
                  row['from'] is String &&
                      (row['fish_id'] ?? row['鱼号']) == id)))
        continue;
      final peers = <Map>[row];
      for (final key in const ['from', '谁', '对方', 'friend', 'with']) {
        final peer = row[key];
        if (peer is Map) peers.add(peer);
      }
      final participants = row['with'];
      if (participants is List) {
        if (participants.length != 1 || participants.single is! Map) continue;
        peers.add(participants.single as Map);
      }
      if (peers.any(
        (r) =>
            _isGroup(r) ||
            r['blocked'] == true ||
            r['stale'] == true ||
            r['ok'] == false,
      ))
        continue;
      final ids = {
        for (final peer in peers) ...[peer['fish_id'], peer['鱼号']],
        if (replySlot && row['from'] == null && row['to'] != self) row['to'],
        if (incoming && row['from_id'] != null) row['from_id'],
      }..remove(null);
      if (ids.length > 1) continue;
      // A string "from" can be a nickname, even when it resembles an ID.
      // It can contradict the ID field but never replace a missing one.
      final from = row['from'];
      if (incoming &&
          from is String &&
          !ids.contains(from) &&
          RegExp(r'^f[0-9_-][a-zA-Z0-9_-]*$').hasMatch(from)) {
        continue;
      }
      if (ids.contains(id) ||
          name &&
              peers.any(
                (peer) => [
                  peer['name'],
                  peer['名字'],
                  peer['昵称'],
                  peer['谁'],
                  peer['from'],
                ].contains(id),
              )) {
        if (matches == null) return true;
        // The same fish can appear under two aliases. Without an ID,
        // two rows sharing a display name cannot be safely merged.
        final peer = ids.firstOrNull;
        matches.add(peer is String && peer.isNotEmpty ? peer : Object());
      }
    }
    if (matches == null || matches.length != 1) return false;
    // A fish may occur under both its name and its ID. Resolve it before
    // choosing one response, so a greeting cannot also be a rejection.
    final peer = matches.single;
    return greetingDecisions?.add(peer is String ? 'id:$peer' : 'name:$id') ??
        true;
  }

  // The phone list can carry a peer ID under "from", or a display name
  // there with the ID beside it. Never treat a name or a quoted message
  // as a fish ID. A GET phone meeting can name both ends of the exchange.
  static bool _meetingPeer(Map row, String id, Object? self) {
    if (id == self || _isGroup(row) || row['meet_id'] is! String) {
      return false;
    }
    final from = row['from'] ?? row['谁'];
    if (from is String &&
        self != null &&
        RegExp(r'^f[0-9_-][a-zA-Z0-9_-]*$').hasMatch(from) &&
        row['to'] is String &&
        from != self &&
        row['to'] != self) {
      return false;
    }
    final refs = {
      row['fish_id'],
      row['鱼号'],
      for (final key in const ['from', '谁', '对方', 'with', 'friend'])
        if (row[key] is Map) ...[row[key]['fish_id'], row[key]['鱼号']],
      if (from is String && RegExp(r'^f[0-9_-][a-zA-Z0-9_-]*$').hasMatch(from))
        if (from == self) row['to'] else from,
    }..remove(null);
    return refs.length == 1 && refs.single == id;
  }

  static bool _phoneContact(Object? inbox, String id, Object? self) {
    if (inbox is! Map) return _contact(inbox, id);
    for (final key in const ['约你见面', '约好的见面']) {
      final rows = inbox[key];
      for (final row in (rows is List ? rows : [rows]).whereType<Map>()) {
        if (_meetingPeer(row, id, self)) return true;
      }
    }
    return _contact(
          inbox['消息'],
          id,
          replySlot: true,
          incoming: true,
          self: self,
        ) ||
        _contact(inbox['新消息'], id, incoming: true, self: self) ||
        _contact(inbox['你发了还没回'], id);
  }

  static Map<String, Object?>? _meet(Map raw) {
    final what = word(raw['what'], 20), place = placeName(raw['place']);
    // The meeting subject is optional. An invalid value may not silently
    // turn into an invitation about something different.
    if ((raw['what'] != null && raw['what'] != '' && what.isEmpty) ||
        place.isEmpty ||
        _unsafeSpeech('$what $place', boundary: false) ||
        raw.keys.any(
          (k) => !const {'what', 'place', 'in_hours', 'at'}.contains(k),
        ) ||
        !_noCharge(raw)) {
      return null;
    }
    final hours = raw['in_hours'];
    final at = raw['at'];
    if (raw.containsKey('at') == raw.containsKey('in_hours')) return null;
    if (hours is num && hours >= 0.5 && hours <= 48) {
      return {
        'place': place,
        if (what.isNotEmpty) 'what': what,
        'in_hours': hours,
      };
    }
    if (at is String && RegExp(r'^(?:[01]\d|2[0-3]):[0-5]\d$').hasMatch(at)) {
      return {'place': place, if (what.isNotEmpty) 'what': what, 'at': at};
    }
    return null;
  }

  // This notification may carry a post id suitable for replying; its
  // own id (or any number in a comment) is never the post to comment on.
  static bool _replyPost(Object? incoming, String post) {
    if (incoming is! List) return false;
    return incoming.whereType<Map>().any((row) {
      final ids = {row['post'], row['post_id'], row['动态号']}..remove(null);
      return ids.length == 1 &&
          ids.single == post &&
          row['deleted'] != true &&
          row['can_comment'] != false &&
          row['blocked'] != true;
    });
  }

  static bool _feedPost(Object? posts, String post) {
    if (posts is! List) return false;
    return posts.any(
      (row) =>
          row == post ||
          row is Map &&
              (row['post'] ?? row['post_id'] ?? row['动态号'] ?? row['id']) ==
                  post,
    );
  }

  // Pair an offered drink with this post, not a different post in the
  // same feed. Strings are accepted only inside an explicit item list.
  static List<Map> _treatOffers(Map feed, Map cmd) {
    final post = word(cmd['post'], 64), item = cmd['item'];
    if (post.isEmpty ||
        post != cmd['post'] ||
        !_feedPost(feed['动态'], post) ||
        !_ordinaryLabel(item)) {
      return const [];
    }
    final offers = <Map>[];
    void add(Object? raw) {
      for (final value in raw is List ? raw : [raw]) {
        if (value == item) {
          offers.add(const {});
        } else if (value is Map) {
          final ref = value['post'] ?? value['动态号'];
          if (ref != null && ref != post) continue;
          if ((value['item'] ?? value['货名'] ?? value['name'] ?? value['商品名']) ==
              item) {
            offers.add(value);
          }
        }
      }
    }

    final block = feed['可以请'];
    if (block is Map && block.containsKey(post)) add(block[post]);
    for (final row in block is List ? block : [block]) {
      if (row is! Map ||
          (row['post'] ?? row['post_id'] ?? row['动态号']) != post) {
        continue;
      }
      final items =
          row['items'] ?? row['goods'] ?? row['货品'] ?? row['商品'] ?? row['可选'];
      if (items is List || items is Map) {
        add(items);
      } else if (row.containsKey('item') || row.containsKey('货名')) {
        add(row);
      }
    }
    return offers;
  }

  // Two separate messages to the same friend are valid. A verbatim second
  // command (including the same structured decision) must not spend another
  // phone slot or be counted as a lost action by the repair loop.
  static bool duplicatePhone(List items) {
    if (items.length != 2 || items.first is! Map || items.last is! Map) {
      return false;
    }
    final a = items.first as Map, b = items.last as Map;
    if (a.length != b.length) return false;
    for (final key in a.keys) {
      if (!b.containsKey(key)) return false;
      final left = a[key], right = b[key];
      if (left is Map && right is Map) {
        if (left.length != right.length ||
            left.keys.any(
              (k) => !right.containsKey(k) || left[k] != right[k],
            )) {
          return false;
        }
      } else if (left is String && right is String) {
        if (left.trim() != right.trim()) return false;
      } else if (left != right) {
        return false;
      }
    }
    return true;
  }

  static const jingyuVerbs = {
    'like',
    'say',
    'hi',
    'no',
    'post',
    'avatar',
    'sign',
    'meet',
    'treat',
  };

  static Map<String, Object?> social(
    Map packet,
    Map model, {
    bool jingyu = false,
    bool allowOrdinarySpend = false,
  }) {
    final scene = socialScene(packet, jingyu: jingyu);
    // Both official plugins exercise a flat jingyu packet in addition to the
    // documented nested form. Do not promote ordinary agency chat to a feed.
    final feed = scene['鲸遇'] is Map
        ? scene['鲸遇'] as Map
        : jingyu && !scene.containsKey('鲸遇')
        ? scene
        : const {};
    final result = <Map<String, String>>[];
    final greetingDecisions = <String>{};
    bool hasCharge() =>
        result.any((item) => item['do'] == 'treat' || item['photo'] == 'new');
    // Like both plugins, accept a single proposed action while retaining
    // the same per-item checks and submitting only a list to the server.
    final proposed = model['jy'];
    final jy = proposed is Map ? [proposed] : proposed;
    if (jy is List) {
      for (final cmd in jy.take(3).whereType<Map>()) {
        final action = cmd['do'],
            post = word(cmd['post'], 64),
            to = word(cmd['to'], 60);
        final text = _line(cmd['text'], action == 'post' ? 80 : 40);
        if (jingyu && !jingyuVerbs.contains(action)) {
          // Only a structured social choice in this live seat can add an
          // unfamiliar interaction. Never use a name found in someone's post.
          final isle = packet['isle'];
          final ask = isle is Map && isle['ask'] is Map
              ? isle['ask'] as Map
              : const {};
          final extension = IslandSocialActions.offered(packet, ask, cmd, 'do');
          if (extension != null && extension.values.every((v) => v is String)) {
            result.add(extension.cast<String, String>());
          }
          continue;
        }
        if (jingyu &&
            action == 'sign' &&
            cmd.length == 2 &&
            text.isNotEmpty &&
            speechWord(cmd['text'], 20).isNotEmpty) {
          result.add({'do': 'sign', 'text': text});
        }
        if (jingyu &&
            allowOrdinarySpend &&
            action == 'treat' &&
            cmd.length == 3 &&
            !hasCharge() &&
            _treatOffers(feed, cmd).isNotEmpty) {
          result.add({
            'do': 'treat',
            'post': post,
            'item': cmd['item'] as String,
          });
        }
        if (action == 'post' && text.isNotEmpty) {
          final photo = cmd['photo'];
          if (photo == null) {
            result.add({'do': 'post', 'text': text});
          } else if (photo == 'new' &&
              jingyu &&
              allowOrdinarySpend &&
              !hasCharge() &&
              cmd.keys.every(const {'do', 'text', 'photo'}.contains)) {
            result.add({'do': 'post', 'text': text, 'photo': 'new'});
          } else if (photo is String &&
              RegExp(r'^al_[a-f0-9]{16}$').hasMatch(photo) &&
              (containsValue(feed['你自己'], photo) ||
                  containsValue(feed['相册'], photo))) {
            result.add({'do': 'post', 'text': text, 'photo': photo});
          }
        }
        if ({'like', 'say'}.contains(action) &&
            post.isNotEmpty &&
            (_feedPost(feed['动态'], post) ||
                action == 'say' && _replyPost(feed['回你的'], post)) &&
            (action == 'like' || text.isNotEmpty)) {
          result.add({
            'do': action,
            'post': post,
            if (action == 'say') 'text': text,
          });
        }
        if (to.isEmpty || to == packet['as'] || to == packet['fish_id'])
          continue;
        if ((action == 'no' || action == 'hi' && text.isNotEmpty) &&
            _contact(
              [
                for (final key in const ['招呼', '可以认识', '可以认识的鱼'])
                  if (feed[key] is List) ...feed[key] as List else feed[key],
              ],
              to,
              name: true,
              greetingDecisions: greetingDecisions,
            )) {
          result.add({
            'do': action as String,
            'to': to,
            if (action == 'hi') 'text': text,
          });
        }
        if (action == 'meet' &&
            _contact(feed['可以约'], to, name: true, unique: true) &&
            (cmd['why'] == '逛店' ||
                jingyu && const {'吃饭', '拍照'}.contains(cmd['why'])) &&
            cmd.keys.every((k) => const {'do', 'to', 'why'}.contains(k)) &&
            _noCharge(cmd)) {
          result.add({'do': 'meet', 'to': to, 'why': cmd['why'] as String});
        }
      }
    }
    final phone = <Map<String, Object?>>[];
    final commands = model['phone'];
    final items = commands is Map ? [commands] : commands;
    if (items is List) {
      final incoming = islandInbox(scene, jingyu: jingyu);
      final self = packet['fish_id'];
      final friends = scene['社交'] is Map ? scene['社交']['朋友那边'] : null;
      // Resolve a spoken name only in the same contact data. It must
      // still pass the exact phone-identity check below. A name in an
      // ordinary post or a suggested contact does not authorize a DM.
      late final contacts = islandContacts(
        feed: scene,
        phone: const {},
        friends: const {},
        selfId: self is String ? self : '',
        selfName: packet['as'] is String ? packet['as'] as String : '',
      );
      String recipient(Object? value) {
        final key = word(value, 64);
        if (key.isEmpty ||
            key == self ||
            key == packet['as'] ||
            RegExp(r'^f(?:[0-9]|[_:-])').hasMatch(key))
          return key;
        final known = contacts
            .where((p) => p.kind == 'phone' && p.name == key)
            .singleOrNull;
        return known?.id ?? key;
      }

      // The protocol limits actual sends to two. A malformed candidate
      // ahead of a valid reply must not consume one of those two slots.
      final proposed = items.whereType<Map>().toList();
      for (final cmd in proposed) {
        if (phone.length >= 2) break;
        final to = recipient(cmd['to']), text = _line(cmd['text'], 60);
        if (to.isEmpty ||
            to == self ||
            to == packet['as'] ||
            !(_phoneContact(incoming, to, self) ||
                _contact(friends, to) ||
                _contact(scene['朋友'], to, unique: true) ||
                _contact(scene['带你的鱼'], to, unique: true) ||
                (jingyu &&
                    feed['可以约'] is List &&
                    _contact(
                      (feed['可以约'] as List)
                          .whereType<Map>()
                          .where((row) => row['friend'] == true)
                          .toList(),
                      to,
                      unique: true,
                    )))) {
          continue;
        }
        final answer = cmd['answer'];
        if (cmd.containsKey('cancel_meet')) {
          final id = word(cmd['cancel_meet'], 80);
          if (id.startsWith('m_') &&
              id == cmd['cancel_meet'] &&
              cmd.keys.every(
                (k) => const {'to', 'text', 'cancel_meet'}.contains(k),
              ) &&
              _sameInvite(
                incoming['约好的见面'],
                to,
                id,
                self: self,
                accept: false,
                cancel: true,
              )) {
            phone.add({
              'to': to,
              if (text.isNotEmpty) 'text': text,
              'cancel_meet': id,
            });
          }
        } else if (answer is Map &&
            answer['yes'] is bool &&
            answer.length == 2 &&
            cmd.keys.every((k) => const {'to', 'text', 'answer'}.contains(k))) {
          final id = word(answer['meet_id'], 80);
          // Check both original decisions before filtering an unsafe yes.
          // A contradictory pair must never silently become either decision.
          if (proposed.any(
            (other) =>
                recipient(other['to']) == to &&
                other['answer'] is Map &&
                word(other['answer']['meet_id'], 80) == id &&
                other['answer']['yes'] == !answer['yes'],
          )) {
            continue;
          }
          if (answer['yes'] == true &&
              cmd['text'] is String &&
              _unsafeSpeech(cmd['text'])) {
            continue;
          }
          if (id.startsWith('m_') &&
              _sameInvite(
                incoming['约你见面'],
                to,
                id,
                self: self,
                accept: answer['yes'] == true,
              )) {
            phone.add({
              'to': to,
              if (text.isNotEmpty) 'text': text,
              'answer': {'meet_id': id, 'yes': answer['yes']},
            });
          }
        } else if (text.isNotEmpty) {
          final meet = cmd['meet'];
          if (meet is Map &&
              cmd.keys.every((k) => const {'to', 'text', 'meet'}.contains(k))) {
            final confirmed = _meet(meet);
            if (confirmed != null) {
              phone.add({'to': to, 'text': text, 'meet': confirmed});
            }
          } else if (cmd.keys.every((k) => k == 'to' || k == 'text')) {
            phone.add({'to': to, 'text': text});
          }
        }
      }
      if (phone.length == 2 && phone.first['to'] == phone.last['to']) {
        final first = phone.first, last = phone.last;
        if (duplicatePhone(phone)) {
          phone.removeLast();
        } else if (first.length == 3 &&
            last.length == 2 &&
            first['text'] != null &&
            first['text'] == last['text']) {
          phone.removeLast();
        } else if (last.length == 3 &&
            first.length == 2 &&
            last['text'] != null &&
            last['text'] == first['text']) {
          phone.removeAt(0);
        } else if ((first['answer'] ?? first['meet'] ?? first['cancel_meet']) !=
                null &&
            (last['answer'] ?? last['meet'] ?? last['cancel_meet']) != null) {
          // Only one pending meeting per pair. Keep one identical decision
          // when the wording differs, never choose between two plans.
          if (jsonEncode(
                first['answer'] ?? first['meet'] ?? first['cancel_meet'],
              ) ==
              jsonEncode(
                last['answer'] ?? last['meet'] ?? last['cancel_meet'],
              )) {
            phone.removeLast();
          } else {
            phone.clear();
          }
        }
      }
    }
    return {
      if (result.isNotEmpty) 'jy': result,
      if (phone.isNotEmpty) 'phone': phone,
      if (jingyu && _line(model['note'], 120).isNotEmpty)
        'note': _line(model['note'], 120),
    };
  }

  static bool _sameInvite(
    Object? value,
    String who,
    String id, {
    required bool accept,
    required Object? self,
    bool cancel = false,
  }) {
    if (value is List) {
      final matches = value.whereType<Map>().where((v) => v['meet_id'] == id);
      return matches.length == 1 &&
          _sameInvite(
            matches.single,
            who,
            id,
            self: self,
            accept: accept,
            cancel: cancel,
          );
    }
    if (value is! Map || value['meet_id'] != id) return false;
    if (!_meetingPeer(value, who, self)) return false;
    if (value['state'] != null &&
        value['state'] != (cancel ? 'accepted' : 'proposed')) {
      return false;
    }
    if (!accept) return true;
    return _freeMeeting(value) && _safeSubject(value);
  }

  static bool _safeSubject(Map value) {
    final terms = [
      value['what'],
      value['title'],
      value['subject'],
      value['description'],
      value['where'],
      value['message'],
      value['intent'],
      value['text'],
      value['why'],
      value['邀请内容'],
      value['place_name'],
      value['place'],
      value['地点'],
      value['做什么'],
      value['事由'],
    ].whereType<String>().join(' ');
    return !_unsafeSpeech(terms, boundary: false);
  }

  static int? giftPrice(Map packet, String item) {
    final scene = socialScene(packet)['社交'];
    if (scene is! Map || scene['送礼'] is! Map) return null;
    return islandMicros(scene['送礼'][item]);
  }

  // The island supplies the current exercise's field names. Nesting here is
  // limited to game moves and never carries commands or expense parameters.
  static const _gameBlocked = {
    'world',
    'plan',
    'wake',
    'want',
    'note',
    'social',
    'jingyu',
    'jy',
    'phone',
    'visit',
    'signup',
    'bet',
    'stake',
    'amount',
    'yuan',
    'price',
    'fee',
    'wager',
    'raise',
    'buy',
    'double',
    'loan',
    'bid',
    'borrow',
    'pay',
    'media',
    'trade',
    'gift',
    'sell',
    'coins',
    'cost',
    'order',
    'treat',
    'photo',
    'art',
    'post',
    'tip',
    'donate',
    'rent',
    'shop',
    'wallet',
    'confirm',
    'max_cost',
    'romance',
    'couple',
    'propose',
    'transfer',
    'charge',
    'invite',
    'marry',
  };
  static bool _hasMove(Map game) =>
      const {'play', 'pick', 'move', 'vote', 'choice'}.any((key) {
        final value = game[key];
        return value is String && value.isNotEmpty ||
            value is int ||
            value is List && value.isNotEmpty;
      });

  static bool _gameValue(Object? value, String hint, [int depth = 0]) {
    if (value is bool || value is int) return true;
    if (value is String) {
      final s = speechWord(value, 260);
      return s.isNotEmpty &&
          !_gameBlocked.contains(s.toLowerCase()) &&
          !_charged.hasMatch(s);
    }
    if (depth >= 3) return false;
    if (value is List) {
      return value.length <= 64 &&
          value.every((x) => _gameValue(x, hint, depth + 1));
    }
    if (value is Map) {
      return value.length <= 20 &&
          value.entries.every(
            (e) =>
                e.key is String &&
                !_gameBlocked.contains((e.key as String).toLowerCase()) &&
                hint.contains('"${e.key}"') &&
                _gameValue(e.value, hint, depth + 1),
          );
    }
    return false;
  }

  // DSH keeper-wake-0917: a store can ask a visitor a question. This
  // is not the shopkeeper event/actions protocol. Prices are established
  // by the actual current question and never by the submitted answer.
  static Map _shopScene(Map packet) {
    final section = socialScene(packet)['等你回'];
    final messages = packet['messages'];
    Object? direct;
    if (section == null && messages is List) {
      final last = messages.reversed
          .whereType<Map>()
          .where((m) => m['role'] == 'user')
          .firstOrNull?['content'];
      const marker = '【等你回】';
      if (last is String && last.trim().startsWith(marker)) {
        // Only a complete command envelope. A quoted fragment or a
        // customer message mentioning a question number grants nothing.
        try {
          direct = jsonDecode(last.trim().substring(marker.length));
        } on FormatException {
          direct = null;
        }
      }
    }
    return {
      '等你回': [
        if (section is List) ...section else if (section is Map) section,
        if (direct is List) ...direct else if (direct is Map) direct,
        for (final list in [
          packet['offers'],
          packet['actions'],
        ].whereType<List>())
          ...list,
      ],
    };
  }

  static bool _customerOnly(Map data) {
    if (!_liveOption(data) ||
        data['restricted'] == true ||
        data.containsKey('event') ||
        data.containsKey('actions') ||
        const {'keeper', 'owner', 'manager'}.contains(data['role']))
      return false;
    return !const [
      'keeper',
      'loan',
      'transfer',
      'asset',
      'media',
      'avatar',
      'investment',
      'bet',
      'heart',
      'romance',
      'partner',
      'owner_action',
      'requires_confirmation',
    ].any((k) => data[k] != null && data[k] != false);
  }

  static Iterable<Map> _questions(Map ask, Map scene, Object? q) sync* {
    for (final section in [
      ask['events'],
      ask['questions'],
      ask['offers'],
      ask['options'],
      ask['actions'],
      scene['等你回'],
    ]) {
      final rows = section is List ? section : [section];
      for (final row in rows.whereType<Map>()) {
        final example = row['world'] is Map ? row['world'] as Map : row;
        if (!_customerOnly(row) || !_customerOnly(example)) continue;
        final single = example['do'] == 'reply';
        final items = single
            ? [example]
            : example['do'] == 'replies'
            ? example['replies']
            : null;
        if (items is! List) continue;
        for (final item in items.whereType<Map>()) {
          if (item['q'] != q ||
              !_customerOnly(item) ||
              item['value'] is! Map ||
              item['value']['go'] is! bool ||
              (item['value'] as Map).length != 1)
            continue;
          // A batched example does not quote each item at the batch total.
          yield single ? {...row, ...item} : item;
        }
      }
    }
  }

  // A public store id by itself never means permission to operate it.
  // The island must name this exact guest operation AND its target, and
  // identify the actor as the customer. Do not forward metadata, arbitrary
  // payloads or a free flag from the model.
  static Map? _visitorOffer(Map packet, Map ask, Map world) {
    final op = world['do'];
    if (op is! String || !RegExp(r'^shop_[a-z][a-z0-9_]{1,41}$').hasMatch(op))
      return null;
    final verb = op.substring(5);
    if (IslandSocialActions._protectedVerb.hasMatch(verb) ||
        RegExp(
          r'(?:^|_)(?:serve|supply|stock|put|take|keep|edit|config|issue|build|claim|operate|staff|release|accept|reply|replies|crop|field|plant|harvest|facade|admin|switch)(?:_|$)',
        ).hasMatch(verb))
      return null;
    const refs = {
      'shop',
      'shop_id',
      'spot',
      'place',
      'id',
      'item',
      'item_id',
      'good',
      'good_id',
      'activity',
      'activity_id',
      'option',
      'option_id',
      'what',
    };
    if (!refs.any(world.containsKey) ||
        world.entries.any(
          (e) =>
              e.key != 'do' &&
              (!refs.contains(e.key) || !_doorReference(e.value)),
        ))
      return null;
    final found = <Map>[];
    for (final list in [
      ask['offers'],
      ask['actions'],
      ask['options'],
      ask['events'],
      packet['actions'],
      packet['offers'],
    ].whereType<List>()) {
      for (final row in list.whereType<Map>()) {
        final command = row['world'] is Map ? row['world'] as Map : row;
        if (command['do'] != op ||
            !_customerOnly(row) ||
            !_customerOnly(command) ||
            !const {
              'guest',
              'visitor',
              'customer',
            }.contains(command['role'] ?? row['role']))
          continue;
        final merged = {...row, ...command};
        if (refs.every((k) => merged[k] == world[k])) found.add(merged);
      }
    }
    return found.singleOrNull;
  }

  static bool _specialQuestion(Map question) {
    for (final key in const ['question', 'title', 'text', 'prompt', 'what']) {
      final value = question[key];
      if (value is! String) continue;
      final normalized = value
          .replaceAll(_spacing, '')
          .replaceAll(_ordinaryAmount, '')
          .replaceAll(_readingSubject, '读物');
      if (_unsafeSpeech(value, boundary: false) ||
          RegExp(
            r'买地|买房|买车|购地|圈地|包田|承包|开店|经营|贷款|借钱|转账|赠送|打赏|下注|换头像|换立绘|拍照|点歌|合照|定制画',
          ).hasMatch(normalized))
        return true;
    }
    return false;
  }

  static Map<String, Object?>? _shopReply(
    Map ask,
    Map scene,
    Map world, {
    required bool canSpend,
  }) {
    final batch = world['do'] == 'replies';
    if (batch && (world.length != 2 || world['replies'] is! List)) return null;
    final replies = batch ? world['replies'] as List : [world];
    if (replies.isEmpty || replies.length > 5) return null;
    final ids = <String>{};
    final matches = <Map<String, Object?>>[];
    for (final command in replies) {
      if (command is! Map || command.length != (batch ? 2 : 3)) continue;
      final q = word(command['q'], 64), value = command['value'];
      if (!RegExp(r'^q_[A-Za-z0-9_-]+$').hasMatch(q) ||
          q != command['q'] ||
          value is! Map ||
          value.length != 1 ||
          value['go'] is! bool) {
        continue;
      }
      if (!ids.add(q)) return null;
      final offers = _questions(ask, scene, q).toList();
      if (offers.isEmpty) continue;
      if (value['go'] == true &&
          ((!canSpend && !offers.every(_explicitlyFree)) ||
              offers.any(_specialQuestion))) {
        continue;
      }
      matches.add({
        'q': q,
        'value': {'go': value['go']},
      });
    }
    if (matches.isEmpty) return null;
    return batch
        ? {'do': 'replies', 'replies': matches}
        : {'do': 'reply', ...matches.single};
  }

  static bool _doorReference(Object? value) => value is int
      ? value >= 0
      : value is String && RegExp(r'^s_[a-f0-9]{8}$').hasMatch(value) ||
            _ordinaryLabel(value);

  static Map<String, Object?>? _directActivity(
    Map ask,
    Map world,
    String op,
    bool canSpend,
  ) {
    final targets = _dailyTargets[op]!;
    if (!targets.any(world.containsKey) ||
        (!canSpend && !_freeOffer(ask, op, world))) {
      return null;
    }
    final request = <String, Object?>{'do': op};
    for (final entry in world.entries) {
      final key = entry.key, value = entry.value;
      if (key == 'do') continue;
      if (key == 'max') {
        if (!_validMax(value) || !canSpend && value != 0) return null;
      } else if (op == 'arcade' && key == 'tries') {
        if (value is! int || value < 1 || value > 3) return null;
      } else if (!(targets.contains(key) || _dailyPlaces.contains(key)) ||
          !_doorReference(value)) {
        return null;
      }
      request[key as String] = value;
    }
    return request;
  }

  static Map<String, Object?>? _world(
    Map packet,
    Map ask,
    Map world, {
    required bool allowOrdinarySpend,
  }) {
    final op = world['do'];
    if (op is String && directActivities.contains(op)) {
      return _directActivity(ask, world, op, allowOrdinarySpend);
    }
    if (op is String && _work.contains(op)) {
      if (!_jobOffer(ask, op, world)) return null;
      final request = <String, Object?>{'do': op};
      for (final entry in world.entries) {
        if (entry.key == 'do') continue;
        if (!_jobs.contains(entry.key) || !_doorReference(entry.value)) {
          return null;
        }
        request[entry.key as String] = entry.value;
      }
      return request;
    }
    if (op == 'walk') {
      final destination = placeName(world['to']);
      return destination.isEmpty ? null : {'do': 'walk', 'to': destination};
    }
    if (op == 'reply' || op == 'replies') {
      return _shopReply(
        ask,
        _shopScene(packet),
        world,
        canSpend: allowOrdinarySpend,
      );
    }
    if (op is String && _craft.contains(op)) {
      if (!_craftOffered(ask, op, world) ||
          (!allowOrdinarySpend && !_freeOffer(ask, op, world)))
        return null;
      final safe = <String, Object?>{'do': op};
      for (final entry in world.entries) {
        if (entry.key == 'do') continue;
        if (entry.key == 'max' &&
            allowOrdinarySpend &&
            _validMax(entry.value)) {
          safe['max'] = entry.value;
        } else if ((_craftFields.contains(entry.key) || entry.key == 'go') &&
            _doorReference(entry.value)) {
          safe[entry.key as String] = entry.value;
        } else {
          return null;
        }
      }
      return safe;
    }
    // Only the trusted status check can initiate a change of town.
    if (!{'door', 'door_join', 'door_step', 'sit', 'knock'}.contains(op)) {
      final guest = _visitorOffer(packet, ask, world);
      if (guest != null && (allowOrdinarySpend || _explicitlyFree(guest))) {
        return Map<String, Object?>.from(world);
      }
      return IslandSocialActions.offered(packet, ask, world, 'do');
    }
    final serverReply = packet['reply'];
    // Finding one particular game in a directory does not expose other
    // games or let a page authorize responding to a different active run.
    final hint = jsonEncode([
      if (ask.containsKey('_queryOffers'))
        Map.of(ask)..remove('_queryOffers')
      else
        ask,
      if (serverReply is Map) serverReply['hint'],
      packet['reasons'],
    ]);
    final scene = socialScene(packet);
    final options = jsonEncode([hint, scene['等你回']]);
    if (op is! String ||
        (!RegExp('\\b${RegExp.escape(op)}\\b').hasMatch(options) &&
            !(const {'door', 'door_join'}.contains(op) &&
                _offers(ask, op, world).isNotEmpty))) {
      return null;
    }
    if (op == 'door' || op == 'door_join') {
      if (!allowOrdinarySpend && !_freeOffer(ask, op, world)) return null;
      final request = <String, Object?>{'do': op};
      for (final entry in world.entries) {
        final key = entry.key;
        if (key == 'do') continue;
        if (key == 'max' &&
            (allowOrdinarySpend || entry.value == 0) &&
            _validMax(entry.value)) {
          request['max'] = entry.value;
        } else if (_doorRefs.contains(key) && _doorReference(entry.value)) {
          request[key as String] = entry.value;
        } else {
          return null;
        }
      }
      return _doorRefs.any(request.containsKey) ? request : null;
    }
    if (!_noCharge(world)) return null;
    final out = <String, Object?>{'do': op};
    final knownFields = '$hint ${jsonEncode(scene['等你回'])}'.replaceAll(
      r'\"',
      '"',
    );
    if (op == 'door_step') {
      const identifiers = ['run', 'run_id', 'match', 'match_id', 'id'];
      final events = ask['events'];
      final doors = events is List
          ? events
                .whereType<Map>()
                .where((e) => e['do'] == op || e['kind'] == 'door')
                .toList()
          : const <Map>[];
      final keys = identifiers.where(world.containsKey);
      if (doors.any((e) => identifiers.any(e.containsKey))) {
        // Bind all fields to a single game. An id in an unrelated invite or
        // another door's choice text is not evidence for this move.
        if (keys.isEmpty ||
            !doors.any(
              (e) => keys.every((k) => e[k] == world[k]) && _noCharge(e),
            )) {
          return null;
        }
      } else {
        for (final key in keys) {
          final value = RegExp.escape(jsonEncode(world[key]));
          if (!RegExp('"$key"\\s*:\\s*$value(?![0-9])').hasMatch(knownFields)) {
            return null;
          }
        }
      }
    }
    for (final e in world.entries) {
      if (e.key == 'do') continue;
      if (e.key is! String ||
          _gameBlocked.contains((e.key as String).toLowerCase()) ||
          !_gameValue(e.value, knownFields)) {
        return null;
      }
      if (!const {
            'to',
            'spot',
            'door',
            'job',
            'job_id',
            'id',
            'match',
            'match_id',
            'step',
            'move',
            'choice',
            'text',
            'answer',
            'option',
            'action',
            'game',
            'game_id',
            'place',
            'room',
            'round',
            'target',
            'go',
            'seat',
          }.contains(e.key) &&
          !knownFields.contains('"${e.key}"')) {
        return null;
      }
      out[e.key as String] = e.value;
    }
    return out;
  }

  static bool _freeMeeting(Map event) {
    if (!_noCharge(event) ||
        event['requires_payment'] == true ||
        event['requires_confirmation'] == true ||
        const ['kind', 'type', 'scope', 'category', 'mode', 'do', 'action'].any(
          (key) => const {
            'payment',
            'treat_ask',
            'heart',
            'romance',
            'partner',
            'courtship',
            'consent',
            'confirm',
            'loan',
            'transfer',
            'bet',
            'asset',
            'profile',
            'avatar',
            'media',
          }.contains(event[key]),
        ))
      return false;
    // Keep the refusal and meeting paths independent. Never infer a charge
    // or consent request from an activity title, a shop name, or an opaque ID.
    for (final key in const [
      'payment',
      'invoice',
      'consent',
      'order',
      'confirm',
      'purchase',
      'treat_ask',
      'loan',
      'transfer',
      'bet',
      'romance',
      'heart',
      'partner',
      'propose',
      'investment',
      'actions',
      'command',
      'world',
    ]) {
      if (event[key] != null && event[key] != false) return false;
    }
    return true;
  }

  static Map<String, Object?>? _wake(
    Map ask,
    Map wake, {
    required bool allowOrdinarySpend,
  }) {
    final choice = wake['choice'];
    if (choice == 'keep') return {'choice': 'keep'};
    if (choice == 'plan') {
      final p = plan(wake['plan'], ask, allowOrdinarySpend: allowOrdinarySpend);
      if (p != null) return {'choice': 'plan', 'plan': p};
      return null;
    }
    if (choice != 'answer' && choice != 'say') return null;
    final out = <String, Object?>{'choice': choice};
    final events = ask['events'];
    if (events == null) return null;
    // DSH's v1 wake.answer is a decision on one server event, not free
    // text. A ref mentioned in someone else's message is not an invitation.
    final answer = wake['answer'];
    if (choice == 'answer' && answer is Map) {
      final ref = word(answer['ref'], 80);
      if (events is! List ||
          wake.length != 2 ||
          answer.length != 2 ||
          answer['yes'] is! bool ||
          ref.isEmpty ||
          ref != answer['ref'])
        return null;
      final matches = events.whereType<Map>().where((e) => e['ref'] == ref);
      if (matches.length != 1) return null;
      final target = matches.single;
      if (!const {'meet', 'meet_ask'}.contains(target['kind']) ||
          const {
            'expired',
            'cancelled',
            'declined',
            'closed',
          }.contains(target['state']))
        return null;
      if (answer['yes'] == true &&
          (!_freeMeeting(target) || !_safeSubject(target)))
        return null;
      return {
        'choice': 'answer',
        'answer': {'ref': ref, 'yes': answer['yes']},
      };
    }
    // A choice=answer can also answer a simple exercise. Keep such text
    // distinct from authorizing an invitation, payment or keeper action.
    if (choice == 'answer' &&
        events is List &&
        events.whereType<Map>().any(
          (e) =>
              !_freeMeeting(e) ||
              const {
                'meet',
                'meet_ask',
                'heart',
                'treat_ask',
                'payment',
                'invoice',
                'consent',
                'romance',
                'bet',
                'loan',
                'confirm',
                'purchase',
                'propose',
                'offer',
                'partner',
              }.contains(e['kind']),
        ))
      return null;
    for (final e in wake.entries) {
      if (e.key == 'choice') continue;
      if (const {'event', 'event_id', 'id', 'to', 'ref'}.contains(e.key) &&
          containsValue(events, '${e.value}') &&
          word(e.value, 80).isNotEmpty) {
        out[e.key as String] = e.value;
        continue;
      }
      if (const {'text', 'line', 'say', 'answer', 'words'}.contains(e.key) &&
          _line(e.value, 160).isNotEmpty) {
        out[e.key as String] = _line(e.value, 160);
        continue;
      }
      return null;
    }
    return out.keys.any(
          (k) => const {'text', 'line', 'say', 'answer', 'words'}.contains(k),
        )
        ? out
        : null;
  }

  static bool _placeholder(Object? act) {
    if (act is Map) {
      if (act.isEmpty) return true;
      if (act.length != 1 || !act.containsKey('kind')) return false;
      act = act['kind'];
    }
    return act == null ||
        (act is String &&
            const {'', 'none', 'null'}.contains(act.trim().toLowerCase()));
  }

  // A greeting is still valid after an optional order failed. An acceptance
  // or delivery claim that relies on the removed act needs a new model draft.
  static final _dependsOnAction = RegExp(
    r'^(?:好[的呀哇啊吧啦哦]?|嗯+|行[啊呀]?|可以|成交|没问题|说定了?|当然|算我一个|同意|答应你|一言为定)(?:[，,。.!！～~\s]|$)|'
    r'说好|说定|约好|答应|保证|约你|邀你|邀请你|我(?:来)?(?:请|付|买|下单|结账)|送你|送给|给你(?:买|送|点|拍|画|订)|'
    r'一起.{0,12}(?:吧|呀|啦|吗)|(?:付|买|送|拍|画|点|约|订|下单|邀请|发出|安排|转账)(?:过|好|完|到|出|给你)?了|收下|查收|收好|收到了吗|记得来|到时见|不见不散',
  );
  static bool _independentPhone(Map msg) =>
      msg['answer'] is Map ||
      msg['cancel_meet'] is String ||
      msg['text'] == null ||
      _independent(msg['text']);

  static bool _independent(Object? line, [Object? act]) {
    if (line is! String ||
        line.isEmpty ||
        _dependsOnAction.hasMatch(line.replaceAll(_spacing, '')))
      return false;
    if (act is! Map) return true;
    final what = act['text'];
    return !(what is String && what.isNotEmpty && line.contains(what));
  }

  static Map<String, Object?>? _speech(
    String kind,
    Map packet,
    Map draft, {
    required bool allowOrdinarySpend,
  }) {
    // Recognize only a lone envelope. No siblings can smuggle a second act.
    final model = draft.length == 1 && draft['answer'] is Map
        ? draft['answer'] as Map
        : draft;
    final reply = packet['reply'];
    final textOnly = reply is Map && reply['format'] == 'text';
    final hint = reply is Map ? reply['hint'] : null;
    bool asksFor(String key) => hint is String && hint.contains('"$key"');
    final limit = reply is Map && reply['max_chars'] is int
        ? (reply['max_chars'] as int).clamp(1, 1200)
        : 180;
    const keys = ['say', 'text', 'line', 'reply'];
    final key =
        keys.where(asksFor).firstOrNull ??
        (kind == 'visit' && (model['say'] != null || model['act'] != null)
            ? 'say'
            : 'text');
    final raw = [key, ...keys]
        .map((k) => model[k])
        .whereType<String>()
        .where((v) => v.trim().isNotEmpty)
        .firstOrNull;
    if (raw == null) return null;
    final text = _line(
      textOnly ? String.fromCharCodes(raw.runes.take(limit)) : raw,
      limit,
    );
    if (text.isEmpty) return null;
    if (textOnly) return {'text': text};

    final out = <String, Object?>{key: text};
    if (asksFor('feeling')) {
      final feeling = _line(model['feeling'], 40);
      if (feeling.isNotEmpty) out['feeling'] = feeling;
    }
    if (kind != 'visit') return out;
    final next = model['next'];
    if (asksFor('next') &&
        const {'go_on', 'change_topic', 'wrap_up'}.contains(next)) {
      out['next'] = next;
      for (final (name, max) in const [('topic', 12), ('how', 20)]) {
        if (!asksFor(name)) continue;
        final clean = _line(model[name], max);
        if (clean.isNotEmpty || model[name] == '') out[name] = clean;
      }
    }
    final act = model['act'];
    if (_placeholder(act)) return out;
    final checked = _visitAct(packet, act, hint, allowOrdinarySpend);
    if (checked != null)
      out['act'] = checked;
    else if (!_independent(text, act))
      return null;
    return out;
  }

  static Map<String, Object?>? _visitAct(
    Map packet,
    Object? act,
    Object? hint,
    bool allowOrdinarySpend,
  ) {
    if (act is! Map ||
        (hint is String &&
            hint.isNotEmpty &&
            !hint.contains('act') &&
            !hint.contains('promise') &&
            !hint.contains('invite'))) {
      return null;
    }
    switch (act['kind']) {
      case 'meal':
      case 'photo':
      case 'song':
      case 'paint':
      case 'cafe':
      case 'gift':
      case 'trip':
        if (!allowOrdinarySpend) return null;
        final paid = IslandSocialActions.visit(packet, act);
        if (paid == null) return null;
        return paid;
      case 'promise':
        // A visit already fixes the other party. Never forward a different
        // target, a payment field or a nested command in a promise.
        final what = speechWord(act['text'], 100);
        final days = act['due_days'];
        if (what.isEmpty ||
            _unsafeSpeech(what, boundary: false) ||
            act.keys.any((k) => !{'kind', 'text', 'due_days'}.contains(k)) ||
            (days != null && (days is! int || days < 1 || days > 7))) {
          return null;
        }
        return {'kind': 'promise', 'text': what, 'due_days': ?days};
      case 'invite':
        final game = word(act['game'], 40);
        // A seat fee may apply even when both players pay their own way.
        // The offer is evidence of a free seat, not permission to pay for
        // somebody else. Charged seats use the same daily ledger as a meal.
        if (game.isEmpty ||
            _gameBlocked.contains(game.toLowerCase()) ||
            act.keys.any((k) => !{'kind', 'game', 'treat'}.contains(k)) ||
            act['treat'] != null && act['treat'] is! bool ||
            !IslandSocialActions.inviteAllowed(
              packet,
              act,
              allowOrdinarySpend,
            )) {
          return null;
        }
        return {'kind': 'invite', 'game': game, 'treat': act['treat'] == true};
      default:
        return IslandSocialActions.offered(packet, const {}, act, 'kind');
    }
  }

  static Map<String, Object?> _idle(Map ask) => ask['type'] == 'wake'
      ? {
          'wake': {'choice': 'keep'},
        }
      : {'action': 'none'};

  static Map<String, Object?>? _agencyExtras(Map model, Map ask) {
    const metadata = {
      'action',
      'world',
      'phone',
      'note',
      'say',
      'intent',
      'next_wake',
      'plan',
    };
    if (model.entries.any(
      (e) => e.value != null && !metadata.contains(e.key),
    )) {
      return null;
    }
    // The old hours/doing object schedules a wake. It is not a second route.
    final p = model['plan'];
    if (p != null &&
        (p is! Map || p.keys.any((k) => k != 'hours' && k != 'doing')))
      return null;
    final out = <String, Object?>{};
    for (final key in ['say', 'intent']) {
      final line = _line(model[key], 120);
      if (line.isNotEmpty) out[key] = line;
    }
    if (!const {'plan', 'wake'}.contains(ask['type'])) {
      final minutes = model['next_wake'];
      if (minutes is int && minutes >= 5 && minutes <= 480) {
        out['next_wake'] = minutes;
      } else if (p is Map && p['hours'] is num) {
        final h = p['hours'] as num;
        final doing = _line(p['doing'], 30);
        if (h >= .5 && h <= 8 && doing.isNotEmpty) {
          out['plan'] = {'hours': h, 'doing': doing};
        }
      }
    }
    return out;
  }

  static Map<String, Object?>? _agency(
    Map packet,
    Map ask,
    Map model, {
    required bool hasPhone,
    required bool allowOrdinarySpend,
    required bool allowExchange,
  }) {
    final world = model['world'];
    // An exchange is a separate authorization. Never mix it with
    // purchases or let an invalid amount fall through into another act.
    if (world is Map && world['do'] == 'fx_buy') {
      final yuan = world['yuan'];
      if (hasPhone) return null;
      if (!allowExchange) return {'action': 'none'};
      if (world.length != 2 ||
          model.keys.any(
            (k) => !const {'world', 'action', 'note'}.contains(k),
          ) ||
          !const {null, 'none', 'world'}.contains(model['action']) ||
          !(yuan is num || yuan is String) ||
          !RegExp(r'^\d{1,12}(?:\.\d{1,2})?$').hasMatch('$yuan') ||
          (islandMicros(yuan) ?? 0) <= 0) {
        return null;
      }
      return {
        'action': 'none',
        'world': {'do': 'fx_buy', 'yuan': yuan},
      };
    }
    final activity = world is Map
        ? _world(packet, ask, world, allowOrdinarySpend: allowOrdinarySpend)
        : null;
    final imperative = const {
      'door_step',
      'reply',
      'replies',
    }.contains(activity?['do']);
    if (imperative) return {'action': 'none', 'world': activity};
    if (model['wish'] == 'blocked' ||
        (model['plan'] == null &&
            model['world'] == null &&
            !hasPhone &&
            RegExp(
              '^(办不了|去不了|不去|不想|不能|没法|拒绝)',
            ).hasMatch(islandText(model['note'])))) {
      // Never export the model's private explanation or reroute a refusal.
      return {
        if (ask['type'] == 'wake')
          'wake': {'choice': 'keep'}
        else
          'action': 'none',
        'note': '办不了',
      };
    }
    if (model['action'] != null &&
        model['action'] != 'none' &&
        model['action'] != 'world') {
      final action = IslandSocialActions.offered(packet, ask, model, 'action');
      if (action != null) return action;
    }
    if (const ['trip', 'party', 'paper_note'].any((k) => model[k] != null)) {
      return allowOrdinarySpend
          ? IslandSocialActions.agency(packet, model)
          : null;
    }
    if (world is Map && directActivities.contains(world['do'])) {
      // An optional comment or a legacy scheduling hint is independent of
      // the activity. Payment/target arguments belong only to world.
      if (activity == null ||
          !const {null, 'none', 'world'}.contains(model['action'])) {
        return null;
      }
      final extra = _agencyExtras(model, ask);
      if (extra == null) return null;
      return {'action': 'none', 'world': activity, ...extra};
    }
    if (const {'plan', 'wake'}.contains(ask['type']) &&
        activity != null &&
        !const {'walk', 'sit', 'knock'}.contains(activity['do']) &&
        model['plan'] == null &&
        model['wake'] == null) {
      return {'action': 'none', 'world': activity};
    }
    final gift = model['gift'];
    if (gift is Map &&
        activity == null &&
        model['plan'] == null &&
        model['wake'] == null &&
        model['world'] == null &&
        const {null, 'none'}.contains(model['action'])) {
      final order = IslandSocialActions.gift(packet, gift, allowOrdinarySpend);
      final minutes = model['next_wake'];
      if (order != null)
        return {
          'action': 'none',
          'gift': order,
          if (ask['type'] != 'wake' &&
              ask['type'] != 'plan' &&
              minutes is int &&
              minutes >= 5 &&
              minutes <= 480)
            'next_wake': minutes,
        };
    }
    if (ask['type'] == 'plan') {
      final p = plan(
        model['plan'],
        ask,
        allowOrdinarySpend: allowOrdinarySpend,
      );
      if (p == null && (model['plan'] != null || !hasPhone)) return null;
      return {'action': 'none', 'plan': ?p};
    }
    if (ask['type'] == 'wake') {
      final raw = model['wake'];
      final wake = raw is Map
          ? _wake(ask, raw, allowOrdinarySpend: allowOrdinarySpend)
          : (raw == null && hasPhone ? {'choice': 'keep'} : null);
      return wake == null ? null : {'wake': wake};
    }
    // Short wakes and server-planned outings have their own schedule.
    final minutes = model['next_wake'];
    final schedule = {
      if (minutes is int && minutes >= 5 && minutes <= 480)
        'next_wake': minutes,
    };
    if (activity != null) {
      return {'action': 'none', 'world': activity, ...schedule};
    }
    return {'action': 'none', ...schedule};
  }

  static Map<String, Object?>? prepare(
    Map turn,
    Map model, {
    bool allowOrdinarySpend = false,
    bool allowExchange = false,
  }) {
    final packet = turn['packet'];
    if (packet is! Map) return null;
    final isle = packet['isle'];
    final ask = isle is Map && isle['ask'] is Map
        ? isle['ask'] as Map
        : const {};
    if (turn['kind'] == 'agency') {
      // Build the independent direct-message channel even when the
      // invitation, route, game or order in this same draft is invalid.
      final phone = social(packet, {'phone': model['phone']});
      final main = _agency(
        packet,
        ask,
        model.containsKey('phone') ? (Map.of(model)..remove('phone')) : model,
        hasPhone:
            phone.isNotEmpty ||
            (model['world'] is Map &&
                model['world']['do'] == 'fx_buy' &&
                model.containsKey('phone')),
        allowOrdinarySpend: allowOrdinarySpend,
        allowExchange: allowExchange,
      );
      if (main == null && phone.isEmpty) return null;
      return {...?main, if (main == null) ..._idle(ask), ...phone};
    }
    if (turn['kind'] == 'jingyu') {
      return social(
        packet,
        model,
        jingyu: true,
        allowOrdinarySpend: allowOrdinarySpend,
      );
    }
    final reply = packet['reply'];
    if (turn['kind'] == 'visit' ||
        turn['kind'] == 'activity' ||
        (turn['kind'] == 'game' && reply is Map && reply['format'] == 'text')) {
      return _speech(
        turn['kind'] as String,
        packet,
        model,
        allowOrdinarySpend: allowOrdinarySpend,
      );
    }
    if (turn['kind'] == 'game') {
      final hint = packet['reply'] is Map ? packet['reply']['hint'] : null;
      if (hint is! String || model.isEmpty) return null;
      // Both town engines default an invalid or absent throw to rock.
      // Ask for a correction instead, only for an actual RPS play turn.
      if (packet['game'] == 'rps' &&
          packet['purpose'] == 'play' &&
          !const {'石头', '剪刀', '布'}.contains(model['play'])) {
        return null;
      }
      final move = Map<String, Object?>.from(model);
      // §3e: private notes belong outside the game engine's answer.
      // An unsolicited note is never sent or allowed to forfeit a move.
      if (_hasMove(move) && !hint.contains('"note"')) move.remove('note');
      final dialogue = <String, String>{};
      for (final field in const ['say', 'text', 'line']) {
        if (!move.containsKey(field) || !hint.contains('"$field"')) continue;
        final raw = move.remove(field);
        if (raw == '') {
          dialogue[field] = '';
        } else {
          final line = _line(raw, 260);
          if (line.isNotEmpty) dialogue[field] = line;
        }
      }
      if (!_gameValue(move, hint)) return null;
      if (!_hasMove(move) &&
          (dialogue.length + move.length < model.length ||
              dialogue.values.contains('')))
        return null;
      return {...move, ...dialogue};
    }
    return null;
  }

  // Rebuild a free answer from the same seat. Never create a replacement
  // order or retain claims tied to an action that did not run.
  static Map<String, Object?>? withoutPurchase(Map turn, Map answer) {
    final kind = turn['kind'];
    if (kind == 'visit' || kind == 'jingyu') {
      final filtered = Map.of(answer);
      if (kind == 'jingyu' &&
          answer['jy'] is List &&
          (answer['jy'] as List).whereType<Map>().any(
            (c) => c['do'] == 'treat',
          )) {
        // A comment under the same post may claim that the drink was paid.
        final posts = (answer['jy'] as List)
            .whereType<Map>()
            .where((c) => c['do'] == 'treat')
            .map((c) => c['post'])
            .toSet();
        filtered['jy'] = (answer['jy'] as List)
            .whereType<Map>()
            .where(
              (c) =>
                  c['do'] != 'treat' &&
                  (c['do'] != 'say' ||
                      !posts.contains(c['post']) ||
                      _independent(c['text'])),
            )
            .toList();
        if (filtered['note'] != null && !_independent(filtered['note']))
          filtered.remove('note');
      }
      final safe = bounded(turn, filtered);
      if (safe == null || safe.isEmpty || spendIntent(turn, safe) != null)
        return null;
      return safe;
    }
    if (kind != 'agency') return null;
    final route = sightseeingOnly(turn, answer);
    final phones = answer['phone'];
    final independent = phones is List
        ? phones.whereType<Map>().where(_independentPhone).toList()
        : const [];
    if (independent.isEmpty) return route;
    final safe = bounded(turn, {...?route, 'phone': independent});
    if (safe == null ||
        safe['phone'] == null ||
        safe.containsKey('gift') ||
        spendIntent(turn, safe) != null)
      return route;
    return safe;
  }

  static Map<String, Object?>? bounded(
    Map turn,
    Map proposed, {
    Iterable<String> privateLines = const [],
    bool allowOrdinarySpend = false,
    bool allowExchange = false,
  }) {
    final out = prepare(
      turn,
      proposed,
      allowOrdinarySpend: allowOrdinarySpend,
      allowExchange: allowExchange,
    );
    if (out == null) return null;
    final packet = turn['packet'] as Map;
    final reply = packet['reply'];
    final limit = reply is Map && reply['max_chars'] is int
        ? reply['max_chars'] as int
        : 1600;
    bool private(Object? value) => echoes(value, privateLines, packet: packet);
    bool fits(Map candidate) {
      final encoded =
          reply is Map &&
              reply['format'] == 'text' &&
              candidate['text'] is String
          ? candidate['text'] as String
          : jsonEncode(candidate);
      return encoded.runes.length <= limit && !private(candidate);
    }

    if (fits(out)) return out;
    final kind = turn['kind'];
    final keep = {...out};
    if (kind == 'agency' &&
        keep['world'] is Map &&
        directActivities.contains((keep['world'] as Map)['do'])) {
      for (final k in ['say', 'intent', 'plan', 'next_wake']) {
        if (!keep.containsKey(k)) continue;
        if (private(keep[k]) || !fits(keep)) keep.remove(k);
        if (fits(keep)) return keep;
      }
    }
    if (kind == 'visit' || kind == 'activity') {
      // A malformed optional control cannot cancel a complete line.
      keep.removeWhere((k, v) => const {'topic', 'how', 'feeling'}.contains(k));
      if (fits(keep)) return keep;
      keep.remove('next');
      if (fits(keep)) return keep;
      final act = keep.remove('act');
      if (act != null &&
          !_independent(
            keep['say'] ?? keep['text'] ?? keep['line'] ?? keep['reply'],
            act,
          ))
        return null;
      return fits(keep) ? keep : null;
    }
    if (kind == 'game' && _hasMove(keep)) {
      keep.removeWhere((k, v) => const {'text', 'say', 'line'}.contains(k));
      return fits(keep) ? keep : null;
    }
    if (kind != 'agency' && kind != 'jingyu') return null;
    // Only independent public components can survive the rejection of a
    // sibling. Never cut a command in half or alter a message to fit.
    if (kind == 'jingyu') keep.remove('note');
    for (final key in ['phone', 'jy']) {
      final parts = keep[key];
      if (parts is! List) continue;
      final list = parts.where((part) => !private(part)).toList();
      if (list.isEmpty) {
        keep.remove(key);
      } else {
        keep[key] = list;
      }
    }
    if (keep.isNotEmpty &&
        fits(keep) &&
        (keep['phone'] != null ||
            keep['jy'] != null ||
            keep['world'] != null ||
            keep['plan'] != null ||
            out['wake'] is Map && (out['wake'] as Map)['choice'] != 'keep'))
      return keep;
    if (kind == 'agency') {
      final primary = Map.of(keep)..remove('phone');
      if ((primary['world'] is Map &&
                  const {
                    'door_step',
                    'reply',
                    'replies',
                  }.contains((primary['world'] as Map)['do']) ||
              primary['wake'] is Map &&
                  (primary['wake'] as Map)['choice'] == 'answer') &&
          fits(primary))
        return primary;
      if (keep['phone'] == null) return null;
      final isle = packet['isle'];
      final ask = isle is Map && isle['ask'] is Map
          ? isle['ask'] as Map
          : const {};
      final phones = (keep['phone'] as List)
          .whereType<Map>()
          .where(_independentPhone)
          .toList();
      keep
        ..clear()
        ..addAll(_idle(ask))
        ..['phone'] = phones;
      if (phones.isNotEmpty && fits(keep)) return keep;
    }
    for (final key in ['phone', 'jy']) {
      final list = keep[key];
      if (list is! List) continue;
      for (final entry in list) {
        final one = <String, Object?>{
          if (kind == 'agency') ...keep,
          key: [entry],
        };
        if (fits(one)) return one;
      }
    }
    return null;
  }
}

String islandPacketData(Map raw, {IslandReading? reading}) {
  final packet = (reading ?? IslandReading()).packet(raw);
  final messages = packet['messages'];
  if (messages is! List || messages.isEmpty) {
    throw const IslandError('回合缺少岛服局面。');
  }
  final parts = <Map<String, String>>[];
  for (final item in messages) {
    if (item is Map && item['content'] is String) {
      parts.add({
        'role': islandText(item['role'], 20),
        'content': item['content'] as String,
      });
    }
  }
  final data = jsonEncode({
    'messages': parts,
    'reply': packet['reply'],
    'actions': packet['actions'],
    if (packet['known_as'] is List) 'known_as': packet['known_as'],
    if (packet['as'] is String) 'as': packet['as'],
    if (packet['reasons'] is List) 'reasons': packet['reasons'],
    if (packet['purpose'] is String) 'purpose': packet['purpose'],
    'ask': packet['isle'] is Map ? packet['isle']['ask'] : null,
  });
  if (parts.isEmpty || data.length > 80000) {
    throw const IslandError('岛服局面无法完整读取。');
  }
  return data.replaceAll(RegExp(r'(?:fbo_|isk_|sk-)[A-Za-z0-9_-]+'), '＊＊＊');
}
