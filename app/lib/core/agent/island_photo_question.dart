import '../fishbowl/island_photo_library.dart';
import '../fishbowl/island_service.dart';
import '../models/chat_message.dart';
import '../models/message_attachment.dart';
import 'dsh_owner.dart';

/// A photo pointer belongs to one private turn. No model-supplied message id
/// or file path can override the attachment selected by the conversation.
class IslandPhotoQuestion {
  IslandPhotoQuestion._(
    this.fromChat,
    this.messageId,
    this.inspect,
    this.send,
    this.mixed,
  );
  final bool fromChat, inspect, send, mixed;
  final String? messageId;

  // Sharing and inspection must resolve to one original even if the album
  // changes between the two tools. The reference dies at the end of the turn.
  Future<IslandPhotoOriginal>? _original;
  Future<IslandPhotoOriginal> original(
    IslandService service,
    String nonce,
    String query, {
    required String ownerRequest,
    required IslandPhotoLibrary library,
    required DateTime beforeAt,
    required Future<bool> Function() cancelled,
  }) => _original ??= service.photoForVision(
    nonce,
    query,
    ownerRequest: ownerRequest,
    library: library,
    beforeAt: beforeAt,
    fromChat: fromChat,
    messageId: messageId,
    cancelled: cancelled,
  );

  static final _source = RegExp(
    r'^assistant_album_image:island-(?:photo-)?[0-9a-f]{64}$',
  );
  static bool isIslandImage(String source) => _source.hasMatch(source);

  static final _image = RegExp(
    r'照片|合影|合照|合拍照|同框|相片|岛照|艺术照|普通照|自拍|画像|画作|图片|相册|'
    r'[这那]张(?!卡|票|纸|表|券)|[图照画][里上中]|原图|[发看晒拍传的]图|图[呢吗啊？?]|al_[0-9a-f]{16}',
  );
  static bool mentionsPhoto(String text) => _image.hasMatch(text);
  static final _assistantPhoto = RegExp(
    r'你(?:刚才|刚刚|刚|之前|先前|上次|曾经)?(?:给我)?(?:发|分享|晒)(?:给我|过来|来|过|出)?(?:的|[这那]张)|'
    r'(?:刚才|刚刚|之前|上次)你(?:给我)?(?:发|分享|晒)',
  );
  static bool isPhoto(MessageAttachment attachment) =>
      attachment.isImage && !attachment.source.contains('sticker:');

  // A generic "this picture" follows the latest image. Only an explicit
  // reference to the island or the sender can look past an intervening image.
  static ({String? id, bool other}) recentPhoto(
    Iterable<ChatMessage> newestFirst, DateTime before, String text,
  ) {
    final island = text.contains('岛');
    final hers = _assistantPhoto.hasMatch(text);
    var other = false;
    for (final message in newestFirst.take(8)) {
      final age = before.difference(message.createdAt);
      if (age.isNegative || age >= const Duration(hours: 2)) continue;
      final images = message.attachments.where(isPhoto);
      if (images.isEmpty) continue;
      if (message.isAssistant && images.any((a) => isIslandImage(a.source))) {
        if (island || images.every((a) => isIslandImage(a.source))) {
          return (id: message.id, other: false);
        }
      }
      other = true;
      if (!island && (!hers || message.isAssistant)) break;
    }
    return (id: null, other: other);
  }

  static bool _islandReference(DshOwner owner) => owner.explicitTopic ||
      owner.header.contains('岛') || RegExp(r'al_[0-9a-f]{16}').hasMatch(owner.header);
  // Same eligibility boundary for the optional pre-reply question and
  // attachment routing. Never send photo data or album rows to JEV.
  static bool candidate(DshOwner owner, {
    required bool hasNewImage, required bool hasOtherRecentImage,
    required String? recentPhotoId, required bool inIslandThread,
  }) {
    final text = owner.header;
    if (RegExp(r'地图|俯视图|第一视角|街景|(?:地点|建筑)的?照片').hasMatch(text) &&
        !RegExp(r'相册|合照|合影|岛照|刚发|你发|自拍').hasMatch(text)) return false;
    if (hasNewImage || !_image.hasMatch(text) || owner.withdraw != null ||
        owner.messages.isNotEmpty || owner.addressedBody != null ||
        RegExp(r'群聊|群里|手机相册|游戏厅|微信|QQ|(?<!给)我的照片|(?<!给)我(?:刚才|刚刚|刚)?(?:给你)?发(?:给你)?的').hasMatch(text)) return false;
    if (_islandReference(owner)) return true;
    return !hasOtherRecentImage && (recentPhotoId != null || inIslandThread);
  }

  static final _detail = RegExp(
    r'(?:照片|相片|图片|[图照影])[上里中]|描述|看到了什么|看见什么|看清|有什么|画面|识[图别]|穿[的着了]|背景|颜色|好看吗|好不好看|评价|觉得|是谁|有谁|什么样|怎么样|啥样|几个人|在干嘛|是.{1,18}吗',
  );
  static final _look = RegExp('你.{0,5}看|帮我看|能看|看得[到见清]|看不看得|认出|研究|观察|看看');
  static final _send = RegExp(
    '给我看|让我看|我想看|我要看|发(?:给我|我|来|过来|一下|一张|张)|再发|重发|传(?:来|给我|过来)|给我发|分享给我',
  );

  // A rating can be the only request or a separate restriction. Only the
  // complete owner utterance can authorize a score (DshOwner.ratesPhoto).
  static const _negative =
      r'(?:不用|不必|不要|别|无需|不需要|不许|不准|请勿|禁止|(?:^|(?<=[，,。；;！!？?\s])|先|暂时|这次)不)';
  static final _noLook = RegExp(
    '$_negative' r'(?:再|去|帮我|自己)*(?:看(?!评分|分数)|识|读图|分析)',
  );
  static final _noRating = RegExp(
    '$_negative' r'(?:再|给它|给我)*(?:看(?:评分|分数)|评分|打分|评星|评价|点评|打个?[1-5一二两三四五]颗?[星分])[了吧]?',
  );
  static final _score = RegExp(r'评分|打分|评星|[1-5一二两三四五]颗?星|(?:打|评|给)个?[1-5一二两三四五]分');
  static final _barePhoto = RegExp('(?:${_image.pattern})' r'[，,。；;！!？?\s]*$');
  static final _ratingPrefix = RegExp('^(?:请|先|你)*${_noRating.pattern}' r'[，,。；;！!？?\s]+');

  // Only the owner's unquoted instruction can withhold outgoing media.
  // A negative vision decision may still leave the planner an album tool.
  static final _noSend = RegExp(
    '$_negative' r'(?:再|给我|向我|把(?:这|那)?张(?:照片|图))*(?:转发|发(?!言|现|车|起|布|私信|消息)|传|分享|给我看)|'
    r'(?:只(?:要|需)?(?:你)?(?:自己)?看(?:看)?|(?:你|自己)看看?就(?:行|好))(?:[了吧哦啊]*[，,。！!？?\s]|$)',
  );
  static bool declinesSend(DshOwner owner) => _noSend.hasMatch(owner.header);

  static IslandPhotoQuestion? detect(
    DshOwner owner, {
    required String? recentPhotoId,
    required bool hasNewImage,
    bool hasOtherRecentImage = false,
    String? hint,
    bool? view,
    required bool inIslandThread,
  }) {
    final text = owner.header;
    if (!candidate(owner, hasNewImage: hasNewImage, hasOtherRecentImage: hasOtherRecentImage,
            recentPhotoId: recentPhotoId, inIslandThread: inIslandThread) ||
        islandPhotoScore(text) != null ||
        RegExp(
          '(?:帮我|去|想)拍|拍(?:一张|张|合照)|(?:有什么|有哪些|都有啥|多少|列表|目录)(?:照片|图片|合影|合照)|照片列表|相册列表|相册目录|相册(?:里|中)?(?:都有|有)(?:啥|哪些|什么)|几张照片|照片有几张|拍了(?:什么|哪些|多少)|照片(?:洗好|好了|拍好|做完|出来)',
        ).hasMatch(text)) {
      return null;
    }
    // “你发给我的那张” points to an existing message. Only the
    // remaining clause can request a new outgoing attachment.
    final request = text.replaceAll(
      RegExp(r'(?:给我(?:发|分享|传|晒)(?:过来|过|来)?|(?:发|分享|传)(?:给我|来|我|过来))(?:的|(?=[这那]张))'),
      '的',
    );
    final question = request.replaceAll(_send, '').replaceAll(_noRating, '');
    final send = _send.hasMatch(request) && !declinesSend(owner);
    // A standalone restriction before “你刚发的那张” is not a location or
    // name. The original, unmodified reference still governs album selection.
    final reference = _ratingPrefix.hasMatch(text)
        ? owner.albumRequest.replaceFirst(_ratingPrefix, '')
        : owner.albumRequest;
    final pointer = !send && _assistantPhoto.hasMatch(reference)
        ? reference.replaceAll(RegExp(r'(?:鱼缸岛|鲸鱼岛|岛)[上内里]?(?:的)?(?=那张|这张|合影|合照|照片|相片|图)'), '')
        : reference;
    final chat = (recentPhotoId != null || IslandPhotoLibrary.hasPhotoTarget(reference)) &&
        IslandPhotoLibrary.chatPointer(pointer, send: send);
    // The intent decision answers "look at pixels?". It cannot select a
    // different attachment, trigger a send, or override a literal refusal.
    final focused = _detail.hasMatch(question) || !send && _look.hasMatch(question);
    final implied = !send &&
        (view == true || (chat ? hint == 'chat' && recentPhotoId != null : hint == 'album')) &&
        RegExp(r'(?:张.{0,4}|照片|相片|合照|合影|图片|岛照)呢|瞅|瞧|欣赏|点评|认得|认出来|注意到').hasMatch(question);
    // A rating alone never needs pixels, even with a mistaken view hint.
    // Conversely, a refusal to rate does not cancel a request for the image.
    final ratingOnly = !focused && !implied &&
        (_score.hasMatch(question) || _noRating.hasMatch(request) && _barePhoto.hasMatch(question));
    final inspect = !_noLook.hasMatch(text) && !ratingOnly && (view ?? (focused || implied));
    if (!inspect && !send) return null;
    if (send && !inspect && !chat && !IslandPhotoLibrary.hasPhotoTarget(text)) {
      return null;
    }
    final mixed = RegExp(
      '然后|顺便|同时|另外|还要|再去|也去|去一趟|开车|私信|打招呼|约.{0,6}见面',
    ).hasMatch(text);
    return IslandPhotoQuestion._(
      chat,
      chat ? recentPhotoId : null,
      inspect,
      send,
      mixed,
    );
  }
}

typedef IslandPhotoReader =
    Future<String> Function(
      String nonce,
      IslandPhotoQuestion question,
      String query,
      Future<bool> Function() stopped,
    );
