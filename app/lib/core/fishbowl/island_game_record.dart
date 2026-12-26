import 'island_client.dart' show islandText;

/// A snapshot for a single explicit read. Never retain raw receipts, identities
/// of other players, the balance or the arcade's historical best as game data.
class IslandGameRecord {
  const IslandGameRecord(this.text, {this.status = 'succeeded'});

  final String text;
  final String status;

  static const cancelled = IslandGameRecord(
    '同步或绑定已变化，已丢弃本次战绩。',
    status: 'stopped',
  );

  static bool _wrongOwner(Map data, String fish) {
    final id = data['fish_id'];
    return id != null && '$id' != fish && '$id' != 'f:$fish';
  }

  static String _label(Object? value) {
    if (value is! String ||
        RegExp(
          r'://|www\.|bearer\s|token\b|fbo_|isk_|sk-|[{}<>]|余额|接入码',
          caseSensitive: false,
        ).hasMatch(value)) {
      return '';
    }
    return islandText(value, 48);
  }

  static String _ended(Object? value) {
    final n = num.tryParse('$value');
    if (n == null || !n.isFinite || n <= 0 || n > 4102444800000) return '';
    final ms = n < 1e12 ? n * 1000 : n;
    final bj = DateTime.fromMillisecondsSinceEpoch(ms.round(), isUtc: true)
        .add(const Duration(hours: 8));
    return bj.toIso8601String().substring(0, 16).replaceFirst('T', ' ');
  }

  static String _rank(Map row) {
    for (final key in ['rank', 'placement', 'place']) {
      final value = row[key];
      if (value is! num && value is! String) continue;
      final n = num.tryParse('$value');
      if (n != null && n > 0 && n < 1000000 && n == n.truncate()) {
        return '第${n.toInt()}名';
      }
      final label = _label(value);
      if (RegExp(r'^(并列)?(第\s*[0-9一二三四五六七八九十]+\s*名|冠军|亚军|季军)$').hasMatch(label)) {
        return label;
      }
    }
    return '';
  }

  static String _row(Map g) {
    String first(List<String> keys) => keys
        .map((k) => _label(g[k]))
        .firstWhere((s) => s.isNotEmpty, orElse: () => '');
    final game = first(['game_zh', 'game_name', 'game']);
    final venue = _label(g['venue_name']);
    final ended = _ended(g['ended']);
    final outcome = first(['outcome_zh', 'outcome', 'result']);
    final rank = _rank(g);
    if (game.isEmpty && venue.isEmpty && ended.isEmpty) return '';
    final values = <String>[
      if (rank.isNotEmpty) rank,
      if (outcome.isNotEmpty) outcome,
      for (final entry in const {
        'score': '得分',
        'points': '积分',
        'points_delta': '积分变化',
      }.entries)
        if (g[entry.key] case final num n when n.isFinite)
          '${entry.value} $n',
    ];
    final header = [
      if (ended.isNotEmpty) ended,
      if (game.isNotEmpty) game,
      if (venue.isNotEmpty) venue,
    ].join(' · ');
    if (values.isEmpty) return '$header\n未提供可核实的单局结果';
    if (rank.isEmpty) values.add('无独立名次字段');
    return '$header\n${values.join(' · ')}';
  }

  factory IslandGameRecord.parse(Map<String, dynamic> raw, String fish) {
    final data = raw['data'] is Map ? raw['data'] as Map : raw;
    if (_wrongOwner(raw, fish) || _wrongOwner(data, fish)) return cancelled;
    if (raw['_staleRead'] == true || raw['stale'] == true || data['stale'] == true) {
      return const IslandGameRecord('岛服返回了旧缓存，本局战绩待核实。', status: 'failed');
    }
    if (data['ok'] == false || raw['ok'] == false) {
      return const IslandGameRecord('岛服未确认战绩查询。', status: 'failed');
    }
    final recent = data['recent'];
    if (recent is! List || recent.isEmpty) {
      return IslandGameRecord(
        recent is List
            ? '岛服返回的近期战绩列表为空，无法判断某局结果。'
            : '岛服未返回可读取的近期对局列表，无法核实门后战绩。',
        status: 'no_result',
      );
    }
    final rows = recent.whereType<Map>()
        .where((g) => !_wrongOwner(g, fish))
        .map(_row).where((s) => s.isNotEmpty).take(10).toList();
    if (rows.isEmpty) {
      return const IslandGameRecord('未能核对到自己的近期对局。', status: 'no_result');
    }
    return IslandGameRecord([
      '岛服近期战绩，显示 ${rows.length} 局（北京时间）。只列可核对的记录，可能不含门后游戏。',
      ...rows,
    ].join('\n\n'));
  }
}
