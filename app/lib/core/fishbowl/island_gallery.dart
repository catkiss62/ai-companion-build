part of 'island_service.dart';

// Finished artwork is a retail purchase. Neither sending a gift card nor
// buying an existing file creates a new weekly generation request.
typedef _GalleryCost = ({String currency, String amount});

String _galleryId(Object? id) => IslandClient.paintId(id) ? id as String : '';

_GalleryCost? _galleryPrice(Map row) {
  final found = <_GalleryCost>{};
  for (final key in [
    'price_coin',
    'total_coin',
    'price_yuan',
    'total_yuan',
    'cents',
  ]) {
    if (!row.containsKey(key)) continue;
    final value = row[key];
    if (key == 'cents' && value is! int) return null;
    final amount = key == 'cents'
        ? islandYuan(value as int)
        : islandAmount(value);
    if ((islandMicros(amount) ?? 0) <= 0) return null;
    found.add((
      currency: key.endsWith('coin') ? 'coin' : 'yuan',
      amount: amount,
    ));
  }
  return found.singleOrNull;
}

bool _galleryLive(Map row, String fish) =>
    row['_staleRead'] != true &&
    row['stale'] != true &&
    row['ok'] != false &&
    (row['fish_id'] == null || row['fish_id'] == fish);

/// The public documentation lists the endpoints, not a universal purchase
/// payload. Follow an actual purchase option from the server. Never convert
/// a row title, shop text, price alone, or an LLM-proposed field into a POST.
class _GalleryWork {
  final String venue, id, title;
  final _GalleryCost? price;
  final Map<String, Object?>? fields;
  bool get isle => fields?['do'] == 'gallery';
  bool get offered => fields != null && price != null;
  _GalleryWork(this.venue, this.id, this.title, this.price, this.fields);

  static _GalleryWork? parse(Map row, String venue, Object? hint) {
    final work = _galleryId(row['work_id']);
    if (work.isEmpty) return null;
    final title = IslandPhotoLibrary.safeText(row['title'] ?? row['name'], 120);
    final price = _galleryPrice(row);
    final shop = _galleryId(row['venue_id'] ?? venue);
    Map<String, Object?>? buy;
    if (price != null &&
        (venue.isEmpty || venue == shop) &&
        (row['venue_id'] == null || shop.isNotEmpty) &&
        row['for_sale'] != false &&
        row['available'] != false &&
        row['sold'] != true &&
        row['owned'] != true &&
        row['buy'] != false &&
        !const {
          'sold',
          'closed',
          'removed',
          'disabled',
          'owned',
        }.contains(row['state']) &&
        !const {
          'commission',
          'recipe',
          'try',
          'photo',
          'paint_social',
        }.contains(row['kind'])) {
      final option = row['world'] ?? row['paint_buy'] ?? row['buy'];
      // A newer island may offer a world action; keep only the exact,
      // single-work purchase. No recipe, trial, nested plan, or quantity.
      if (option is Map && option['do'] == 'gallery') {
        final raw = option['buy'];
        if ((raw == work && !option.containsKey('work_id') ||
                raw == true && option['work_id'] == work) &&
            (!option.containsKey('venue_id') ||
                option['venue_id'] == shop && shop.isNotEmpty) &&
            option.keys.every(
              (k) => {'do', 'buy', 'venue_id', 'work_id'}.contains(k),
            )) {
          buy = {
            'do': 'gallery',
            'buy': raw,
            if (raw == true) 'work_id': work,
            if (option.containsKey('venue_id')) 'venue_id': shop,
          };
        }
      } else if (option is Map &&
          option['work_id'] == work &&
          (!option.containsKey('do') || option['do'] == 'paint_buy') &&
          (!option.containsKey('venue_id') ||
              option['venue_id'] == shop && shop.isNotEmpty) &&
          option.keys.every((k) => {'do', 'work_id', 'venue_id'}.contains(k))) {
        buy = {
          'work_id': work,
          if (option.containsKey('venue_id')) 'venue_id': shop,
        };
      } else if (option == null || option == true || option is String) {
        final command = option is String ? option : hint;
        if (command is String) {
          final shape = command.replaceAll(RegExp(r'\s+'), '');
          if (shape == 'POSTpaint_buy{work_id}') {
            buy = {'work_id': work};
          } else if (shop.isNotEmpty &&
              const {
                'POSTpaint_buy{venue_id,work_id}',
                'POSTpaint_buy{work_id,venue_id}',
              }.contains(shape)) {
            buy = {'venue_id': shop, 'work_id': work};
          }
        }
      }
    }
    return _GalleryWork(shop, work, title, price, buy);
  }

  String get summary {
    final cost = price;
    return [
      if (venue.isNotEmpty) '店号 $venue',
      '作品号 $id',
      if (title.isNotEmpty) '《$title》',
      if (cost != null) '${cost.amount}${cost.currency == 'coin' ? '鲸币' : '元'}',
      offered ? '可买成品' : '仅供查看，未核实购买条件',
    ].join(' · ');
  }
}

class _GalleryPage {
  final works = <_GalleryWork>[];
  final shops = <String>{};
  final List<String> notes = [];
  bool incomplete = false;

  void read(Map page, String fish, String venue) {
    _checkQueryBinding(page, fish, fresh: true);
    if (!_galleryLive(page, fish)) throw const IslandError('画廊资料有变，请再查一次。');
    if (venue.isNotEmpty &&
        page['venue_id'] != null &&
        page['venue_id'] != venue) {
      throw const IslandError('画铺号与要查的店铺不符。');
    }
    void catalog(Map group, String shop, {bool nested = false}) {
      if (group['ok'] == false ||
          group['stale'] == true ||
          group['_staleRead'] == true) {
        incomplete = true;
        return;
      }
      final id = _galleryId(group['venue_id'] ?? shop);
      if (shop.isNotEmpty && id != shop) return;
      if (id.isNotEmpty) {
        final name = IslandPhotoLibrary.safeText(
          group['name'] ?? group['shop'],
          64,
        );
        shops.add('画铺 $name · 店号 $id');
      }
      if (group['more'] == true ||
          group['has_more'] == true ||
          group['next'] != null &&
              group['next'] != false &&
              group['next'] != '' &&
              group['next'] != 0 ||
          nested &&
              ![
                'works',
                'pictures',
                'items',
                'gallery',
              ].any((k) => group[k] is List)) {
        incomplete = true;
      }
      for (final key in [
        'works',
        'pictures',
        'items',
        'gallery',
        'shops',
        'venues',
        'paint_shops',
        '画铺',
      ]) {
        final rows = group[key];
        if (rows is! List) continue;
        if (group['total'] is int && (group['total'] as int) > rows.length) {
          incomplete = true;
        }
        for (final row in rows.whereType<Map>()) {
          if (row['work_id'] != null) {
            if (!_galleryLive(row, fish) ||
                row['private'] == true ||
                row['nsfw'] == true) {
              incomplete = true;
              continue;
            }
            final work = _GalleryWork.parse(row, id, group['buy']);
            if (work != null) works.add(work);
          } else if (!nested && row['venue_id'] != null) {
            catalog(row, id, nested: true);
          } else if (row['recipe'] != null ||
              row['studio'] != null ||
              row['spot'] != null) {
            final code = _galleryId(
              row['recipe'] ?? row['studio'] ?? row['spot'],
            );
            if (code.isNotEmpty) {
              shops.add(
                '${IslandPhotoLibrary.safeText(row['name'], 64)} · $code',
              );
            }
          }
        }
      }
    }

    catalog(page, venue);
    if (page['text'] is String && page['text'].trim().isNotEmpty) {
      notes.add(IslandPhotoLibrary.safeText(page['text'], 900));
    }
  }

  String describe() {
    final lines = [
      ...shops.take(20),
      ...works.take(25).map((w) => w.summary),
      ...notes,
    ];
    if (lines.isEmpty) return '尚未查到正在展示的画铺或成品画。';
    return islandText('画廊公开资料（仅查看，未购买）。${lines.join('。')}', 3000);
  }
}

// The title and the maximum payment must travel together. The price still
// comes exclusively from the matching live offer, never from the planner.
typedef _RetailIntent = ({String target, bool title, int? limit, bool coins});

_RetailIntent? _retailIntent(String text) {
  final line = text.trim();
  final directive = line.replaceAll(RegExp('《[^《》]*》'), '作品');
  if (line.length > 2000 ||
      IslandOwnerRequest.blocked(directive) ||
      islandOwnerReadOnly(directive) ||
      !RegExp('画廊|画铺|成品画|成画|画作|作品号|买下?画').hasMatch(directive) ||
      !RegExp('鱼缸岛|鲸鱼岛|岛上').hasMatch(directive) ||
      RegExp(
        r'别买|算了|不要|不用|先别|不买|没让|不许|改成|改买|暂缓|以后|下次|明天|假如|假设|如果|举例|转述|他说|她说|预览|报价|是否|要不要|[？?「」“”"]',
      ).hasMatch(directive) ||
      RegExp('买|购买|购入').allMatches(directive).length != 1) {
    return null;
  }

  // Accept a final independent order after context, but do not discard
  // qualifiers from earlier clauses or treat a price question as a cap.
  final match = RegExp(
    r'(?:^|[。!！；;，,\n])\s*'
    r'(?:(?:小鲸鱼|请你|帮我|麻烦你|麻烦|给我|现在|立刻|马上|直接|就|请|你|在|去|到|鱼缸岛上?|鲸鱼岛上?|岛上|的?画廊|的?画铺)[，,\s]*){0,16}'
    r'(?:买下|购买|买|购入)(?:那幅|这幅|一幅|那张|这张|一张)?(?:成品画|成画|画作|画廊的画|画铺的画|作品号|画)?\s*'
    r'(?:《([^《》\n]{1,80})》|([A-Za-z0-9_-]{1,80}))[吧呀啊啦\s]*'
    r'(?:[，,。；;\s]*(?:最多|最高|不能超过|不超过|别超过|别超|不能超|限额|预算|只花|上限|封顶|限价|至多|不得超过)'
    r'(?:为|是|只|可|能|花费?|用|[：:￥¥\s])*[0-9]+(?:\.[0-9]{1,6})?\s*(?:元|块钱?|饭票|鲸币|毛钱?|角|分))?[吧呀啦。！!\s]*$',
  ).firstMatch(line);
  if (match == null) return null;
  final before = line
      .substring(0, match.start)
      .replaceAll(RegExp('《[^《》]*》'), '');
  if (RegExp(
    r'最多|最高|超过|别超|不能超|限额|预算|只花|上限|封顶|限价|至多|鲸币|元|饭票|低于|高于|不贵|再说|先给我|等我|确认|打算|不想|不准|禁止|无法|不能|例子|比如',
  ).hasMatch(before)) {
    return null;
  }
  final cap = RegExp(
    r'([0-9]+(?:\.[0-9]{1,6})?)\s*(元|块钱?|饭票|鲸币|毛钱?|角|分)[吧呀啦。！!\s]*$',
  ).firstMatch(match[0]!.replaceAll(RegExp('《[^《》]*》'), ''));
  final target = (match[1] ?? match[2])?.trim();
  if (target == null || target.isEmpty) return null;
  int? limit;
  if (cap != null) {
    final amount = islandMicros(cap[1]);
    if (amount == null) return null;
    limit =
        amount ~/
        switch (cap[2]) {
          '毛钱' || '毛' || '角' => 10,
          '分' => 100,
          _ => 1,
        };
  }
  return (
    target: target,
    title: match[1] != null,
    limit: limit,
    coins: cap?[2] == '鲸币',
  );
}

bool _fitsRetailLimit(_RetailIntent? order, _GalleryCost price, Map profile) {
  final limit = order?.limit;
  if (order == null || limit == null) return true;
  final amount = islandMicros(price.amount);
  if (amount == null || amount <= 0 || limit <= 0) return false;
  final coinOrder = price.currency == 'coin';
  if (coinOrder == order.coins) return amount <= limit;
  final rate = islandMicros(profile['coinRateDay']);
  if (rate == null || rate <= 0) return false;
  final scale = BigInt.from(1000000);
  final exchange = BigInt.from(rate);
  return BigInt.from(amount) * (coinOrder ? exchange : scale) <=
      BigInt.from(limit) * (order.coins ? exchange : scale);
}

extension IslandGallery on IslandService {
  static String? purchaseTarget(String text) => _retailIntent(text)?.target;

  Future<_GalleryPage> _galleryPage(String nonce, String venue) async {
    final b = await _require(nonce, enabled: true);
    final fish = b['id'] as String, token = b['token'] as String;
    if (venue.isNotEmpty && !IslandClient.paintId(venue)) {
      throw const IslandError('需要岛上提供的画铺号。');
    }
    final page = _GalleryPage();
    try {
      final raw = await client.paintShops(token, venue: venue);
      await _require(nonce, enabled: true);
      page.read(raw, fish, venue);
    } on IslandError catch (e) {
      if (e.status != 404 && e.code != 'TOWN_OLD_QUIET' && e.code != 'off') {
        rethrow;
      }
    }
    if (page.works.isEmpty && page.shops.isEmpty) {
      await _require(nonce, enabled: true);
      final shops = await client.look(
        token,
        '店',
        filters: {'kind': '画廊', if (venue.isNotEmpty) 'spot': venue},
      );
      await _require(nonce, enabled: true);
      page.read(shops, fish, venue);
      if (page.works.isEmpty && page.shops.isEmpty && page.notes.isEmpty) {
        final guide = await client.look(token, '怎么做', verb: '画廊');
        await _require(nonce, enabled: true);
        _checkQueryBinding(guide, fish, fresh: true);
        if (guide['ok'] == true) {
          page.notes.add('未核实在售作品。画廊说明：${islandReadText(guide, limit: 900)}');
        }
      }
    }
    return page;
  }

  Future<String> galleryBrowse(String nonce, {String venue = ''}) async {
    final page = await _galleryPage(nonce, venue);
    return page.describe();
  }

  Future<String> buyGallery(
    String nonce,
    String messageId,
    String userText,
    String workId,
    Future<bool> Function() stopped, {
    String venue = '',
    bool autonomous = false,
    IslandPhotoLibrary? library,
  }) async {
    final order = autonomous ? null : _retailIntent(userText);
    final byTitle = order?.title == true;
    final requested = autonomous ? workId : order?.target;
    if (messageId.isEmpty ||
        workId.isEmpty ||
        requested == null ||
        requested.isEmpty ||
        (autonomous
            ? !_galleryTurn(messageId, workId, userText)
            : !byTitle && requested != workId) ||
        await stopped()) {
      return '未核实要买的成品画，没有下单。';
    }
    final b = await _require(nonce, enabled: true);
    final fish = b['id'] as String, token = b['token'] as String;
    final profile = await store.profile(fish, at: clock());
    final epoch = profile['epoch'] as int;
    if (profile['autonomous'] != true || profile['websitePaused'] == true) {
      return '岛上行动已暂停，未购买成品画。';
    }
    Future<bool> current() async =>
        !await stopped() && await sameIslandOwner(nonce, epoch);
    final ref =
        'ia_${const Uuid().v5(Namespace.url.value, 'fishbowl/gallery/$fish/$messageId').replaceAll('-', '')}';
    final existing = await store.savedTurn(fish, ref);
    if (existing != null) {
      // A later attempt may only finish reading a previously paid file.
      final cached = jsonDecode(existing['answer'] as String);
      if (existing['done'] == 1 &&
          cached is Map &&
          cached['paint_delivery'] is Map &&
          cached['paint_delivery']['binding'] ==
              IslandPhotoLibrary.key(fish, nonce) &&
          cached['paint_delivery']['at'] is int &&
          clock().millisecondsSinceEpoch -
                  (cached['paint_delivery']['at'] as int) <=
              7 * 86400000 &&
          await current()) {
        return _collectGallery(
          fish,
          token,
          ref,
          cached['paint_delivery'],
          current,
          library,
        );
      }
      return '这次成品画订单已处理，未重复下单。';
    }
    // An inferred venue must never turn a globally ambiguous title into
    // an apparently unique order. A title only binds across a complete list.
    final page = await _galleryPage(nonce, byTitle ? '' : venue);
    final work = page.works
        .where((w) => byTitle ? w.title == requested : w.id == requested)
        .singleOrNull;
    if (work == null ||
        !work.offered ||
        byTitle &&
            (page.incomplete || workId != requested && workId != work.id) ||
        venue.isNotEmpty && venue != work.venue) {
      return '没有核实到唯一、带购买选项和标价的在售成品画，未下单。';
    }
    if (!await current()) return '接管状态已变，未购买成品画。';
    final cost = work.price!;
    final start = clock(),
        expires = clock()
            .add(const Duration(seconds: 25))
            .millisecondsSinceEpoch;
    final window = IslandModelWindow.fromPacket({
      'kind': 'agency',
      'deadline': expires / 1000,
    }, start);
    await _ensureCoinRate(fish, token, window, stopped);
    final currentProfile = await store.profile(fish, at: clock());
    if (!_fitsRetailLimit(order, cost, currentProfile)) {
      return '成品画标价超过你给的限额或缺少当日换算依据，未提交。';
    }
    if (currentProfile['websitePaused'] == true ||
        currentProfile['epoch'] != epoch ||
        currentProfile['canSpend'] != true ||
        cost.currency == 'coin' && currentProfile['coinLeft'] == null ||
        window.modelTime == Duration.zero ||
        !await current() ||
        !await store.stageTurn(
          fish,
          ref,
          {'paint_buy': work.id},
          expires,
          clock(),
          coinIntent: {
            'kind': 'act',
            'label': '成品画',
            cost.currency: cost.amount,
          },
          coinEpoch: epoch,
        )) {
      return '当前额度、报价或订单状态不足以确认这次购买，未下单。';
    }
    var sent = false;
    Future<void> record(String state, String detail) async {
      try {
        await store.decision(
          fish,
          'act:$ref',
          clock(),
          '购买成品画',
          detail,
          state: state,
        );
      } catch (_) {
        // Loss of a diagnostic row must not cause another paid request.
      }
    }

    Future<String> pending() async {
      await record('待核对', '成品画订单待岛服核对，未重复提交。');
      return '成品画订单结果待核对，未重复提交。';
    }

    try {
      // An independent next action may name the same already bought work.
      // Only the oldest live reservation is permitted to dispatch; a missing
      // receipt must never lead to another purchase of the identical file.
      final prefix = jsonEncode({'paint_buy': work.id}).split('}').first;
      final previous = await (await store.db).rawQuery(
        "SELECT 1 FROM island_turns t WHERE fish=? AND done<>2 AND "
        "rowid<(SELECT rowid FROM island_turns WHERE fish=? AND turn=?) AND "
        "(sent=1 OR expires>?) AND substr(answer,1,?)=? LIMIT 1",
        [
          fish,
          fish,
          ref,
          clock().millisecondsSinceEpoch,
          prefix.length,
          prefix,
        ],
      );
      if (previous.isNotEmpty) return '这幅成品画已有订单，未重复购买。';
      if (!await current() ||
          window.modelTime == Duration.zero ||
          !await store.dispatch(
            fish,
            ref,
            epoch,
            expectedSent: 0,
            now: clock(),
          )) {
        return '本次成品画订单已失效，没有发出。';
      }
      sent = true;
      final ack = await client.buyPainting(
        token,
        fish,
        ref,
        work.fields!,
        isle: work.isle,
      );
      final receipt = ack['receipt'];
      // The server may reject isle/act inside HTTP 200. An unrelated
      // refusal cannot release this request's reservation.
      if (ack['_turnRefused'] == true &&
          ack['ok'] == false &&
          ack['_staleRead'] != true &&
          ack['stale'] != true &&
          (ack['fish_id'] == null || ack['fish_id'] == fish) &&
          (ack['ref'] == null || ack['ref'] == ref) &&
          (ack['work_id'] == null || ack['work_id'] == work.id) &&
          (ack['venue_id'] == null || ack['venue_id'] == work.venue) &&
          ack['order_id'] == null &&
          ack['item_id'] == null &&
          ack['receipt_id'] == null &&
          receipt == null &&
          ack['receipt_pending'] != true &&
          [
            'spent_yuan',
            'amount_yuan',
            'spent_coin',
            'amount_coin',
            'paid_coin',
            'coin',
            'paid_yuan',
          ].every((k) => ack[k] == null || islandMicros(ack[k]) == 0) &&
          await activeBinding(nonce) &&
          await store.rejectCoinTurn(fish, ref, epoch)) {
        await record('未办成', '岛服明确未受理这次成品画购买。');
        return '岛服没有受理这次成品画购买。';
      }
      if (!await activeBinding(nonce) ||
          ack['receipt_pending'] == true ||
          ack['code'] == 'unavailable' ||
          ack['private'] == true ||
          ack['nsfw'] == true ||
          receipt is Map &&
              ['work_id', 'order_id', 'item_id', 'venue_id', 'receipt_id'].any(
                (k) =>
                    ack[k] != null &&
                    receipt[k] != null &&
                    ack[k] != receipt[k],
              ) ||
          ack['ok'] == false ||
          receipt != null && receipt is! Map ||
          [ack, if (receipt is Map) receipt].any(
            (row) =>
                !_galleryLive(row, fish) ||
                row['ref'] != null && row['ref'] != ref ||
                row['work_id'] != null && row['work_id'] != work.id ||
                row['venue_id'] != null && row['venue_id'] != work.venue ||
                row['state'] != null &&
                    !const {
                      'done',
                      'bought',
                      'paid',
                      'delivered',
                    }.contains(row['state']) ||
                row['do'] != null &&
                    !const {'paint_buy', 'gallery'}.contains(row['do']),
          )) {
        return await pending();
      }
      final row = receipt is Map ? receipt : ack;
      final order = _galleryId(row['order_id'] ?? ack['order_id']);
      final item = row['item_id'] ?? ack['item_id'];
      final pictures = row['pictures'] ?? ack['pictures'];
      final delivered =
          order.isNotEmpty && pictures is List && pictures.isNotEmpty;
      if (ack['ok'] != true && !delivered && row['ok'] != true) {
        return await pending();
      }
      final movement = IslandWallet.movement({
        'ref': ref,
        'ok': true,
        'receipt': {
          ...row,
          if (row['amount_coin'] == null &&
              row['spent_coin'] == null &&
              row['paid_coin'] != null)
            'spent_coin': row['paid_coin'],
        },
      });
      if (movement != null) {
        await IslandCoinLedger.observe(await store.db, fish, clock(), movement);
      }
      final file = delivered
          ? _galleryFile(order, work, pictures, ack['done'] ?? row['done'])
          : null;
      final now = clock().millisecondsSinceEpoch;
      final inAlbum = item is String && _islandImageId.hasMatch(item);
      await (await store.db).transaction((tx) async {
        await tx.update(
          'island_turns',
          {
            'done': 1,
            if (file != null) 'expires': now + 120000,
            'answer': jsonEncode({
              'paint_buy': work.id,
              if (file != null)
                'paint_delivery': {
                  ...file,
                  'binding': IslandPhotoLibrary.key(fish, nonce),
                  'at': now,
                },
            }),
          },
          where: 'fish=? AND turn=? AND sent=1 AND done=0',
          whereArgs: [fish, ref],
        );
        if (file == null && inAlbum) {
          await _enqueueIslandImage(tx, fish, 'gallery:$ref', now, {
            'item_id': item,
          });
        }
      });
      await record('已受理', '岛服已收到成品画订单，扣款与交付以回执为准。');
      if (file != null) {
        return await _collectGallery(fish, token, ref, file, current, library);
      }
      if (inAlbum && await current()) {
        try {
          final result = await queueIslandPhoto(
            nonce,
            item,
            cancelled: () async => !await current(),
            library: library,
          );
          if (result.startsWith('已保存到手机相册')) return '成品画已保存到本机相册。';
          return '岛服已受理成品画订单。$result';
        } on IslandError {
          return '成品画订单已受理，本机暂未收到原图。';
        }
      }
      return '岛服已受理成品画订单，尚未确认原图交付。';
    } on IslandError catch (e) {
      if (!sent) rethrow;
      if (e.turnRefused && await store.rejectCoinTurn(fish, ref, epoch)) {
        await record('未办成', '岛服明确未受理这次成品画购买。');
        return '岛服没有受理这次成品画购买。';
      }
      return await pending();
    } finally {
      if (!sent) await store.releaseCoinTurn(fish, ref);
    }
  }

  static bool _galleryTurn(String message, String id, String userText) =>
      userText.isEmpty &&
      message.startsWith('turn:') &&
      RegExp(r'^[a-zA-Z0-9_-]{1,100}$').hasMatch(message.substring(5)) &&
      IslandClient.paintId(id);

  static Map<String, Object?>? _galleryFile(
    String order,
    _GalleryWork work,
    List pictures,
    Object? done,
  ) {
    if (pictures.length != 1 || pictures.single is! Map) return null;
    final pic = pictures.single as Map;
    final n = pic['n'], parts = pic['parts'], bytes = pic['bytes'];
    if (pic['private'] == true ||
        pic['nsfw'] == true ||
        pic['work_id'] != work.id ||
        n is! int ||
        n < 0 ||
        n > 99 ||
        parts is! int ||
        parts < 1 ||
        parts > 128 ||
        bytes is! int ||
        bytes < 12 ||
        bytes > 8 * 1024 * 1024) {
      return null;
    }
    return {
      'order': order,
      'work': work.id,
      'title': work.title,
      'n': n,
      'parts': parts,
      'bytes': bytes,
      if (done == 'POST paint_done {order_id}' ||
          done == 'POST paint_done {order_id, n}')
        'done': done,
    };
  }

  Future<String> _collectGallery(
    String fish,
    String token,
    String ref,
    Map file,
    Future<bool> Function() current,
    IslandPhotoLibrary? library,
  ) async {
    final order = file['order'] as String, work = file['work'] as String;
    final index = file['n'] as int;
    final identity = 'paint:$order:$work';
    final photo = library ?? IslandPhotoLibrary();
    bool saved = false;
    try {
      if (!await current() ||
          await _imageVetoed(
            await store.db,
            fish,
            IslandPhotoLibrary.key(fish, identity),
          )) {
        return '已收到成品画回执，本次未保存图片。';
      }
      await photo.importPhoto(
        fish: fish,
        item: {
          'item_id': identity,
          'kind': 'paint',
          'what': '成品画《${file['title']}》',
        },
        current: current,
        download: (_) async {
          final raw = <int>[];
          for (var i = 0; i < (file['parts'] as int); i++) {
            if (!await current()) throw const IslandError('取画暂停。');
            final part = await client.paintingPart(token, order, index, i);
            if (!_galleryLive(part, fish) ||
                part['part'] != i ||
                part['total'] != file['parts'] ||
                part['bytes'] != file['bytes'] ||
                part['data'] is! String ||
                part['order_id'] != null && part['order_id'] != order ||
                part['work_id'] != null && part['work_id'] != work ||
                part['n'] != null && part['n'] != index) {
              throw const IslandError('画作分片不符。');
            }
            raw.addAll(base64Decode(part['data'] as String));
            if (raw.length > (file['bytes'] as int)) {
              throw const IslandError('画作超过标注大小。');
            }
          }
          if (raw.length != file['bytes']) throw const IslandError('未收齐画作。');
          IslandPhotoLibrary.mime(raw);
          return raw;
        },
      );
      saved = true;
      if (file['done'] != null) {
        if (!await current()) return '成品画已保存到本机相册，岛服签收状态待核对。';
        final ack = await client.confirmPainting(
          token,
          order,
          n: file['done'] == 'POST paint_done {order_id, n}' ? index : null,
        );
        if (ack['ok'] != true || !_galleryLive(ack, fish)) {
          return '成品画已保存到本机相册，岛服签收状态待核对。';
        }
      }
      await (await store.db).update(
        'island_turns',
        {
          'answer': jsonEncode({'paint_buy': work}),
        },
        where: 'fish=? AND turn=? AND done=1',
        whereArgs: [fish, ref],
      );
      return '成品画已保存到本机相册。';
    } catch (_) {
      return saved ? '成品画已保存到本机相册，岛服签收状态待核对。' : '已收到成品画订单回执，原图暂未收齐，没有重复购买。';
    }
  }

  // File recovery is deliberately separate from the order. No path here
  // creates, replays or modifies a purchase. Acquire a single delivery at
  // a time and honour a two-minute lease across workers/process restarts.
  Future<void> recoverGallery({IslandPhotoLibrary? library}) async {
    final b = await _binding();
    if (b == null) return;
    final fish = b['id'] as String, nonce = b['nonce'] as String;
    final profile = await store.profile(fish, withBudget: false);
    if (profile['enabled'] != true ||
        profile['autonomous'] != true ||
        profile['websitePaused'] == true) {
      return;
    }
    final epoch = profile['epoch'] as int;
    final now = clock().millisecondsSinceEpoch;
    final db = await store.db;
    final pending = await db.rawQuery(
      "SELECT t.turn,t.answer,t.expires FROM island_turns t JOIN island_coin_orders c "
      "ON c.fish=t.fish AND c.turn=t.turn WHERE t.fish=? AND t.sent=1 AND t.done=1 "
      "AND t.expires<=? AND c.epoch=? AND c.phase IN ('sent','done') "
      "AND t.answer LIKE ? ORDER BY t.expires LIMIT 1",
      [fish, now, epoch, '{"paint_buy":%,"paint_delivery":%'],
    );
    if (pending.isEmpty) return;
    final row = pending.single;
    final ref = row['turn'] as String;
    final raw = jsonDecode(row['answer'] as String) as Map;
    final file = raw['paint_delivery'] as Map;
    final tries = file['attempts'] as int? ?? 0;
    if (tries >= 6 ||
        file['binding'] != IslandPhotoLibrary.key(fish, nonce) ||
        now - (file['at'] as int) > 7 * 86400000) {
      await db.update(
        'island_turns',
        {
          'answer': jsonEncode({'paint_buy': raw['paint_buy']}),
        },
        where: 'fish=? AND turn=? AND expires=?',
        whereArgs: [fish, ref, row['expires']],
      );
      return;
    }
    final leased = await db.update(
      'island_turns',
      {
        'expires': now + (120000 << tries),
        'answer': jsonEncode({
          'paint_buy': raw['paint_buy'],
          'paint_delivery': {...file, 'attempts': tries + 1},
        }),
      },
      where: 'fish=? AND turn=? AND done=1 AND expires=? AND answer=?',
      whereArgs: [fish, ref, row['expires'], row['answer']],
    );
    if (leased != 1) return;
    final response = await _collectGallery(
      fish,
      b['token'] as String,
      ref,
      file,
      () async => await sameIslandOwner(nonce, epoch),
      library,
    );
    if (response.startsWith('成品画已保存')) {
      await store.decision(
        fish,
        'act:$ref',
        clock(),
        '购买成品画',
        response,
        state: '已完成',
      );
    }
  }
}

bool isGalleryRetail(Map row) => ['action', 'do', 'kind', 'what'].any(
  (key) => const {
    'paint_buy',
    'paint_bought',
    'gallery_bought',
    'isle:gallery_buy',
  }.contains(row[key]),
);
