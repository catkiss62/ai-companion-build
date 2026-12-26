int? parseSingingTime(String input) {
  final match = RegExp(r'^(\d{1,4})[:：]([0-5]\d)$').firstMatch(input.trim());
  if (match == null) return null;
  return (int.parse(match[1]!) * 60 + int.parse(match[2]!)) * 1000;
}

String formatSingingTime(int ms) =>
    '${ms ~/ 60000}:${(ms ~/ 1000 % 60).toString().padLeft(2, '0')}';

/// A direct, named-song request from the ordinary App chat composer.
class SingingRequest {
  const SingingRequest(
    this.title, {
    required this.aCappella,
    this.artist = '',
    this.sourceLink = '',
    this.forceNew = false,
    this.replayOnly = false,
    this.styleSpecified = false,
    this.segmentMode = 'full',
    this.segmentStartMs = 0,
    this.segmentEndMs = 0,
    this.pitchMode = 'original',
    this.segmentSpecified = false,
    this.pitchSpecified = false,
  });
  final String title, artist, sourceLink;
  final bool aCappella, forceNew, replayOnly, styleSpecified;

  final String segmentMode, pitchMode;
  final int segmentStartMs, segmentEndMs;
  final bool segmentSpecified, pitchSpecified;

  factory SingingRequest.fromMap(Map r) {
    return SingingRequest(
      r['title'],
      artist: r['artist'],
      sourceLink: r['link'],
      aCappella: r['dry'],
      forceNew: r['new'],
      replayOnly: r['replay'],
      styleSpecified: r['styleSpecified'],
      segmentMode: r['segment'],
      segmentStartMs: r['from'],
      segmentEndMs: r['to'],
      pitchMode: r['pitch'],
      segmentSpecified: r['segmentSpecified'],
      pitchSpecified: r['pitchSpecified'],
    );
  }
  Map<String, dynamic> toMap() => {
    'title': title,
    'artist': artist,
    'link': sourceLink,
    'dry': aCappella,
    'new': forceNew,
    'replay': replayOnly,
    'styleSpecified': styleSpecified,
    'segment': segmentMode,
    'from': segmentStartMs,
    'to': segmentEndMs,
    'pitch': pitchMode,
    'segmentSpecified': segmentSpecified,
    'pitchSpecified': pitchSpecified,
  };

  String get panelText {
    final singer = artist.isEmpty ? '' : '${artist}的';
    final target = sourceLink.isNotEmpty
        ? '这条链接里的歌：$sourceLink'
        : '$singer《$title》';
    return [
      '${sourceLink.isNotEmpty && title.isNotEmpty ? '点播《$title》，' : ''}${aCappella ? '清唱' : '唱'}$target',
      if (segmentMode == 'chorus') '只唱副歌',
      if (segmentMode == 'custom')
        '只唱${formatSingingTime(segmentStartMs)}到${formatSingingTime(segmentEndMs)}',
      if (pitchMode == 'octave') '人声升八度',
    ].join('，');
  }

  static const _linkToken =
      r'(?:https?://[A-Za-z0-9./:?&#=_%-]+|BV[0-9A-Za-z]{10}(?:\?p=[\w-]*)?)';
  // Pass the complete list to validation; never accept just the first item.
  static final _panelLink = RegExp(
    r'^(清?唱)(?:这条链接里的歌：|\s*[:：]?\s*)(' +
        _linkToken +
        r'(?:[，,、＋+\s]+(?:' +
        _linkToken +
        r'|[Pp]\s*-?\d+|第\s*\d+\s*[Pp]))*)$',
  );
  static const _range =
      r'(\d{1,4}[:：][0-5]\d)\s*(?:唱到|唱至|到|至|[-–—~～])\s*(\d{1,4}[:：][0-5]\d)';
  static final _rangeReply = RegExp(
    r'^(?:那就|请|改为|改成)?\s*(?:只唱|选|唱)?\s*(?:从)?\s*' +
        _range +
        r'(?:这[一段]*|就好|就行)?[吧。！!]?$',
  );
  static final _fullReply = RegExp(
    r'^(?:(?:那就|还是|就|请|直接|继续|改为|改成|改|唱)\s*)*(?:整首(?:歌|唱)?|全曲|完整(?:版|曲目))(?:吧|好了|就好|就行)?[。！!]?$',
  );
  static ({bool fullSong, int startMs, int endMs})? parseSegmentReply(
    String raw,
  ) {
    final text = raw.trim();
    if (_fullReply.hasMatch(text)) {
      return (fullSong: true, startMs: 0, endMs: 0);
    }
    final match = _rangeReply.firstMatch(text);
    if (match == null) return null;
    final start = parseSingingTime(match[1]!)!,
        end = parseSingingTime(match[2]!)!;
    return end > start ? (fullSong: false, startMs: start, endMs: end) : null;
  }

  // Options must be outside the quoted title. For bare titles require a
  // separator or an explicit modifier such as “的副歌”.
  static const _optionStart = r'(?:[，,、；;\s]+|(?<=[》」”])|(?=的副歌))';
  static final _segmentSuffix = RegExp(
    _optionStart +
        r'(?:的|只唱|只要|唱|只听|要)?\s*(副歌(?:部分|段落|段|版)?|整首(?:歌)?|全曲)(?:就好|就行|即可)?[吧哦呀啦]?$',
  );
  static final _timeSuffix = RegExp(
    _optionStart +
        r'(?:只唱|唱|选)?\s*(?:从)?\s*' +
        _range +
        r'(?:这[一段]*|就好|就行)?[吧哦呀啦]?$',
  );
  static final _pitchSuffix = RegExp(
    _optionStart +
        r'(?:用|以)?\s*(?:人声)?\s*(升高?(?:[一1]个?)?八度|高八度|原调)(?:就好|就行|即可)?[吧哦呀啦]?$',
  );
  static final _prefixChorus = RegExp(r'^副歌(?:部分|段)?[：:\s]*(?=[《「“])');

  static final _command = RegExp(
    r'^(?:(?:小鲸鱼|小豆丁|大肥鱼)[，,：:\s]*)?'
    r'(?:(?:拜托|麻烦|请|可以|能不能|能否|可不可以|想请|我想请|能|那就|那|要不|帮忙|帮我|给我|替我|只|你来|你|让我听你|我想听你|想听你|我想听你来|给我来)[，,\s]*)*'
    r'(重新清唱|重新翻唱|重新唱|重唱|清唱|翻唱|唱|点歌|来一首)\s*'
    r'(?:(一首|一曲|一段|一版|首|一遍|一下|个|下)\s*)?[：:\s]*',
  );
  static final _unquotedQuestion = RegExp(
    r'^(歌(?:的|时|真|好|太|很|不|给|吗|了|单)|错了|完了|得|过|不了|不出来|不了解|不唱|的是|的那|是什么|什么|哪|几首|这首|那首|歌给我|歌吗|首歌|一首歌|一段歌|首什么)|'
    r'怎么唱|有什么区别|的时候|的人是谁|就算了|真好听|太好听|^一首诗|^(?:唐诗|古诗|情诗|藏头诗|打油诗|现代诗|宋词)|^(?:写|作|创作)(?:一首|首)|'
    r'^(?:完(?:了)?|好(?:了)?|了)(?:吗|没(?:有)?|嘛|么)?$|'
    r'(怎么样|好听吗|这首歌的歌词|是什么歌)$',
  );
  // In “唱歌需要联网吗” 歌 is the object of 唱, not the start of a
  // title. An explicit song classifier or 点歌 still permits such titles.
  static final _singingTopic = RegExp(
    r'^歌\s*(?:需|要|用|会|能|可|支持|必须|如何|怎么|多久|多长|耗|功能)',
  );
  static final _progress = RegExp(
    r'^(?:(?:这|那|一)?首)?(?:歌(?:曲)?|一段)?(?:大概|一般|通常|还|大约|现在|已经)*'
    r'(?:到(?:哪(?:里|儿|一步|个阶段)?|什么(?:地方|程度|进度)|几分(?:钟)?|第几句|多少|一半)|'
    r'[得的]?(?:如何|怎样|怎么样|咋样)|(?:好|完|完毕|完了|好了)(?:了|没(?:有)?|没呢)?|'
    r'(?:的)?进度(?:如何|怎么样|怎样|到哪了|到哪|多少)?|'
    r'(?:好|完)(?:了)?(?:再|就)发给我|'
    r'(?:需要|要|得|需|用|要用|花|要花|还要等|耗时|了)?(?:多久|多长时间|几分钟|多少(?:时间|分钟)|多长|几秒|多少秒)'
    r'(?:才?能?(?:唱|做|录)?(?:好|完|完成))?|'
    r'(?:什么时候|几时|啥时候)(?:才能?|能|可以)?(?:唱|录|做)?(?:完|好)?)'
    r'[了吗没么呢呀啊嘛吧啦呀哦？?。！!～~]*$|'
    r'(?:需要|要|得|要花|还要|要等|要用)(?:多久|多少时间|多长时间|几分钟|多少分钟)(?:才?能?(?:唱|做|录)?(?:好|完|完成))?[了吗呢呀啊？?。！!]*$',
  );

  // The QQ status route and App submission must agree before either creates
  // a request. A quoted title such as 《要多久》 is still a real selection.
  static bool isProgressQuestion(String text) {
    if (text.length > 160) return false;
    final command = _command.firstMatch(text);
    return command != null &&
        _progress.hasMatch(text.substring(command.end).replaceAll(RegExp(r'\s'), ''));
  }
  static final _styleSuffix = RegExp(
    r'(?:[，,、；;\s]+|[（(]|(?<=[》」”]))(?:(?:这次|这首|我要|请|我想要|记得|用|就|要|请用)\s*)*'
    r'(清唱(?:版)?|无伴奏(?:版)?|不要伴奏|不用伴奏|不带伴奏|带伴奏(?:版)?|加伴奏)(?:就好|就行|即可|好吗|可以吗)?[吧哦呀啦]?[）)]?$',
  );
  static final _tail = RegExp(
    r'(?:给我听听|给我听|给我|好吗|好不好|可以吗|行吗|听听|一下)?[吧呗嘛吗呀哦啦]?[。！!？?～~]*$',
  );

  // Explicit requests for an existing recording should never create a new song.
  static const _recordedTitle =
      r'(?:你)?(?:(?:刚才|之前|上次|以前|刚刚)?(?:唱过|唱好|唱|录好|录过)的)?'
      r'(?:那首|一首)?(?:([^《「“，,。！？]{1,32}?)的?)?[《「“]([^》」”]{1,72})[》」”]'
      r'(?:的?(清唱|伴奏)版)?';
  // Normalize “把《红豆》的副歌再发我” to the leading-verb form before
  // interpreting trailing options, keeping the quoted title intact.
  static final _quotedReplayTail = RegExp(
    r'^(?:请)?(?:把|将)?(.+?[》」”].*?)(?:再|重新)?(?:发给我|发我|放给我|播给我|放一下|播一下)(?:听听|听|一遍|一次|一下)?[吧呗。！!？?]*$',
  );
  static final _replayLeadingVerb = RegExp(
    r'^(?:请|给我|帮我)?(?:再)?(?:播放|重播|再放|发一下|发给我|发我)(?:一下|一遍)?' +
        _recordedTitle +
        r'[吧呗。！!？?]*$',
  );

  // Without quotation marks, require an explicit reference to a finished
  // performance as well as a replay verb so feedback remains ordinary chat.
  static final _unquotedReplay = RegExp(
    r'^(?:请)?(?:把|将)?(?:你)?(?:之前|刚才|刚刚|上次|以前)?(?:你)?'
    r'(?:唱过|唱好|唱|录好|录过)的(?:那首)?([^《》「」“”，,。！？]{1,72}?)'
    r'(?:再|重新)?(?:发给我|发我|放给我|播给我|放一下|播一下)(?:听听|听|一遍|一次|一下)?[吧呗。！!？?]*$',
  );

  static SingingRequest? parse(
    String raw, {
    String Function(String)? normalizeLink,
  }) {
    var text = raw.trim();
    String linkTitle = '';
    final namedLink = RegExp(
      r'^点播《(.{1,200})》，(?=清?唱这条链接里的歌：)',
    ).firstMatch(text);
    if (namedLink != null) {
      linkTitle = namedLink[1]!.trim();
      text = text.substring(namedLink.end);
    }
    if (text.isEmpty ||
        (normalizeLink == null
            ? (text.length > 160 || text.contains('\n')) &&
                  (text.length > 6060 || !_panelLink.hasMatch(text))
            : text.length > 6060))
      return null;
    text = text.replaceFirst(RegExp(r'[。！!？?～~]+$'), '').trim();
    if (parseSegmentReply(text) != null) return null;
    final trailingReplay = _quotedReplayTail.firstMatch(text);
    if (trailingReplay != null) text = '播放${trailingReplay[1]}';
    var mode = 'full', pitch = 'original', startMs = 0, endMs = 0;
    bool? style;
    var hasSegment = false, hasPitch = false;
    // Consume independent trailing options in either order; an option inside
    // a quoted title ends in its closing quote and therefore cannot match.
    while (true) {
      final segment = _segmentSuffix.firstMatch(text);
      final time = _timeSuffix.firstMatch(text);
      final key = _pitchSuffix.firstMatch(text);
      final dry = _styleSuffix.firstMatch(text);
      final match = segment ?? time ?? key ?? dry;
      if (match == null) break;
      if (segment != null || time != null) {
        if (hasSegment) return null;
        hasSegment = true;
        if (segment != null) {
          mode = segment[1]!.startsWith('副歌') ? 'chorus' : 'full';
        } else {
          mode = 'custom';
          startMs = parseSingingTime(time![1]!)!;
          endMs = parseSingingTime(time[2]!)!;
          if (endMs <= startMs) return null;
        }
      } else if (key != null) {
        if (hasPitch) return null;
        hasPitch = true;
        pitch = key[1] == '原调' ? 'original' : 'octave';
      } else {
        if (style != null) return null;
        style = !{'带伴奏', '带伴奏版', '加伴奏'}.contains(dry![1]);
      }
      text = text.substring(0, match.start).trim();
    }
    // Keep a copied panel message a source-link request when sent from
    // the ordinary composer. The service validates the supported platform.
    final shared = _panelLink.firstMatch(text);
    final linkCommand = normalizeLink == null
        ? null
        : RegExp(r'^(清?唱)这条链接里的歌：(.+)$', dotAll: true).firstMatch(text);
    if (shared != null || linkCommand != null) {
      final command = linkCommand ?? shared!;
      final url = normalizeLink == null
          ? command[2]!
          : normalizeLink(command[2]!);
      return SingingRequest(
        linkTitle,
        aCappella: style ?? command[1] == '清唱',
        sourceLink: url,
        styleSpecified: true,
        segmentMode: mode,
        segmentStartMs: startMs,
        segmentEndMs: endMs,
        pitchMode: pitch,
        segmentSpecified: hasSegment,
        pitchSpecified: hasPitch,
      );
    }
    final replay = _replayLeadingVerb.firstMatch(text);
    if (replay != null) {
      final replayStyle = replay.group(3);
      return SingingRequest(
        replay.group(2)!.trim(),
        aCappella: style ?? replayStyle == '清唱',
        artist: replay.group(1)?.trim() ?? '',
        replayOnly: true,
        styleSpecified: style != null || replayStyle != null,
        segmentMode: mode,
        segmentStartMs: startMs,
        segmentEndMs: endMs,
        pitchMode: pitch,
        segmentSpecified: hasSegment,
        pitchSpecified: hasPitch,
      );
    }
    final plainReplay = _unquotedReplay.firstMatch(text)?.group(1)?.trim();
    if (plainReplay != null && plainReplay.isNotEmpty) {
      return SingingRequest(
        plainReplay,
        aCappella: style ?? false,
        replayOnly: true,
        styleSpecified: style != null,
        segmentMode: mode,
        segmentStartMs: startMs,
        segmentEndMs: endMs,
        pitchMode: pitch,
        segmentSpecified: hasSegment,
        pitchSpecified: hasPitch,
      );
    }
    final command = _command.firstMatch(text);
    if (command == null) return null;
    var title = text.substring(command.end).trim();
    if (title.isEmpty ||
        _progress.hasMatch(title.replaceAll(RegExp(r'\s'), '')) ||
        command[1]!.endsWith('唱') &&
            command[2] == null &&
            _singingTopic.hasMatch(title)) {
      return null;
    }
    final aCappella = style ?? command.group(1)!.endsWith('清唱');
    final prefix = _prefixChorus.firstMatch(title);
    if (prefix != null) {
      if (hasSegment) return null;
      mode = 'chorus';
      hasSegment = true;
      title = title.substring(prefix.end);
    }
    final artist = RegExp(
      r'^([^《「“，,。！!？?]{1,32}?)的?\s*(?=[《「“])',
    ).firstMatch(title);
    if (artist != null && _unquotedQuestion.hasMatch(artist[1]!.trim())) {
      return null;
    }
    if (artist != null) title = title.substring(artist.end);
    if (title.startsWith('《') ||
        title.startsWith('「') ||
        title.startsWith('“')) {
      final close = {'《': '》', '「': '」', '“': '”'}[title[0]]!;
      final end = title.indexOf(close, 1);
      if (end < 0) return null;
      final suffix = title.substring(end + 1).trim();
      if (_tail.matchAsPrefix(suffix) == null) {
        return null;
      }
      title = title.substring(1, end).trim();
    } else {
      title = title.replaceFirst(_tail, '').trim();
      if (const {'副歌', '整首', '全曲'}.contains(title) ||
          RegExp(r'\d[:：]\d').hasMatch(title) ||
          _unquotedQuestion.hasMatch(title) ||
          RegExp(r'[，,。？！!?；;《》]').hasMatch(title)) {
        return null;
      }
    }
    if (title.isEmpty ||
        title.length > 72 ||
        const {
          '诗',
          '词',
          '歌',
          '歌曲',
          '这首歌',
          '那首歌',
          '一首',
          '一下',
          '清唱',
          '伴奏',
          '一段',
          '一首歌给我听',
        }.contains(title)) {
      return null;
    }
    return SingingRequest(
      title,
      aCappella: aCappella,
      artist: artist?.group(1)?.trim() ?? '',
      segmentMode: mode,
      segmentStartMs: startMs,
      segmentEndMs: endMs,
      pitchMode: pitch,
      segmentSpecified: hasSegment,
      pitchSpecified: hasPitch,
      forceNew: command.group(1)!.startsWith('重'),
      styleSpecified: style != null || command.group(1)!.endsWith('清唱'),
    );
  }
}
