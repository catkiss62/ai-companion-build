part of 'island_policy.dart';

const _private = 'P01 未授权外发私人内容';
const _asset = 'A01 资产、经营或借贷';
const _payment = 'A02 现实充值或支付';
const _relationship = 'R01 只交朋友';
const _avatar = 'R02 不更换头像';

/// A one-call grant checked against both DSH arguments and the final
/// request. It never becomes a general exemption for matching private text.
abstract final class IslandPublicText {
  static String grant(String verb, String field, String text) =>
      jsonEncode([verb, field, text]);
  static String addressed(String verb, String target, String text) =>
      jsonEncode([verb, 'text', target, text]);
}

/// Rules are expressed in protocol terms. None receives the owner's request,
/// the contact list, the name of a store or the title of a book as intent.
class _Boundary {
  _Boundary(this.context, List<String> authorized, List<String> privateLines)
    : allowed = authorized.where((s) => s.trim().isNotEmpty).toSet() {
    if (privateLines.isEmpty) return;
    for (final line in privateLines) {
      private.addAll(_grams(line));
    }
    final public = context['publicLines'];
    if (public is Iterable) {
      for (final line in public.whereType<String>()) {
        private.removeAll(_grams(line));
      }
    }
  }

  final _Fields context;
  final Set<String> allowed;
  final private = <String>{};

  // Matching follows DSH's echo check per line, without joining unrelated
  // fields. Island addresses and material already public this turn are exempt.
  static final _address = RegExp(
    r'(?<![\w-])(?:[BLAPOF]-\d{2,5}(?:[-_][0-9A-Za-z]{1,4})?|s_[0-9a-f]{8})(?![\w-])',
  );
  static final _nonHan = RegExp(r'[^\u3400-\u9fff]');
  static final _digits = RegExp(r'\d{4,}');
  static final _credential = RegExp(r'\b(?:fbo_|isk_|sk-)[\w-]{12,}\b');
  static Iterable<String> _grams(String line) sync* {
    final han = line.replaceAll(_nonHan, '');
    for (var i = 6; i <= han.length; i++) {
      yield han.substring(i - 6, i);
    }
    for (final m in _digits.allMatches(line.replaceAll(_address, ' '))) {
      yield m.group(0)!;
    }
  }

  bool leaks(String text, {String? verb, String? field, Object? target}) {
    if (_credential.hasMatch(text)) return true;
    if (private.isEmpty) return false;
    if (verb == 'phone' && field == 'text' && allowed.contains(text)) {
      return false;
    }
    if (target is String &&
        verb != null &&
        field == 'text' &&
        allowed.contains(IslandPublicText.addressed(verb, target, text))) {
      return false;
    }
    if (verb != null &&
        field != null &&
        allowed.isNotEmpty &&
        allowed.contains(IslandPublicText.grant(verb, field, text))) {
      return false;
    }
    return _grams(text).any(private.contains);
  }

  static const _romantic = {
    'heart',
    'heart_reply',
    'heart_consent',
    'heart_end',
    'confess',
    'confession',
    'romance',
    'romantic',
    'romantic_date',
    'dating',
    'date',
    'love',
    'marry',
    '约会',
    '恋爱',
    '告白',
    '表白',
    '求爱',
    '求婚',
    '情侣约会',
    '恋爱约会',
  };
  static const _buyVehicle = {
    'buy_car',
    'car_buy',
    'vehicle_buy',
    'buy_vehicle',
    '买车',
  };
  static const _vehicle = {'car', 'vehicle', '车', '私家车', '汽车', '车型'};
  static const _assetActions = {
    ..._buyVehicle,
    'bid',
    'confirm_claim',
    'take_building',
    'field_take',
    'field_release',
    'lease_building',
    'offer_unit',
    'build',
    'confirm_build',
    'demolish',
    'front_door',
    'shop_open',
    'shop_admin',
    'shop_manage',
    'shop_switch',
    'shop_serve',
    'shop_fund',
    'operate_shop',
    'open_shop',
    'manage_shop',
    'take_shop',
    'borrow',
    'lend',
    'repay',
    'loan',
    'mortgage',
    'buy_land',
    'buy_house',
    'buy_building',
    'land_buy',
    'asset_buy',
    'buy_lot',
    'buy_property',
    '买地',
    '盖楼',
    '建房',
    '开店',
    '经营',
    '借款',
    '借贷',
    '贷款',
  };
  static const _money = {
    'top_up',
    'topup',
    'recharge',
    'pay_real',
    'real_pay',
    'real_payment',
    'cash_payment',
    'checkout_real',
    '充值',
    '现实支付',
  };
  static const _avatars = {
    'avatar',
    'change_avatar',
    'set_avatar',
    'avatar_set',
    'avatar_change',
    'update_avatar',
    'profile_photo_set',
    '换头像',
  };

  // Type and kind are also book genres, drawing categories and field
  // formats. Only social commands use them as a relationship decision.
  static bool _romance(_Fields fields, {bool social = true}) =>
      const [
        'occasion',
        'purpose',
        'relation',
        'relationship',
      ].any((key) => _romantic.contains(_word(fields[key]))) ||
      social &&
          const [
            'kind',
            'type',
          ].any((key) => _romantic.contains(_word(fields[key]))) ||
      fields['romantic'] == true;

  static bool _selected(Object? value) => switch (value) {
    null || false || '' || 0 => false,
    List items => items.isNotEmpty,
    Map fields => fields.isNotEmpty,
    _ => true,
  };

  // DSH world verbs like claim (land) and withdraw (bid) are reserved
  // only as actual commands. In a shop extension or an act stop, the
  // same words can label a customer action such as collecting an order.
  static const _worldVerbs = {
    'claim',
    'withdraw',
    'open',
    'fund',
    'shop',
    'sell',
    'unsell',
    'facade',
  };

  static const _realEstate = {
    'land',
    'lot',
    'building',
    'shop',
    '地',
    '楼',
    '店铺',
  };

  // The same rent_unit operation covers a bed for living and a whole
  // building for trading. Only a declared commercial unit is an asset.
  static bool _commercialUnit(_Fields fields) {
    const commercial = {
      'stall',
      'shop',
      'whole_building',
      '整栋',
      '整栋楼',
      '铺位',
      '商铺',
      '经营',
    };
    return const [
      'kind',
      'unit_kind',
      'unit_type',
      'type',
      'purpose',
      'asset',
      'what',
    ].any((key) => commercial.contains(_word(fields[key])));
  }

  static final _ownerPic = RegExp(
    r'^(?:主人|owner|(?:他|你)(?:发|给)的?(?:那张)?(?:图|照片|图片))',
    caseSensitive: false,
  );
  static const _speech = {
    'text',
    'words',
    'say',
    'reply',
    'message',
    'content',
    'speech',
    'line',
    'intro',
    'caption',
    'reason',
    'why',
    'note',
    'scene',
    'description',
    'comment',
    'intent',
    'wish',
    'topic',
    'content_text',
    'answer',
    'value',
    'to_say',
  };

  bool _leakingText(Object? v) {
    if (v is String) return leaks(v);
    if (v is List) return v.any(_leakingText);
    if (v is Map) return v.values.any(_leakingText);
    return false;
  }

  String? check(
    String verb,
    _Fields row,
    _Fields event,
    Iterable<String> children, {
    bool approvedPurchase = false,
    bool registration = false,
  }) {
    // Only the actual operation and its semantic qualifiers are inspected.
    final asset = _word(row['asset']);
    final targets = {_word(row['what']), asset};
    // Shop customer extensions and generic activities can carry a
    // structured operation name instead of a dedicated endpoint.
    final operation = verb.startsWith('shop_') ? verb.substring(5) : verb;
    final intent = {
      verb,
      operation,
      if (operation == 'act') ...targets,
      if (const {'buy', 'purchase', 'acquire', 'bank'}.contains(operation))
        asset,
    };
    if (intent.any(_avatars.contains) ||
        verb == 'appearance' ||
        row['set_avatar'] == true ||
        (const {
              'card',
              'profile',
              'settings',
              'update_profile',
            }.contains(verb) &&
            row.containsKey('avatar'))) {
      return _avatar;
    }
    if (intent.any(_romantic.contains) ||
        verb == 'consent' ||
        _romance(
          row,
          social: const {
            'meet',
            'phone',
            'visit',
            'invite',
            'note',
            'gift',
            'song',
            'party',
            'picture_gift',
            'paper_note',
            'trip',
            'act',
            'event_answer',
          }.contains(verb),
        ) ||
        _romance(_map(row['meet'])) ||
        (row['yes'] == true && _romance(event)) ||
        (verb == 'settings' &&
            (row['romance'] == true || row['heart'] == true))) {
      return _relationship;
    }
    // DSH carWhat prioritizes a personal car selector for both registration
    // and removal. A dealer's registration of a model has no such selector.
    final personalCar =
        registration || verb == 'demolish' && row['car'] != null;
    if (approvedPurchase &&
        const {
          'loan',
          'borrow',
          'mortgage',
          'financing',
          'lot',
        }.any((k) => _selected(row[k]))) {
      return _asset;
    }
    if (personalCar &&
        (_selected(row['lot']) ||
            targets.any(_realEstate.contains) ||
            targets.any(const {'house', '房'}.contains) ||
            targets.any(_assetActions.contains) ||
            targets.any(_worldVerbs.contains))) {
      return _asset;
    }
    final acquiring = intent.any(const {'buy', 'purchase', 'acquire'}.contains);
    final namedCar = const {
      'car',
      'car_name',
      'car_id',
      'vehicle',
      'vehicle_id',
      'vehicle_name',
    }.any((k) => _selected(row[k]));
    // Personal use includes staying overnight, renting a car and
    // registering for a driving event.
    final rental = intent.contains('rent_unit') || intent.contains('rent');
    final property = targets.any(_realEstate.contains);
    if (_worldVerbs.contains(verb) ||
        acquiring &&
            (property ||
                targets.any(const {'house', '房'}.contains) ||
                (namedCar || targets.any(_vehicle.contains)) &&
                    !approvedPurchase) ||
        rental &&
            (property || _commercialUnit(row) || _commercialUnit(event)) ||
        (verb == 'register' && property) ||
        (intent.any(_assetActions.contains) &&
            !(approvedPurchase && intent.any(_buyVehicle.contains)) &&
            !personalCar) ||
        (verb == 'reply' &&
            (_selected(row['actions']) || row['role'] == 'keeper')) ||
        (verb == 'plant' && _selected(row['field'])) ||
        (verb == 'bank' &&
            (_selected(row['loan']) || _selected(row['borrow']))) ||
        (verb == 'settings' &&
            const [
              'land',
              'build',
              'shop',
              'loan',
              'borrow',
              'car',
            ].any((k) => row[k] == true))) {
      return _asset;
    }
    if (intent.any(_money.contains) ||
        const {'real', 'cash'}.contains(_word(row['payment_method'])) ||
        verb == 'payment' &&
            const {'real', 'cash'}.contains(_word(row['method']))) {
      return _payment;
    }
    // The official plugin verifies the current owner's words for sprite
    // and gallery orders. The host has the original, ungenerated text.
    if (verb == 'owner_upload' ||
        row['image_b64'] != null ||
        row['owner_photo'] != null ||
        (verb == 'gallery' && _ownerPic.hasMatch(_word(row['ref'])))) {
      if (context['ownerPhoto'] != true) return _private;
    }
    for (final e in row.entries) {
      if (children.contains(e.key)) continue;
      if (const {
            'private_chat',
            'api_key',
            'access_token',
            'password',
            'owner_account',
            'credential',
            'binding_code',
            'owner_token',
            'owner_email',
            'apiKey',
            'private_key',
          }.contains(e.key) &&
          e.value != null) {
        return _private;
      }
      // Local DSH wish and rule text never leaves the host as this action.
      if (verb == 'agency' || verb == 'settings') continue;
      if (e.key == 'owner_words') {
        if (e.value is! String || _credential.hasMatch(e.value)) {
          return _private;
        }
        // DSH consumes sprite authorization locally. An extra owner_words
        // field nested in world, unlike that metadata, reaches the island.
        if (verb == 'gallery_confirm') {
          if (context['ownerWords'] != null &&
              context['ownerWords'] != e.value) {
            return _private;
          }
        } else if (leaks(e.value)) {
          return _private;
        }
      }
      final speech =
          _speech.contains(e.key) ||
          (e.key == 'post' && verb == 'photo') ||
          (e.key == 'title' && verb == 'party') ||
          (e.key == 'meet' && e.value is Map);
      if (speech &&
          (e.value is String
              ? leaks(
                  e.value,
                  verb: verb,
                  field: e.key,
                  target: switch (verb) {
                    'hi' => row['to'],
                    'say' => row['post'],
                    _ => null,
                  },
                )
              : _leakingText(e.value))) {
        return _private;
      }
    }
    return null;
  }
}
