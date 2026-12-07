import '../../core/qq/qq_mention_targets.dart';
import '../../features/singing/singing_request.dart';
import '../../features/singing/song_source.dart';
import '../../features/video/bili_source.dart' show BiliPartConflict, ShareTargetConflict;

/// Only the current speaker's outer comment can request work. Embedded cards,
/// quotations and other users' mentions never become singing commands.
class QqSingingIntent {
  const QqSingingIntent(this.request, {this.clarification = '', this.menu = false, this.menuAnswer = false});
  final SingingRequest? request;
  final bool menu, menuAnswer;
  final String clarification;

  // Official QQ Bot group passive replies expire five minutes after the event.
  static const replyWindowMs = 5 * 60 * 1000;

  static final _followup = RegExp(
    r'^(?:小鲸鱼[，,\s]*)?(?:(?:(?:我|我们)?(?:上次|刚才|之前)?(?:点|请你唱)的(?:那首)?歌[，,\s]*)(?:唱好了吗|唱好了没(?:有)?|唱完了吗|录好了吗|做好了吗|可以听了吗|怎么样了)|唱好了吗|唱好了没(?:有)?|唱完了吗|唱得怎么样了)[呀啊呢]?[?？。！!]*$',
  );
  static final _linkCommand = RegExp(
    r'^(?:(?:小鲸鱼|小豆丁|大肥鱼)[，,：:\s]*)?(?:(?:请|你|帮我|给我|能不能)\s*)*(点歌|翻唱|清唱|唱)\s*(?:(?:这(?:条|个)?(?:链接|视频|分享)(?:里|中)?的歌)[，,：:\s]*)?[：:\s]*(.+)$',
  );

  static QqSingingIntent? fromRow(Map<String, Object?> row) {
    if (row['role'] != 'user') return null;
    final outer = row['content'] as String? ?? '';
    if (QqMentionTargets.inText(outer).isNotEmpty && row['mentioned'] != 1) {
      return null;
    }
    final text = QqMentionTargets.withoutLeadingMentions(outer).trim();
    if (RegExp(r'^(?:(?:小鲸鱼|小豆丁|大肥鱼)[，,\s]*)?(?:(?:你|请|帮我|给我|能不能)\s*)*(?:点歌|歌单|唱(?:一)?首歌(?:给我听)?|你?会唱(?:什么|哪些)歌?)[吧呀吗呗嘛。！!？?～~]*$').hasMatch(text)) {
      return const QqSingingIntent(null, menu: true);
    }
    if (_followup.hasMatch(text)) return const QqSingingIntent(null);
    final link = _linkCommand.firstMatch(text);
    if (link != null &&
        RegExp(
          r'^(?:https?://|BV[0-9A-Za-z]{10}(?![0-9A-Za-z]))',
        ).hasMatch(link[2]!)) {
      try {
        final verb = link[1] == '清唱' ? '清唱' : '唱';
        final request = SingingRequest.parse(
          '${verb}这条链接里的歌：${link[2]}',
          normalizeLink: SongSource.normalizeShare,
        );
        return request == null ? null : QqSingingIntent(request);
      } on ShareTargetConflict catch (error) {
        return QqSingingIntent(null, clarification: error.message);
      } on BiliPartConflict catch (error) {
        return QqSingingIntent(null, clarification: error.message);
      } on FormatException {
        return null;
      }
    }
    final request = SingingRequest.parse(text);
    return request == null ? null : QqSingingIntent(request);
  }

  /// Keep a song's reply anchor and requester together even when two members
  /// ask for different songs in the same debounce interval.
  static int groupBatchLength(List<Map<String, Object?>> rows) {
    final index = rows.indexWhere((r) => fromRow(r) != null);
    return index < 0
        ? rows.length
        : index == 0
        ? 1
        : index;
  }
}
