import '../agent/read_instruction.dart';
import '../database/qq_context_evidence.dart';
import 'original_policy.dart';

enum SpokenScopeKind { ordinary, dated, externalArchive, invalidDate, declined }

/// A null calendar window can mean several different things. Only an ordinary
/// question without a time constraint may search all eligible App history.
class SpokenScope {
  const SpokenScope._(this.kind, [this.window]);
  final SpokenScopeKind kind;
  final SpokenWindow? window;
  bool get admit => kind == SpokenScopeKind.ordinary || kind == SpokenScopeKind.dated;

  static final _channel = RegExp(
    r'QQ群|QQ私聊|QQ聊天|QQ(?!音乐|邮箱|浏览器|飞车|空间|输入法)|群聊|群里|群内|私聊|模型对谈|沉浸房间|角色扮演|作品内|鱼缸岛|鲸鱼岛|岛上|游戏厅',
    caseSensitive: false,
  );
  static final _app = RegExp(r'App(?!le)|普通聊天|主聊天|应用内', caseSensitive: false);
  static final _comparison = RegExp(r'对比|比较|分别|两边|各自|差别|区别|一样|不同');
  static final _lookUp = RegExp(r'查|搜|翻|调取|记录|原话|聊过|说[过了的]|提[到过]|发[过了的]|谈过|聊了');
  static final _history = RegExp(
    r'原话|聊天记录|(?:聊|说|谈|提)(?:了|过|的|到|什么|啥)|(?:查|翻|搜|找).{0,10}(?:聊天|记录|发言)');
  static final _unparsedDate = RegExp(
    r'\d{4}[-/]\d{1,2}[-/]\d{1,2}|\d{1,2}月\d{1,2}(?:日|号)?|明天|后天|下(?:周|星期)[一二三四五六日天]');

  // “在 App 里说过游戏厅吗” is a request for the conversation, whereas
  // “查一下游戏厅的记录” and comparisons need their original sources.
  static bool appActivityTopic(String raw) {
    final place = SpokenWindow.appPlace.firstMatch(raw);
    if (place == null || _comparison.hasMatch(raw)) return false;
    const activities = {'鱼缸岛', '鲸鱼岛', '岛上', '游戏厅'};
    final channels = _channel.allMatches(raw).toList();
    if (channels.isEmpty || !channels.every((m) => activities.contains(m[0]))) {
      return false;
    }
    final speech = RegExp(r'(?:说|谈|聊|提)(?:起|到|及|了|过|的)|原话');
    final after = raw.substring(place.end);
    if (!speech.hasMatch(after)) return false;
    // An explicit activity as the *location* of the speech, or an explicit
    // request for its records, must never become an App text search.
    if (RegExp(r'(?:去|在|从|查|翻|搜)(?:一下)?(?:鱼缸岛|鲸鱼岛|岛上|游戏厅)|'
        r'(?:鱼缸岛|鲸鱼岛|岛上|游戏厅)(?:里|内|中|的?记录|的?档案)')
        .hasMatch(after)) return false;
    return true;
  }

  static SpokenScope resolve(String raw, DateTime now, {bool qqLookup=false}) {
    // Apply the owner's refusal before resolving any date. An empty window
    // alone would mean an unrestricted query to some callers.
    if (ReadInstruction(raw).noChatHistory) return const SpokenScope._(SpokenScopeKind.declined);
    final q = raw.trim();
    final outside = qqLookup || QqContextEvidence.archiveRequest(q) ||
        SpokenWindow.outside(q) ||
        (_channel.hasMatch(q) && _lookUp.hasMatch(q) && !appActivityTopic(q));
    final comparison = outside && _app.hasMatch(q) && _comparison.hasMatch(q);
    if (outside && !comparison) {
      return const SpokenScope._(SpokenScopeKind.externalArchive);
    }
    // Cross-source comparisons use the normal, separately labelled App
    // section. Remove source names only for parsing the calendar constraint.
    final local = comparison ? q.replaceAll(_channel,' ').replaceAll(_app,' ') : q;
    final window = SpokenWindow.parse(local, now);
    if (window != null) return SpokenScope._(SpokenScopeKind.dated, window);
    if ((SpokenWindow.hasDate(local) || _unparsedDate.hasMatch(local)) &&
        _history.hasMatch(local)) {
      return const SpokenScope._(SpokenScopeKind.invalidDate);
    }
    return const SpokenScope._(SpokenScopeKind.ordinary);
  }
}
