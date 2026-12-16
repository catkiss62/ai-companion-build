import '../fishbowl/island_photo_library.dart';
import '../fishbowl/island_service.dart';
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
    r'照片|合影|合照|相片|岛照|艺术照|普通照|自拍|画像|画作|图片|相册|[这那]张(?!卡|票|纸|表|券)|[图照画][里上中]|al_[0-9a-f]{16}',
  );
  static bool mentionsPhoto(String text) => _image.hasMatch(text);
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
        RegExp('群聊|群里|手机相册|游戏厅|微信|QQ|我的照片|我(?:刚才)?发的').hasMatch(text)) return false;
    if (owner.explicitTopic || RegExp(r'al_[0-9a-f]{16}').hasMatch(text)) return true;
    return !hasOtherRecentImage && (recentPhotoId != null || inIslandThread);
  }

  static final _detail = RegExp(
    r'图[上里中]|描述|看到了什么|看见什么|看清|有什么|画面|识[图别]|穿[的着了]|背景|颜色|好看吗|好不好看|评价|说说|觉得|是谁|有谁|什么|怎么样|啥样|在哪里|几个人|在干嘛|是.{1,18}吗',
  );
  static final _look = RegExp('你.{0,5}看|帮我看|能看|看得[到见清]|看不看得|认出|研究|观察|看看');
  static final _send = RegExp(
    '给我看|让我看|我想看|我要看|发(?:给我|我|来|过来|一下|一张|张)|再发|重发|传(?:来|给我|过来)|给我发|分享给我',
  );

  static IslandPhotoQuestion? detect(
    DshOwner owner, {
    required String? recentPhotoId,
    required bool hasNewImage,
    bool hasOtherRecentImage = false,
    String? hint,
    required bool inIslandThread,
  }) {
    final text = owner.header;
    if (!candidate(owner, hasNewImage: hasNewImage, hasOtherRecentImage: hasOtherRecentImage,
            recentPhotoId: recentPhotoId, inIslandThread: inIslandThread) ||
        RegExp(
          '别看|不用看|不要看|别识|不用识|不要识|别分析|不用分析|(?:帮我|去|想)拍|拍(?:一张|张|合照)|(?:有什么|有哪些|都有啥|多少|列表|目录)(?:照片|图片|合影|合照)|照片列表|相册列表|相册目录|相册(?:里|中)?(?:都有|有)(?:啥|哪些|什么)|几张照片|照片有几张|拍了(?:什么|哪些|多少)|照片(?:洗好|好了|拍好|做完|出来)|评分|打分|[0-9一二三四五]星',
        ).hasMatch(text)) {
      return null;
    }
    final explicit =
        owner.explicitTopic || RegExp(r'al_[0-9a-f]{16}').hasMatch(text);
    // “你发给我的那张” points to an existing message. Only the
    // remaining clause can request a new outgoing attachment.
    final request = text.replaceAll(
      RegExp('(?:发|分享|传)(?:给我|来|我|过来)(?:的|(?=[这那]张))'),
      '的',
    );
    final question = request.replaceAll(_send, '');
    final send =
        _send.hasMatch(request) && !RegExp('(?:不用|不必|不要|别)再?发').hasMatch(text);
    final chat = IslandPhotoLibrary.chatPointer(owner.albumRequest, send: send);
    // Hints can clarify a visual follow-up, never redirect a named target,
    // create an attachment, or veto an explicit request for an original.
    final focused = _detail.hasMatch(question) || !send && _look.hasMatch(question);
    final implied = !send && (chat ? hint == 'chat' && recentPhotoId != null : hint == 'album') &&
        RegExp(r'[?？]|吗|呢|瞅|瞧|欣赏|点评|认得|认出来|注意到').hasMatch(question);
    final inspect = focused || implied;
    if (!inspect && !send && (hint == 'none' || hint == 'info' || hint == 'send')) return null;
    if (send && !inspect && !chat && !IslandPhotoLibrary.hasPhotoTarget(text))
      return null;
    if (!explicit && !inIslandThread && !inspect && !send) return null;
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
