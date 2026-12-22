import '../database/qq_context_evidence.dart';
import 'read_instruction.dart';

/// Local evidence for the existing image tools. Only the user's own caption
/// can authorize a write. A reference to saved media describes its source.
class ImageRequest {
  const ImageRequest._(this.text, {this.album = false, this.web = false,
      this.attachment = false, this.send = false, this.save = false});

  final String text;
  final bool album, web, attachment, send, save;
  bool get sendAlbum => album && send;
  bool get sendWeb => web && send && !save;
  bool get saveWeb => web && save;
  bool get saveAttachment => attachment && save;

  static final _media = RegExp(r'图|照片|自拍|相片|壁纸|立绘|插画|风景|附件|这张|那张|一张|相册|二次元|动漫');
  static final _reference = RegExp(r'(?:保存|收藏|存)(?:过的?|下来的|下的|好的|的)');
  static final _priorSend = RegExp(
      r'(?:发(?:送)?(?:过|了)?给我|发我|发来|发送|发)(?:过的?|了的?|的)|'
      r'(?:上次|刚才|之前|昨天|以前)(?:你)?(?:已经)?(?:给我)?发(?:送)?(?:过|了)?(?:给我)?的?');
  static final _notRequest = RegExp(
      r'如果|假如|假设|举例|比如|复述|引用|有没有发|发过吗|保存了吗|'
      r'(?:怎么|如何|怎样|教我).{0,8}(?:保存|收藏|发图|发送)|(?:保存|收藏|发图)(?:方式|方法|步骤)|'
      r'(?:我|你|他|她|昨天|之前|已经|刚才|上次).{0,8}(?:保存|收藏|存下)了|'
      r'(?:^|[，,。！？!?；;])(?:还是|先|就)?(?:取消|算了|撤销|不用了|不要了|别找了|不发了|不存了)(?:吧|了|掉)?[，,。！？!?；;]*$|'
      r'(?:为什么|怎么会|会不会|能否|是否|支不支持|支持|功能|能力).{0,20}(?:相册|联网|上网|发|保存|收藏)|'
      r'(?:照片|图片|截图|图里|图上|对方|朋友|群友).{0,6}(?:说|写|显示|要求)[的是着：:]*');
  static const _negative = r'(?:不需要|不要|不用|不必|无需|别|禁止|没让你|不许|不想|不准)';
  static final _noSend = RegExp(
      _negative + r'(?!保存|存|收藏)[^，。！？,!?；;]{0,24}(?:发|展示|给我看)|'
      r'不再?发|只(?:查|找|搜|看|收藏|保存)(?:一下)?(?:[，。！,]|$)');
  static final _noSave = RegExp(
      _negative + r'(?!发)[^，。！？,!?；;]{0,24}(?:保存|存|收藏|收进|收起来)|'
      r'不(?:保存|存|收藏)|只发(?:给我)?(?:[，。！,]|$)');
  static final _save = RegExp(r'保存|存下|存进|存到|收藏|收进|存起来|存着|收起来|存一张|存个|存张');
  static final _send = RegExp(
      r'只发|发(?:送|给我|我|来|张|个|一|图|照|这张|那张|到|下|出来|相册|查手机|吧|嘛|一下|[，。！？,!?]|$)|'
      r'给我看|拿给我看|展示|找给我|给我(?:找|搜)');

  factory ImageRequest.parse(String raw) {
    const none = ImageRequest._('');
    if (!_media.hasMatch(raw)) return none;
    // Agent entry points pass ChatMessage.content. Reject a serialized visual
    // observation if one is passed by a different caller in the future.
    if (raw.contains('[用户发送了一张') || raw.contains('视觉模型观察：')) return none;
    final own = ReadInstruction.unquoted(QqContextEvidence.personalText(raw));
    if (_notRequest.hasMatch(own.replaceAll(RegExp(r'\s+'), ''))) return none;
    final text = own.replaceAllMapped(RegExp(r'“[^”]*”|「[^」]*」|『[^』]*』|"[^"]*"|‘[^’]*’|`[^`]*`'),
        (m) => _send.hasMatch(m[0]!) || _save.hasMatch(m[0]!) ? '' : m[0]!.substring(1,m[0]!.length-1)).replaceAll(RegExp(r'\s+'), ' ');
    if (!_media.hasMatch(text)) return none;
    final fromSaved = _reference.hasMatch(text);
    final action = text.replaceAll(_reference, '').replaceAll(_priorSend, '');
    final compact = action.replaceAll(RegExp(r'\s+'), '');
    // Do not promote a past description to a new command. A fresh request
    // following that description may still ask for a deliberate resend.
    final historic = RegExp(r'(?:以前|上次|昨天|之前)[^，,。！!？?；;]{0,15}(?:让我|让你|叫你|请你|帮我|给我|你把)');
    final again = RegExp(r'(?:再|重新|现在|这次)(?:帮我|给我|请你|麻烦你)?(?:发|找|搜|保存|收藏|存)');
    if (historic.hasMatch(compact) && !again.hasMatch(compact)) return none;
    // A declined lookup cannot be upgraded to a more powerful search
    // operation merely because the sentence also says 给我找/给我搜.
    if (RegExp(_negative + r'(?:再|去|帮我|替我|给我|上网|联网)*(?:找|搜)').hasMatch(compact)) return none;
    final save = !_noSave.hasMatch(compact) && _save.hasMatch(compact);
    final send = !_noSend.hasMatch(compact) && _send.hasMatch(compact);
    if (!send && !save) return none;
    final attachment = RegExp(r'这张|这个|刚发|附件|我发的|上面那张|当前图片').hasMatch(compact);
    final album = fromSaved || action.contains('查手机') ||
        compact.replaceAll(RegExp(r'(?:保存|收藏|存|收)(?:进|到|入)?(?:你|自己)?的?相册'), '').contains('相册');
    final search = RegExp(r'上网|联网|网页|网站|搜索|搜|找').hasMatch(action);
    // E.g. "帮我存一张二次元的图" has no explicit network verb.
    final web = !album && !attachment && (search ||
        save && RegExp(r'图|照片|自拍|相片|壁纸|风景|插画|立绘|二次元|动漫').hasMatch(action));
    return ImageRequest._(action, album: album, web: web,
        attachment: !album && attachment, save: save, send: send);
  }
}
