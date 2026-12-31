import 'cedar_game_protocol.dart';

/// Facts from one player response, never from a guide, chat or a proposed action.
/// A cabinet only covers regular prizes. The draw pool has its own inventory.
class CedarArcadeReceipt {
  const CedarArcadeReceipt._({
    this.winnings,
    this.prices = const {},
    this.names = const {},
    this.owned = const {},
    this.ownedNames = const {},
    this.complete = false,
    this.acquired,
    this.alreadyOwned,
    this.insufficient,
  });

  final int? winnings;
  final Map<String, int> prices;
  final Map<String, String> names;
  final Set<String> owned;
  final Set<String> ownedNames;
  final bool complete;
  final String? acquired;
  final String? alreadyOwned;
  final String? insufficient;

  bool get declinedPurchase => alreadyOwned != null || insufficient != null;

  static String commandFor(String action, Map<String,Object?> params) {
    final raw = params['command'];
    return action == 'cmd' && raw is String &&
        params.keys.every((k) => k == 'slot' || k == 'command') ? raw : '';
  }

  bool get isEmpty => winnings == null && prices.isEmpty &&
      owned.isEmpty && ownedNames.isEmpty;

  static const _empty = CedarArcadeReceipt._();
  static const _id = r'([a-z][a-z0-9_]{0,47})';
  static const _amount = r'([0-9]{1,9})';
  // An icon followed by a display name. Never use descriptive prose as an ID.
  static const _item = r'[^\s\x00-\x7f\u3400-\u9fff]{1,12} +([a-zA-Z0-9\u3400-\u9fff·]{1,32})';
  static final _balance = RegExp(r'^💰 筹码 [0-9]+ *[｜|] *(?:🏆 )?winnings ' + _amount + r'$');
  static final _buy = RegExp('^prize buy ' + _id + r'$');
  static final _browse = RegExp(r'^prize(?: (?:browse|list|show)(?: (all|wear|gift|decor))?)?$');
  static final _equip = RegExp('^用 prize equip ' + _id + r' 戴上。$');
  static final _duplicate = RegExp('^' + _item +
      r'？(?:你已经有了。prize mine 看看。|已经装上了。|已经拿过了。她每件只留一份。)$');
  static final _short = RegExp('^' + _item + ' 要 ' + _amount +
      ' winnings——你只赢到 ' + _amount + r'。$');
  static final _listed = RegExp(r'^(✅ +)?' + _item + ' +' + _amount + r' +币(?: +.*)?$');
  static final _mine = RegExp('^' + _item + r'(?: 📌 戴着)?$');
  static final _album = RegExp(r'^【图鉴】 [0-9]+/[0-9]+$');
  static final _albumItem = RegExp('^✅ ' + _item + r'$');
  static final _hidden = RegExp(r'^❓ +\?\?\? +[0-9]+ 币$');
  static final _name = RegExp('^' + _item + r'$');
  static final _draw = RegExp('^' + _item + r'（价值 [0-9]+ 币）$');
  static final _credits = RegExp(r'^🏆 winnings ' + _amount + r'(?:（兑奖凭证.*）)?$');

  static CedarArcadeReceipt parse({
    required String command,
    required String text,
    required bool failed,
  }) {
    if (text.isEmpty || text.length > 32768 || command.length > 96 ||
        command.contains(RegExp(r'[^a-zA-Z0-9_ \t]'))) return _empty;
    final cmd = command.trim().toLowerCase().replaceAll(RegExp(r'[ \t]+'), ' ')
        .replaceFirst(RegExp(r'^prizes\b'), 'prize');
    final id = _buy.firstMatch(cmd)?[1];
    final browse = _browse.firstMatch(cmd);
    if (id == null && browse == null && !const {
      'chips', 'prize mine', 'prize album', 'prize collection', 'gacha',
    }.contains(cmd)) {
      return _empty;
    }
    final body = CedarActionFeedback.businessText(text).replaceAll('\r\n', '\n');
    final lines = body.split('\n')
        .map((line) => line.trim()).where((line) => line.isNotEmpty).toList();
    if (lines.isEmpty || lines.length > 512) return _empty;
    if (id != null) {
      // A business rejection can be delivered inside a successful envelope.
      final duplicate = _duplicate.firstMatch(lines.first);
      if (duplicate != null && lines.length == 1) {
        return CedarArcadeReceipt._(alreadyOwned: id, owned: {id}, names: {id: duplicate[1]!});
      }
      final short = _short.firstMatch(lines.first);
      if (short != null && (lines.length == 1 ||
          (lines.length == 2 && lines.last == '再去赢两把。'))) {
        final cost = int.parse(short[2]!);
        final available = int.parse(short[3]!);
        if (available >= cost) return _empty;
        return CedarArcadeReceipt._(insufficient: id, winnings: available,
            prices: {id: cost}, names: {id: short[1]!});
      }
    }
    if (failed || lines.length < 2) return _empty;
    if (cmd == 'chips' && RegExp(r'^💰 筹码 [0-9]+(?:（.*）)?$').hasMatch(lines.first)) {
      final credit = _credits.firstMatch(lines[1]);
      if (credit == null || lines.skip(2).any(_credits.hasMatch)) return _empty;
      return CedarArcadeReceipt._(winnings: int.parse(credit[1]!));
    }
    if (browse != null) return _cabinet(lines, browse[1] ?? 'all');
    if (cmd == 'prize album' || cmd == 'prize collection' || cmd == 'prize mine') {
      return _inventory(lines, album: cmd != 'prize mine');
    }
    // Purchase and draw results both have a labelled balance footer.
    final footer = _balance.firstMatch(lines.last);
    if (footer == null || lines.length < 3) return _empty;
    final available = int.parse(footer[1]!);
    final equipped = _equip.firstMatch(lines[lines.length - 2])?[1];
    if (cmd == 'gacha') {
      final prizes = lines.map(_draw.firstMatch).whereType<RegExpMatch>().toList();
      if (prizes.length != 1) return _empty;
      // A duplicate draw has no equip line. Its item value is not a price.
      if (equipped == null) return CedarArcadeReceipt._(winnings: available);
      return CedarArcadeReceipt._(winnings: available, acquired: equipped,
          owned: {equipped}, names: {equipped: prizes.single[1]!});
    }
    final name = _name.firstMatch(lines.first);
    // Decorations have no equip or album marker. Require the purchase layout
    // (header, blank line, scene, blank line, labelled balance) in that case.
    if (id == null || name == null || (equipped != null && equipped != id) ||
        lines.any((line) => line.contains('prize buy '))) return _empty;
    if (equipped == null && lines[lines.length - 2] != '（图鉴已记录）') {
      if (!body.startsWith('${lines.first}\n\n') ||
          !body.endsWith('\n\n${lines.last}') ||
          lines.any((line) => line.contains('prize equip '))) return _empty;
    }
    return CedarArcadeReceipt._(winnings: available, acquired: id, owned: {id},
        names: {id: name[1]!});
  }

  // These two pages omit IDs. Only an unambiguous match in the same save
  // may later connect a listed name to a regular prize.
  static CedarArcadeReceipt _inventory(List<String> lines, {required bool album}) {
    if (album ? !_album.hasMatch(lines.first) : !lines.first.startsWith('【我的兑奖券】')) {
      return _empty;
    }
    final names = <String>{};
    var inList = false;
    for (final line in lines.skip(1)) {
      final heading = album
          ? const {'穿戴装扮：', '她留给你的：', '游戏厅装修：'}.contains(line)
          : line.startsWith('她为你戴的（') || line.startsWith('她留给你的（') || line == '装修：';
      if (heading) {
        inList = true;
        continue;
      }
      if (!inList) return _empty;
      if (album && _hidden.hasMatch(line)) continue;
      final item = (album ? _albumItem : _mine).firstMatch(line);
      if (item == null) return _empty;
      names.add(item[1]!);
    }
    return CedarArcadeReceipt._(ownedNames: names);
  }

  static const _sections = ['【她为你戴的】', '【她留给你的】', '【游戏厅装修】'];

  static CedarArcadeReceipt _cabinet(List<String> lines, String category) {
    if (!lines.first.startsWith('走到兑奖柜台前。')) return _empty;
    final prices = <String, int>{};
    final names = <String, String>{};
    final owned = <String>{};
    final single = const ['wear', 'gift', 'decor'].indexOf(category);
    var section = -1;
    var lastSize = 0;
    var ended = false;
    int? available;
    for (var i = 1; i < lines.length; i++) {
      final line = lines[i];
      if (line.startsWith('【')) {
        final next = _sections.indexWhere((header) => line.startsWith(header));
        if (ended || (single < 0 ? next != section + 1 : section != -1 || next != single) ||
            (section >= 0 && prices.length == lastSize)) {
          return _empty;
        }
        lastSize = prices.length;
        section = next;
        continue;
      }
      if (line.startsWith('🎲 扭蛋机')) {
        if (section != (single < 0 ? 2 : single) || prices.length == lastSize || ended) return _empty;
        ended = true;
        continue;
      }
      if (ended) {
        if (line.startsWith('→ gacha ') || line == '—— 想兑现哪件？') continue;
        final balance = _balance.firstMatch(line);
        if (balance == null || available != null) return _empty;
        available = int.parse(balance[1]!);
        continue;
      }
      final item = _listed.firstMatch(line);
      if (section < 0 || item == null || prices.length >= 128) return _empty;
      // Regular gifts have one description line before the command.
      if (section == 1 && i + 1 < lines.length && !lines[i + 1].startsWith('→')) {
        final caption = lines[++i];
        if (_listed.hasMatch(caption) || caption.startsWith('【')) return _empty;
      }
      if (++i >= lines.length || !lines[i].startsWith('→ ')) return _empty;
      final id = _buy.firstMatch(lines[i].substring(2))?[1];
      if (id == null || prices.containsKey(id)) return _empty;
      names[id] = item[2]!;
      prices[id] = int.parse(item[3]!);
      if (item[1] != null) owned.add(id);
    }
    final complete = single < 0 && ended && available != null && lines.last == '—— 想兑现哪件？';
    return CedarArcadeReceipt._(complete: complete, prices: prices, names: names,
        owned: owned, winnings: available);
  }
}
