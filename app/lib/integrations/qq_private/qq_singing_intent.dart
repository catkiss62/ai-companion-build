import '../../core/qq/qq_mention_targets.dart';
import '../../features/singing/singing_request.dart';
import '../../features/singing/song_source.dart';
import '../../features/video/bili_source.dart' show BiliPartConflict, ShareTargetConflict;

/// Only the current speaker's outer comment can request work. Embedded cards,
/// quotations and other users' mentions never become singing commands.
class QqSingingIntent {
  const QqSingingIntent(this.request, {this.clarification = '', this.menu = false,
    this.menuAnswer = false, this.cancel = false, this.localCancel = false, this.replace = false,
    this.originalPitch = false, this.resend = false, this.status = false,
    this.jobId = '', this.attempt = '', this.alias = false});
  final bool cancel, localCancel, replace, originalPitch, resend, status, alias;
  final String jobId, attempt;
  bool get changesOrder => (cancel && !localCancel) || replace || originalPitch;
  String get action => menu ? 'menu' : cancel ? 'cancel' : status ? 'status' :
      replace || originalPitch ? 'change' : resend ? 'resend' :
      request?.replayOnly == true ? 'existing' : request == null ? 'unclear' : 'request';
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

  static final _stop = RegExp(
    r'(?:^|[，,。；;！!\s])(?:那就|还是|先|算了[，, ]*)?(?:(?:别|不要|不用|不必|停止|取消)(?:再|给我)?(?:唱|发歌|发了|发这首|点歌|翻唱)|取消点歌|算了|只(?:是|想)?问问|改成另一首|换一首)');
  static final _change = RegExp(r'(?:^|[，,。；;！!\s])(?:还是|那就)?(?:改唱|换唱|改成唱|换成唱|改成(?=《)|换成(?=《))\s*(.+)$');
  static final _original = RegExp(r'(?:^|[，,。；;！!\s])(?:还是)?(?:改回|改成|换回|换成|用)原调(?:吧|就好)?[。！!]*$');
  static final _status = RegExp(
    r'^(?:小鲸鱼[，, ]*)?(?:这首歌?|那首歌?|刚才(?:那首歌?)?)?(?:唱到哪(?:里|儿)?了|唱(?:一首)?歌(?:还)?(?:要|需要)多久|唱好(?:了)?(?:再|就)发给我|还要多久|卡住了吗|发了吗|发出来了吗|发出去了没|进度怎么样了)[呀啊呢吗？?。！!]*$');
  static final _replay = RegExp(r'^(?:请|能不能|帮我|麻烦你)?(?:重发|再发)(?:一下|一次|一遍)?(?:呗|吧|嘛)?[，,。！!？?\s]*');
  static bool namesSongContext(Map<String,Object?> row) =>
      RegExp('唱|歌|首|原调').hasMatch(QqMentionTargets.withoutLeadingMentions(row['content'] as String? ?? ''));

  static QqSingingIntent? fromRow(Map<String, Object?> row) {
    if (row['role'] != 'user') return null;
    final outer = row['content'] as String? ?? '';
    if (QqMentionTargets.inText(outer).isNotEmpty && row['mentioned'] != 1) {
      return null;
    }
    final text = QqMentionTargets.withoutLeadingMentions(outer).trim();
    // Read the complete outer instruction before extracting a canonical URL.
    final outside = text.replaceAllMapped(RegExp(r'《[^》]*》|「[^」]*」|“[^”]*”|"[^"]*"'),(m)=>'Ｘ' * m[0]!.length);
    final stop = _stop.allMatches(outside).lastOrNull;
    final change = _change.firstMatch(text);
    if (change != null && (stop == null || change.start>stop.start) && outside[change.start]!='Ｘ') {
      final fresh = _parse('唱${change[1]}');
      return QqSingingIntent(fresh?.request,replace:true,
          clarification:fresh?.request == null ? '请说明新的歌名或版本。' : '');
    }
    if (stop != null) {
      if (stop.start==0 && !RegExp(r'唱|点歌|发歌|发了|首').hasMatch(outside))return null;
      if (stop.start>0 && !RegExp(r'唱|点歌|重发|发歌').hasMatch(outside.substring(0,stop.start))) return null;
      // A request revoked in its own sentence never owned an earlier order.
      return QqSingingIntent(null,cancel:true,localCancel:stop.start>0);
    }
    final original = _original.firstMatch(outside);
    if (original != null) {
      final prefix=text.substring(0,original.start).trim();
      if(prefix.isEmpty)return const QqSingingIntent(null,originalPitch:true);
      // An explicit but unresolved subject cannot refer to a previous song.
      final target=_parse(prefix)?.request;
      return target==null
          ? const QqSingingIntent(null,clarification:'请说明要改回原调的歌名。')
          : QqSingingIntent(asOriginal(target));
    }
    if (_followup.hasMatch(text) || _status.hasMatch(text) ||
        SingingRequest.isProgressQuestion(text)) {
      return const QqSingingIntent(null,status:true);
    }
    final replay=_replay.firstMatch(text);
    if (replay!=null) {
      final tail=text.substring(replay.end).trim();
      if (tail.isEmpty || RegExp(r'^(?:刚才的?|上次的?)?(?:那首歌?|这首歌?|歌曲)$').hasMatch(tail)) {
        return const QqSingingIntent(null,resend:true);
      }
      final named = _parse(tail) ?? (tail.startsWith('《') ? _parse('唱$tail') : null);
      if (named?.request==null) return null;
      return QqSingingIntent(SingingRequest.fromMap({...named!.request!.toMap(),'replay':true,'new':false}),resend:true);
    }
    return _parse(text);
  }

  static SingingRequest asOriginal(SingingRequest r) => SingingRequest.fromMap({
    ...r.toMap(),'pitch':'original','pitchSpecified':true,'replay':false,'new':false});

  static QqSingingIntent? _parse(String text) {
    if (RegExp(r'^(?:(?:小鲸鱼|小豆丁|大肥鱼)[，,\s]*)?(?:(?:你|请|帮我|给我|能不能)\s*)*(?:点歌|歌单|唱(?:一)?首歌(?:给我听)?|你?会唱(?:什么|哪些)歌?)[吧呀吗呗嘛。！!？?～~]*$').hasMatch(text)) {
      return const QqSingingIntent(null, menu: true);
    }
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
