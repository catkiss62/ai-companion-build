import 'video_notes.dart';

/// Thread the same share's observations through the existing minute, merge
/// and final requests. No model-produced state is needed outside the ordinary
/// checkpoint. A resume sees exactly the same history as a continuous read.
abstract final class VideoStory {
  static const minute = '只记录本时段。先用一句简短的话点明谁对谁做了什么、局面发生了什么变化，'
      '或这一段最重要的画面、原话或知识点。再按分镜页顺序记可核对的细节，用图格时码定位。'
      '留意一闪而过的消息框、屏幕字、表情、无声反应、镜头切换和画音反差。'
      '保留能改变理解的原句、否定、数字和说话双方，尤其是重复出现却换了说话者或语境的内容。'
      '优先保留附言指定的线索和密集字幕关键原句，短引语用「」括起，音乐和音效有依据时单独标记。'
      '前情中省略号两侧并不连续。前情只供认人和发现呼应，不算本段证据，不复述前情。不把用户附言中的身份或猜测写成亲眼所见。'
      '区分画面字、字幕、音轨转写、歌词和推测。区间内的转写不能硬贴到某一帧或某个说话人。'
      '只写实际可辨内容，缺帧不补动作，无图只记文字，静态背景不反复描写。';

  static const merge = '把本组分段笔记压缩为供全片串联的资料。保留首尾时码、人物和说话对象、'
      '事态变化的原因与结果、改变理解的画面字与原句、反应镜头和未解线索。'
      '同一句话在不同时间或角色口中出现要分别留存，不能当重复背景删掉。'
      '区分画面、字幕、转写、附言与推测；矛盾处保留两边依据，缺失处不编造。'
      '无剧情时按素材保留各独立笑点、步骤、结论或例外。删去重复描述，结果应明显短于原文。';

  static const whole = '写一份供以后聊天和查阅的整片阅读笔记，独立成文，不模拟发给用户的回复。'
      '先抓住全片最值得理解的地方，照顾用户附言。按实际内容取舍，不套固定模板。'
      '有故事时交代起点、关键变化和结局。跨时段对照画面、屏幕字、对白、动作及音乐，'
      '找出谁对谁说了什么，谁的处境或立场变了，前后的相同细节在新语境下有何不同。'
      '保留能说明转折、反讽、包袱或感情变化的少量原句、画面和可证实的时间，'
      '把线索连起来讲清为何好笑或动人。不要只挑开头两个细节，也不要逐分钟报流水账。'
      '无厘头剪辑可有多个独立笑点，教程和科普重在步骤、因果与例外，不强行串成剧情。'
      '区别视频内的虚构或戏仿与现实。画外音、歌词、画面字不能随意当角色台词。'
      '推测说清依据，附言注明来自用户；若画音有冲突、缺少证据或看不清，保留不确定性。'
      '省略号隔开的摘录不连续，不能拼成引语。只在影响理解时简述资料限制。';

  // Leading observations are the minute's main change. Keep every minute
  // represented, including the setup, plus more space for the preceding cut.
  static String history(List<String> minutes) {
    if (minutes.isEmpty) return '';
    const budget = 2400;
    final near = minutes.last.length.clamp(0, 720).toInt();
    final older = minutes.length - 1;
    final share = older == 0 ? 0 : (budget - near) ~/ older;
    return [
      for (var i = 0; i < older; i++) _ends(minutes[i], share),
      _ends(minutes.last, near),
    ].join('\n');
  }

  /// A second, independent source for the final read. In a short clip this
  /// often includes the complete dialogue. Preserve all minutes on long clips
  /// instead of spending the entire budget on the first scenes.
  static String material(List<String> minutes, List<String> evidence, String notes) {
    final spoken = <int, String>{};
    for (var i = 0; i < minutes.length && i < evidence.length; i++) {
      final text = evidence[i].split('\n画面采样（毫秒）').first;
      final first = text.indexOf(RegExp(r'\[\d{1,3}:[0-5]\d'));
      if (first >= 0) spoken[i] = text.substring(first).trim();
    }
    final excerpts = <String>[];
    var remaining = 6000;
    var count = spoken.length;
    // Give short turns their actual size and redistribute the difference.
    final lengths = spoken.values.map((line) => line.length).toList()..sort();
    for (final n in lengths) {
      if (n > remaining ~/ count) break;
      remaining -= n;
      count--;
    }
    for (final entry in spoken.entries) {
      final text = entry.value;
      final excerpt = count == 0 ? text : _ends(text, remaining ~/ count);
      excerpts.add('第${entry.key + 1}分钟 $excerpt');
    }
    final merged = minutes.length > 1 && minutes.join('\n').length > VideoNotes.mergeLimit;
    final echoes = merged ? _quotedPairs(minutes) : const <String>[];
    return [
      '分段阅读材料（按时间排列）\n$notes',
      if (merged) '压缩前各段摘录（同一来源，勿重复计数）\n${history(minutes)}',
      if (echoes.isNotEmpty)
        '不同段落出现的相同引语（供核对，重复不等于伏笔或同一人发言）\n${echoes.join('\n')}',
      if (excerpts.isNotEmpty)
        '字幕及音轨原文对照（可能节选，时间精度依标注，不能据此确认发言人）\n${excerpts.join('\n')}',
    ].join('\n\n');
  }

  // Keep a few literal callbacks even when both occurrences fell in the
  // middle of long minutes. Never assemble quotations from partial matches.
  static List<String> _quotedPairs(List<String> minutes) {
    final quoted = RegExp(r'「([^「」\n]{6,64})」|“([^“”\n]{6,64})”');
    final seen = <String, Map<int, String>>{};
    for (var i = 0; i < minutes.length; i++) {
      final text = minutes[i];
      for (final match in quoted.allMatches(text)) {
        final line = (match[1] ?? match[2]!).trim();
        if (line.length < 6) continue;
        final hits = seen.putIfAbsent(line, () => {});
        if (hits.containsKey(i) || hits.length >= 4) continue;
        // Preserve the nearby actor / screen text label when present.
        var start = match.start > 40 ? match.start - 40 : 0;
        if (start > 0 && (text.codeUnitAt(start) & 0xfc00) == 0xdc00) start++;
        final context = text.substring(start, match.end);
        hits[i] = '第${i + 1}分钟 ${start > 0 ? "…" : ""}$context';
      }
    }
    final pairs = seen.values.where((hits) => hits.length == 2 || hits.length == 3).toList()
      ..sort((a, b) => (b.keys.last - b.keys.first).compareTo(a.keys.last - a.keys.first));
    return [for (final hits in pairs.take(3)) hits.values.join('\n')];
  }

  static String _ends(String value, int budget) {
    if (value.length <= budget) return value;
    if (budget < 6) return '';
    final chars = value.runes.toList();
    if (chars.length <= budget) return value;
    final head = (budget - 3) * 2 ~/ 3;
    final tail = budget - 3 - head;
    return '${String.fromCharCodes(chars.take(head))} … '
        '${String.fromCharCodes(chars.skip(chars.length - tail))}';
  }
}
