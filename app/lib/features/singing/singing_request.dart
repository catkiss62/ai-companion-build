/// A direct, named-song request from the ordinary App chat composer.
class SingingRequest {
  const SingingRequest(this.title, {required this.aCappella});
  final String title;
  final bool aCappella;

  static final _command = RegExp(
    r'^(?:(?:小鲸鱼|小豆丁|大肥鱼)[，,：:\s]*)?'
    r'(?:(?:拜托|麻烦|请|可以|能不能|能否|可不可以|想请|我想请|能|那就|那|要不|帮忙|帮我|给我|替我|你来|你|让我听你|我想听你|想听你|我想听你来|给我来)[，,\s]*)*'
    r'(清唱|翻唱|唱|点歌|来一首)\s*'
    r'(?:(一首|一曲|一段|一版|首|一遍|一下|个|下)\s*)?[：:\s]*',
  );
  static final _unquotedQuestion = RegExp(
    r'^(歌(?:的|时|真|好|太|很|不|给|吗|了)|错了|完了|得|过|不了|不出来|不了解|不唱|的是|的那|是什么|什么|哪|几首|这首|那首|歌给我|歌吗|首歌|一首歌|一段歌|首什么)|'
    r'怎么唱|有什么区别|的时候|的人是谁|就算了|真好听|太好听|^一首诗|^(?:唐诗|古诗|情诗|藏头诗|打油诗|现代诗|宋词)|^(?:写|作|创作)(?:一首|首)|'
    r'(怎么样|好听吗|这首歌的歌词|是什么歌)$',
  );
  // In “唱歌需要联网吗” 歌 is the object of 唱, not the start of a
  // title. An explicit song classifier or 点歌 still permits such titles.
  static final _singingTopic = RegExp(
    r'^歌\s*(?:需|要|用|会|能|可|支持|必须|如何|怎么|多久|多长|耗|功能)',
  );
  static final _styleSuffix = RegExp(
    r'(?:[，,、；;\s]+|[（(]|(?<=[》」”]))(?:(?:这次|这首|我要|请|我想要|记得|用|就|要|请用)\s*)*'
    r'(清唱(?:版)?|无伴奏(?:版)?|不要伴奏|不用伴奏|不带伴奏|带伴奏(?:版)?|加伴奏)(?:就好|就行|即可|好吗|可以吗)?[吧哦呀啦]?[）)]?$',
  );
  static final _tail = RegExp(
    r'(?:给我听听|给我听|给我|好吗|好不好|可以吗|行吗|听听|一下)?[吧呗嘛吗呀哦啦]?[。！!？?～~]*$',
  );

  static SingingRequest? parse(String raw) {
    final text = raw.trim();
    if (text.isEmpty || text.length > 160 || text.contains('\n')) return null;
    final command = _command.firstMatch(text);
    if (command == null) return null;
    var title = text.substring(command.end).trim();
    if (title.isEmpty ||
        command[1]!.endsWith('唱') &&
            command[2] == null &&
            _singingTopic.hasMatch(title)) {
      return null;
    }
    var aCappella = command.group(1) == '清唱';
    title = title.replaceFirst(RegExp(r'[。！!？?～~]+$'), '').trim();
    final style = _styleSuffix.firstMatch(title);
    if (style != null) {
      aCappella = !{'带伴奏', '带伴奏版', '加伴奏'}.contains(style.group(1));
      title = title.substring(0, style.start).trim();
    }
    final artist = RegExp(
      r'^([^《「“，,。！!？?]{1,32})的(?=[《「“])',
    ).firstMatch(title);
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
      if (artist != null && title.isNotEmpty) {
        title = '${artist.group(1)}的$title';
      }
    } else {
      title = title.replaceFirst(_tail, '').trim();
      if (_unquotedQuestion.hasMatch(title) ||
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
    return SingingRequest(title, aCappella: aCappella);
  }
}
