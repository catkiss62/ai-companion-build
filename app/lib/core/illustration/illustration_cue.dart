/// Optional machine-only cue on the existing reply. The actual drawing plan
/// is requested from the first channel only after this reply has committed.
abstract final class IllustrationCue {
  static const _tag = 'illustrate';
  static final _complete = RegExp(
    r'<\s*illustrate\s*>([\s\S]*?)<\s*/\s*illustrate\s*>',
    caseSensitive: false,
  );
  static final _open = RegExp(r'<\s*illustrate\b', caseSensitive: false);
  static final _close = RegExp(r'<\s*/\s*illustrate\s*>', caseSensitive: false);

  static String? read(String raw) {
    final cue = _complete.firstMatch(raw)?.group(1)?.trim();
    if (cue == null || cue.isEmpty || cue.length > 240) return null;
    return cue;
  }

  static String visible(String raw) {
    var value = raw.replaceAll(_complete, '').replaceAll(_close, '');
    final opening = _open.firstMatch(value);
    if (opening != null) value = value.substring(0, opening.start);
    final tail = value.lastIndexOf('<');
    if (tail >= 0) {
      final token = value
          .substring(tail)
          .replaceAll(RegExp(r'\s+'), '')
          .toLowerCase();
      if ('<$_tag>'.startsWith(token) || '</$_tag>'.startsWith(token)) {
        value = value.substring(0, tail);
      }
    }
    return value;
  }

  static bool vetoed(String text) =>
      RegExp(r'别画|不用画|不要画|先不画|不生图|暂停生图|取消生图|今天不画').hasMatch(text);

  static bool requestsStyledArtwork(String text) {
    final value = text.trim();
    return value.length <= 180 &&
        !vetoed(value) &&
        !RegExp(r'相册|图库|现成|原图|截图|提示词|我自己画|我来画|别来|不用来|不要来').hasMatch(value) &&
        RegExp(
          r'(?:^|[。！？!?；;])\s*(?:(?:那就|那|再|你|请|帮我|给我|麻烦|能不能|可以|试试|试着)\s*)*'
          r'(?:来|整|做|生成|画)(?:一)?(?:张|幅|个)[^\n。！？!?；;]{0,36}'
          r'(?:画风|q\s*版|chibi)[^\n。！？!?；;]{0,48}(?:图|插画|自拍|(?=[。！？!?；;]|$))',
          caseSensitive: false,
        ).hasMatch(value);
  }

  static bool requestsNewSelfie(String text) {
    final value = text.trim();
    return value.length <= 180 &&
        !vetoed(value) &&
        RegExp(
          r'(?:^|[。！？!?；;])\s*(?:(?:那就|那|再|你|请|帮我|给我|麻烦|能不能|可以|试试|试着)\s*)*'
          r'(?:来|画|生成)(?:一)?(?:张|个)\s*(?:你(?:自己)?的\s*)?自拍'
          r'(?!教程|技巧|方法|指南|设置|提示词)',
        ).hasMatch(value);
  }

  // A quoted or hypothetical request is not an instruction to start a paid
  // job. A new imperative after a recollection is still a fresh request.
  static final _noDrawing = RegExp(
    r'(?:别|不用|不要|不需要|先不|暂停|停止|不想|不必)(?:再|给我|帮我|你|现在|继续|真的|实际|去)*'
    r'(?:画|绘制|绘图|生图|生成|出图|动笔)|'
    r'(?:^|[，,。！？!?；;\s])(?:先|就)?(?:算了|取消|撤销)(?:吧|了|掉)?(?:[，,。！？!?；;\s]|$)|'
    r'(?:取消|撤销|停下).{0,8}(?:画|绘制|生成|生图|插图|出图)|(?:画图|生图|生成|插画).{0,8}(?:取消|算了)',
  );
  static final _discussion = RegExp(
    r'如果|假如|假设|要是|比如|举例|怎么画|如何画|怎样画|怎么构图|如何构图|画法|'
    r'(?:讨论|聊聊|随口问|只想问|教我).{0,16}(?:画|构图|生图|生成)|'
    r'(?:上次|以前|之前|先前|刚才|昨天|你说过|你说要|群友说|他说|她说)[^，,。！？!?；;]{0,16}?(?:画|生图|生成|出图)|'
    r'画给我的|画过的|画好的|画完的|画的那|画一张.{0,16}(?:这个说法|这句话)',
  );
  static final _freshRequest = RegExp(
    r'(?:^|[，,。！？!?；;\n])\s*(?:那就|还是|麻烦|你|请|帮我|给我|再|重新|现在|试试|能不能|可以)*'
    r'(?:生图|画(?:给我|一下|一?[幅张个])|生成一?[幅张个]|来一?[张个]|整一?张)',
  );

  static bool allowsChatDrawing(String text) {
    if (vetoed(text) || _noDrawing.hasMatch(text)) return false;
    if (!RegExp(r'画|图|生成|自拍|绘制|动笔').hasMatch(text)) return true;
    final last = _discussion.allMatches(text).lastOrNull;
    return last == null ||
        _freshRequest.allMatches(text).any((m) => m.start >= last.end);
  }

  static bool explicitRequest(String text) {
    final value = text.trim();
    if (!allowsChatDrawing(value) ||
        value.isEmpty ||
        value.length > 800 ||
        RegExp(r'怎么生图|生图设置|生图功能|提示词|测试接口|我自己画|我来画').hasMatch(value)) {
      return false;
    }
    final lastClause = value.split(RegExp(r'[，,。；;！？!?]')).where((s) => s.trim().isNotEmpty).lastOrNull ?? value;
    if (RegExp(r'上次|之前|先前|刚才|那时候|你说过|你说要').hasMatch(value) &&
        RegExp(r'哪[里儿]|在哪|存哪|放哪|找得到|还在|还记得|画过|画好了|画完了').hasMatch(lastClause) &&
        !RegExp(r'(?:再|重新|现在).{0,4}(?:画|生成)').hasMatch(lastClause)) return false;
    return requestsStyledArtwork(value) ||
        requestsNewSelfie(value) ||
        RegExp(
          r'^生图[。！!]?$|画一张|画个|画幅|画一幅|画给我|给我画|生成一张.{0,16}(图|照片|插画)|^生图[：:\s]|来张.{0,8}自拍|画张|画一下',
        ).hasMatch(value);
  }

  static String instruction({required bool requested}) => requested
      ? '用户本轮可能在请求原创插画。确认是现在实际画图时，可在正常正文末尾加 '
            '<illustrate>一句中文创作意图</illustrate>。正文可以说接下来要画，图片完成前不要说已发图。'
      : '只有你此刻确实想用一张原创插画表达具体内容时，才在正常正文末尾加 '
            '<illustrate>一句中文创作意图</illustrate>。普通聊天省略，图片完成前不要说已发图。';
}
