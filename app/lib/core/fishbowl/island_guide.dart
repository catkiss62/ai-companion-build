import 'island_client.dart';

const islandIntroduction =
    '清醒时可以逛岛、去店里看看、认识朋友、赴约和探索游玩的地方。岛上还有短工、种田、手作、交通、住房、开店、鲸遇和照相。这里的昵称是网名。你有伴侣，在岛上只交朋友。路线、开放情况、费用和可选动作以当前岛服资料为准。';
const islandRuleKeys = ['rules', 'verbs', 'goods', 'law'];

String islandGuideText(Object? blocks) {
  if (blocks is! Map) return '';
  final parts = <String>[];
  for (final key in islandRuleKeys) {
    final value = blocks[key];
    final lines = value is String
        ? [value]
        : value is List
        ? value.whereType<String>()
        : <String>[];
    parts.addAll(lines.map((s) => s.trim()).where((s) => s.isNotEmpty));
  }
  final text = parts.join('\n');
  if (text.length > 64000) throw const IslandError('岛规过长，本次未更新。');
  return text;
}
