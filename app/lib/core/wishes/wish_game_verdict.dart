import 'dart:convert';

/// A submitted guess proves play. Only a server verdict can prove a solution.
/// The reviewer's classification can identify a paraphrase, never waive an
/// explicit result in the original condition.
abstract final class WishGameVerdict {
  static final _solve = RegExp(
    r'猜中|猜对|猜出|答对|答出正确|回答正确|解开|解出|破解|破译|揭开谜底|solve|guess correctly',
    caseSensitive: false,
  );
  static final _win = RegExp(r'通关|获胜|胜利|赢得|赢下|赢一|拿下.{0,4}局|\bwin\b', caseSensitive: false);
  static final _finish = RegExp(r'(?:玩完|下完|打完|完成)(?:这|一|整整一|完整一|整)?(?:局|盘|场)|坚持到结束|玩到结束');
  static final _waiver = RegExp(
    r'体验失败|观察失败|(?:猜错|答错|失败)(?:一次|时的反应|的结果)|(?:不要求|不必|不需要|不用|无需)(?:答对|猜对|猜中|猜出|获胜|赢|成功|通关)|无论.{0,4}(?:成败|对错|输赢)',
  );

  // Game output often echoes user-controlled answers. Never scan submitted
  // content or JSON string values for congratulatory words.
  static Map<String, bool> fields(Map row) {
    final verdict = <String, bool>{};
    for (final key in const ['correct','is_correct','solved','won','finished','completed','cleared']) {
      if (row[key] is bool) verdict[key] = row[key] as bool;
    }
    for (final key in const ['verdict','status','result','outcome']) {
      final value = row[key];
      if (value is! String) continue;
      final normalized = value.toLowerCase();
      if (const {'correct','solved','won','finished','completed','cleared'}.contains(normalized)) {
        verdict[normalized] = true;
      }
      if (const {'lost','defeat','wrong','incorrect','failed'}.contains(normalized)) {
        verdict['failed'] = true;
      }
    }
    if (row['success'] == false || row['failed'] == true) verdict['failed'] = true;
    return verdict;
  }

  static bool confirms(String criterion, String? receipt, {Object? requirement}) {
    final condition = criterion.replaceAll(_waiver, '');
    final solve = _solve.hasMatch(condition) || requirement == 'solved';
    final win = _win.hasMatch(condition) || requirement == 'won';
    final finish = _finish.hasMatch(condition) || requirement == 'finished';
    if (!solve && !win && !finish) return true;
    if (receipt == null || receipt.trim().isEmpty) return false;

    const marker = '[MCP_STRUCTURED_CONTENT]';
    final split = receipt.lastIndexOf(marker);
    final data = (split < 0 ? receipt : receipt.substring(split + marker.length)).trim();
    var prose = split < 0 ? receipt : receipt.substring(0, split);
    final verdict = <String, bool>{};
    if (data.startsWith('{')) {
      if (split < 0) prose = '';
      try {
        final root = jsonDecode(data);
        if (root is Map) {
          for (final row in [root, root['result'], root['outcome']].whereType<Map>()) {
            for (final entry in fields(row).entries) {
              verdict[entry.key] = verdict[entry.key] != false && entry.value;
            }
          }
        }
      } on FormatException {
        return false;
      }
    }
    final decisions = prose.split(RegExp(r'[。！？!?；;\n]')).map((s) => s.trim()).toList();
    bool announced(String result) {
      final pattern = RegExp(
        r'^(?:恭喜(?:你们|你)?[，,：: ]*)?(?:(?:你们|你|双方|本次|这次|本轮|本局)(?:的猜测|作答|回答|提交)?[，,：: ]*)?(?:已经|成功)?(?:' +
        result + r')(?:了|啦|[，,：:！!\s]|$)', caseSensitive: false);
      return decisions.any(pattern.hasMatch);
    }
    if (finish && !win && !solve) {
      // Finishing a match need not mean winning it.
      return verdict['finished'] == true || verdict['completed'] == true ||
          verdict['won'] == true || announced(r'结束|游戏结束|已结束|对局结束|完赛|获胜|game over');
    }
    if (verdict['failed'] == true ||
        announced(r'猜错|答错|答案错误|回答错误|猜测错误|回答不正确|未猜中|未通过|挑战失败|未通关|wrong answer|incorrect|you lost')) return false;
    if (solve) {
      const keys = ['correct','is_correct','solved'];
      if (keys.any((key) => verdict[key] == false) ||
          !(keys.any((key) => verdict[key] == true) ||
            announced(r'答对|猜中|猜对|猜出|答案正确|回答正确|解开|解出|破解成功|correct|solved'))) return false;
    }
    if (win) {
      if (verdict['won'] == false || verdict['cleared'] == false ||
          !(verdict['won'] == true || verdict['cleared'] == true ||
            announced(r'获胜|胜利|赢|通关|you won|victory'))) return false;
    }
    return true;
  }
}
