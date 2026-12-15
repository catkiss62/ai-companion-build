/// The writer chooses complete messages in one generation. Ordinary sentence
/// punctuation and paragraph breaks never become message boundaries.
abstract final class QqReplyParts {
  static const separator = '<qq_next_message/>';
  static const prompt = '【QQ消息节奏】一次回复由你自主决定发1、2或3条完整短消息。'
    '一条就能表达时只发一条，不凑数量，不把一句话硬切成几份。'
    '需要继续补一句、接一个反应或自然分开发时，在两条完整消息之间单独一行写<qq_next_message/>。'
    '收到的[QQ表情]是阅读标记。不要写[旺柴]这类方括号表情，发言请用自然文字、emoji或已选择的表情包。'
    '普通换行只是同一条消息中的段落；每条保持简短，最多1800字。不要解释分条标记。'
    '这一整组只生成一次，宿主会在后续消息之间随机等待1–2秒。'
    '表情包选择仍放在整个回复最后，图文时与最后一条合并；只发表情包或WAIT时不要加分条标记。';

  // Only for fallback when a marker would otherwise leave an empty reply.
  // Matching bare two-Han-character markers does not depend on this map.
  static const _namedFaces = {
    '旺柴':'🐶', '旺财':'🐶', '发怒':'😠', '敲打':'🔨', '狗头':'🐶', '捂脸':'🤦', '捂脸哭':'😂', '笑哭':'😂', '破涕为笑':'😂',
    '呲牙':'😁', '龇牙':'😁', '偷笑':'🤭', '憨笑':'😄', '微笑':'🙂', '坏笑':'😏',
    '斜眼笑':'😏', '调皮':'😜', '白眼':'🙄', '翻白眼':'🙄', '吃瓜':'🍉', '裂开':'🫠',
    '流泪':'😢', '大哭':'😭', '可怜':'🥺', '愤怒':'😠', '发呆':'😶', '尴尬':'😅',
    '害羞':'☺️', '得意':'😎', '擦汗':'😅', '叹气':'😮‍💨', '抱拳':'🙏', '比心':'🫶',
  };
  static const _textLabels = {'公告','备注','链接','图片','引用','提示','注意'};
  static final _faceProjection = RegExp(
    r'https?://[^\s<>]+|`[^`\r\n]*`|(?<!\\)\[(?:QQ表情(?:\s*[:：]\s*([^\[\]\r\n]{0,80}|\[[^\[\]\r\n]{1,78}\]))?'
    r'|QQ原生表情[，,]\s*未提供含义|(\p{Unified_Ideograph}{2}))\](?!\()',
    unicode: true,
  );

  static String cleanFaces(String text, {bool keepReaction = true}) {
    String? reaction;
    final words = text.replaceAllMapped(_faceProjection, (match) {
      final token = match[0]!;
      if (!token.startsWith('[')) return token;
      final label = match[2] ?? match[1]?.replaceAll(RegExp(r'[\[\]]'), '');
      final emoji = _namedFaces[label?.trim()];
      if (_textLabels.contains(match[2])) return token;
      reaction ??= emoji;
      return '';
    }).trim();
    return keepReaction && words.isEmpty ? reaction ?? '' : words;
  }

  static List<String> parse(String visible) {
    final segments = visible.split(RegExp(r'<qq_next_message\s*/>'));
    final parts = segments.map((s) => cleanFaces(s, keepReaction: false))
      .where((s) => s.isNotEmpty).toList();
    // Never send an extra reaction for a marker-only part of a longer reply.
    if (parts.isEmpty && segments.any((s) => s.trim().isNotEmpty)) {
      final reaction = cleanFaces(segments.join());
      return [reaction.isEmpty ? '🙂' : reaction];
    }
    // Preserve content if the writer exceeds its three-message contract.
    return parts.length <= 3 ? parts : [parts[0], parts[1], parts.skip(2).join('\n')];
  }
}
