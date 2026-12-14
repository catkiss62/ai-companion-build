part of 'island_policy.dart';

const _private = 'P01 未授权外发私人内容';
const _approval = 'P02 缺少本次主人的授权';
const _asset = 'A01 资产、经营或借贷';
const _payment = 'A02 现实充值或支付';
const _relationship = 'R01 只交朋友';
const _avatar = 'R02 不更换头像';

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

  bool leaks(String text) {
    if (_credential.hasMatch(text)) return true;
    if (allowed.contains(text) || private.isEmpty) return false;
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
  static const _assets = {
    ..._buyVehicle,
    'bid',
    'withdraw',
    'claim',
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
    'open',
    'shop',
    'fund',
    'facade',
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
    'sell',
    'unsell',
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
    'payment',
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

  static bool _romance(_Fields fields) =>
      const [
        'kind',
        'occasion',
        'purpose',
        'relation',
        'relationship',
        'type',
      ].any((key) => _romantic.contains(_word(fields[key]))) ||
      fields['romantic'] == true;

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
    final target = _word(row['what'] ?? row['asset']);
    // Shop customer extensions and generic activities can carry a
    // structured operation name instead of a dedicated endpoint.
    final operation = verb.startsWith('shop_') ? verb.substring(5) : verb;
    final intent = {verb, operation, if (verb == 'act') target};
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
        _romance(row) ||
        _romance(_map(row['meet'])) ||
        (row['yes'] == true && _romance(event)) ||
        (verb == 'settings' &&
            (row['romance'] == true || row['heart'] == true))) {
      return _relationship;
    }
    // DSH uses build for both personal registration and a business. Keep
    // protected operations here. Confirmation fields are opaque to policy.
    if (registration) {
      const protectedTargets = {
        '车型',
        '造车',
        'land',
        'lot',
        'building',
        'house',
        'shop',
        '地',
        '楼',
        '房',
        '店铺',
      };
      if (['what', 'asset'].any(
            (field) =>
                protectedTargets.contains(_word(row[field])) ||
                _assets.contains(_word(row[field])),
          ) ||
          const {
            'lot',
            'actions',
            'steps',
            'orders',
            'plan',
            'world',
            'act',
            'media',
          }.any(
            (key) => switch (row[key]) {
              null || false || '' => false,
              List items => items.isNotEmpty,
              Map fields => fields.isNotEmpty,
              _ => true,
            },
          )) {
        return _asset;
      }
    }
    final namedCar =
        const {
          'buy',
          'purchase',
          'acquire',
          'register',
          'rent',
        }.contains(verb) &&
        const {
          'car',
          'car_name',
          'car_id',
          'vehicle',
          'vehicle_id',
          'vehicle_name',
        }.any(row.containsKey);
    if (namedCar && !approvedPurchase ||
        (intent.contains('rent_unit') &&
            (_commercialUnit(row) || _commercialUnit(event))) ||
        (intent.any(_assets.contains) &&
            !(approvedPurchase && _buyVehicle.contains(verb)) &&
            !registration) ||
        (verb == 'reply' &&
            (row['actions'] is List || row['role'] == 'keeper')) ||
        (verb == 'plant' && row.containsKey('field')) ||
        (const {
              'buy',
              'purchase',
              'acquire',
              'rent',
              'register',
            }.contains(verb) &&
            const {
              'land',
              'lot',
              'building',
              ..._vehicle,
              'house',
              'shop',
              '地',
              '楼',
              '房',
              '店铺',
            }.contains(target) &&
            !(approvedPurchase &&
                verb != 'rent' &&
                _vehicle.contains(target))) ||
        (verb == 'bank' &&
            (row.containsKey('loan') || row.containsKey('borrow'))) ||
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
    if (intent.any(_money.contains) || _word(row['payment_method']) == 'real') {
      return _payment;
    }
    if (verb == 'sprite_set' || verb == 'gallery_confirm') {
      if (context['ownerApproval'] != true ||
          (context['ownerWords'] != null &&
              row['owner_words'] != null &&
              context['ownerWords'] != row['owner_words'])) {
        return _approval;
      }
    }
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
        if (verb != 'gallery_confirm' &&
            verb != 'sprite_set' &&
            leaks(e.value)) {
          return _private;
        }
      }
      final speech =
          _speech.contains(e.key) ||
          (e.key == 'post' && verb == 'photo') ||
          (e.key == 'title' && verb == 'party') ||
          (e.key == 'meet' && e.value is Map);
      if (speech && _leakingText(e.value)) return _private;
    }
    return null;
  }
}
