import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import '../database/app_database.dart';
import '../models/companion_album.dart';
import '../models/media_blob.dart';
import '../models/message_attachment.dart';
import '../storage/companion_album_storage.dart';
import '../storage/media_blob_storage.dart';
import '../storage/message_attachment_storage.dart';
import '../storage/pending_media_owner.dart';
import '../storage/shared_media_lock.dart';
import 'island_client.dart';
import 'island_nickname.dart';

class IslandChatPhoto {
  const IslandChatPhoto(this.description, this.load);
  final String description;
  final Future<List<int>> Function() load;
}

/// A verified original for one private turn. The album key is opaque and
/// stays local. Even when the bytes are reused the ownership check is live.
typedef IslandPhotoOriginal = ({
  String fish,
  String albumId,
  String identity,
  String description,
  // Empty when the verified source cannot distinguish plain and art prints.
  String category,
  List<int> bytes,
  Future<bool> Function() current,
});

/// The source is always revalidated against the current fish by IslandAlbum.
/// Do not substitute a newer album entry for a missing chat attachment.
extension IslandChatReadback on IslandPhotoLibrary {
  Future<
    ({
      String albumId,
      String identity,
      String originalHash,
      Future<List<int>> Function() read,
      Future<bool> Function() current,
    })
  >
  sentPhotoForVision({
    required DateTime beforeAt,
    required int resetAt,
    String? messageId,
  }) async {
    const prefix = 'assistant_album_image:';
    final sql = await db.database;
    final scope = messageId == null ? '' : 'AND m.id=? ';
    final rows = await sql.rawQuery(
      'SELECT a.* FROM messages m JOIN message_attachments a ON a.message_id=m.id '
      "WHERE m.role='assistant' AND m.created_at>=? AND m.created_at<? "
      "AND a.kind='image' AND a.source GLOB 'assistant_album_image:island-*' "
      '$scope'
      'ORDER BY m.created_at DESC,m.rowid DESC,a.created_at DESC LIMIT 2',
      [
        resetAt,
        beforeAt.millisecondsSinceEpoch,
        if (messageId != null) messageId,
      ],
    );
    if (rows.isEmpty)
      throw const IslandError('这段聊天里没有找到对应的已发岛照。', code: 'photo_selection');
    if (rows.length > 1 &&
        rows.first['message_id'] == rows.last['message_id']) {
      throw const IslandError('那条消息里有多张岛照，需要再指定哪一张。', code: 'photo_selection');
    }
    final photo = MessageAttachment.fromDb(rows.first);
    final album = photo.source.substring(prefix.length);
    final identity = album.substring(
      IslandPhotoLibrary.remote(album)
          ? IslandPhotoLibrary.remotePrefix.length
          : 'island-'.length,
    );
    final hash = RegExp(r'^[0-9a-f]{64}$');
    if (!hash.hasMatch(identity) ||
        !hash.hasMatch(photo.blobId) ||
        !MediaBlobStorage.isMediaReference(photo.originalPath) ||
        photo.byteSize < 12 ||
        photo.byteSize > 8 * 1024 * 1024) {
      throw const IslandError('这张岛照没有可核实的聊天原图。', code: 'photo_selection');
    }
    // Verify the original's ownership and digest; never pass a thumbnail or a
    // path taken verbatim from the transcript to the vision service.
    Future<bool> current() async {
      final found = await (await db.database).rawQuery(
        'SELECT 1 FROM message_attachments a JOIN messages m ON m.id=a.message_id '
        'JOIN media_blobs b ON b.id=a.blob_id '
        "WHERE a.id=? AND a.message_id=? AND a.kind='image' AND m.role='assistant' "
        'AND m.created_at>=? AND m.created_at<? AND a.source=? AND a.blob_id=? '
        'AND a.original_path=? AND b.original_sha256=a.blob_id AND b.message_ref_count>0 '
        'AND b.byte_size=? AND b.original_path=? LIMIT 1',
        [
          photo.id,
          photo.messageId,
          resetAt,
          beforeAt.millisecondsSinceEpoch,
          photo.source,
          photo.blobId,
          photo.originalPath,
          photo.byteSize,
          MediaBlobStorage.requireMediaReferencePath(photo.originalPath),
        ],
      );
      return found.isNotEmpty;
    }

    Future<List<int>> read() async {
      try {
        final file = await MessageAttachmentStorage(
          db: db,
        ).fileFor(photo.originalPath);
        if (await file.length() == photo.byteSize) {
          final bytes = await file.readAsBytes();
          if (bytes.length == photo.byteSize &&
              sha256.convert(bytes).toString() == photo.blobId &&
              IslandPhotoLibrary.mime(bytes) == photo.mimeType) {
            return bytes;
          }
        }
      } catch (_) {
        // Never leak the local file path into model context or a chat.
      }
      throw const IslandError('没有找到完整可读的岛照原图。', code: 'photo_selection');
    }

    return (albumId: album, identity: identity, originalHash: photo.blobId, read: read, current: current);
  }
}

/// An album URL is a capability. Do not put the URL, access code or raw item
/// number in the main DB, conversation, photo caption, or a transferred backup.
class IslandPhotoLibrary {
  IslandPhotoLibrary({AppDatabase? database})
    : db = database ?? AppDatabase.instance;
  final AppDatabase db;
  static const source = 'fishbowl_photo';
  static const tags = ['self_image', 'anime'];

  // The island inbox holds a stable opaque key. There is no app album row
  // for this image. A capability is live only during this attachment call.
  static const remotePrefix = 'island-photo-';
  static bool remote(String id) => id.startsWith(remotePrefix);

  Future<String> photoId(String identity) async {
    final legacy = await db.companionAlbumItemForSource(source, identity);
    if (legacy != null) {
      _check(legacy);
      return legacy.id;
    }
    return '$remotePrefix$identity';
  }

  final _sources = <String, IslandChatPhoto>{};

  Future<void> attachPhoto(
    String id,
    IslandChatPhoto photo,
    Future<void> Function(String) attach,
  ) async {
    _sources[id] = photo;
    try {
      await attach(id);
    } finally {
      _sources.remove(id);
    }
  }

  static String key(String fish, String item) =>
      sha256.convert(utf8.encode('$fish/$item')).toString();

  static String safeText(Object? text, [int length = 200]) =>
      String.fromCharCodes(
        islandText(text, length * 2)
            .replaceAll(
              RegExp(
                r'https?://[^\s]+|al_[0-9a-fA-F]{16}',
                caseSensitive: false,
              ),
              '',
            )
            .replaceAll(RegExp(r'[<>{}]'), ' ')
            .trim()
            .replaceAll(RegExp(r'\s+'), ' ')
            .runes
            .take(length),
      );

  /// [items] is the verified album page, newest first. A model can shorten
  /// a request for a photo, but never discard a condition from the owner.
  static Map? selectExisting(
    List<Map> items,
    String query, {
    String ownerRequest = '',
    bool requireUnique = false,
    DateTime? reference,
  }) {
    if (items.isEmpty) return null;
    final owner = islandNameMentions(islandText(ownerRequest, 2000));
    final plan = islandNameMentions(islandText(query, 120));
    if (requireUnique && owner.isNotEmpty && plan.isNotEmpty) {
      // The model may have looked at a newer page. A guessed ordinal or ID
      // cannot turn an ambiguous owner request into a unique match.
      final target = selectExisting(
        items,
        '',
        ownerRequest: ownerRequest,
        requireUnique: true,
        reference: reference,
      );
      final combined = selectExisting(items, query,
          ownerRequest: ownerRequest, reference: reference);
      return identical(target, combined) ? target : null;
    }
    final text = '$owner $plan';
    final ids = _itemId.allMatches(text).map((m) => m[0]!).toSet();
    if (ids.length > 1 || text.replaceAll(_itemId, '').contains('al_')) {
      return null;
    }
    final when = <String>{};
    final today = (reference ?? DateTime.now()).toUtc().add(const Duration(hours: 8));
    final ordinals = _ordinal.allMatches(text).map((m) {
      final number = _ordinalNumber(m[1]!);
      return m[0]!.startsWith('倒') ? -number : number;
    }).toSet();
    if (ordinals.length > 1 ||
        RegExp(r'第[^，。！？!?]{0,16}张').hasMatch(text.replaceAll(_ordinal, ''))) {
      return null;
    }
    final group = _group.hasMatch(text);
    final solo = RegExp('单人照|自拍|独照|个人照|单独照').hasMatch(text);
    final art = RegExp('艺术照|写真').hasMatch(text);
    final plain = text.contains('普通照');
    final painting = _painting.hasMatch(text) || plan == '画' || owner == '画';
    final photo = group || solo || art || plain || text.contains('照片');
    if (painting && photo || group && solo || art && plain) return null;
    final anyKind = ids.isNotEmpty || RegExp('图片|原图').hasMatch(text);
    final terms = <String>{};
    final named = <String>{};
    // Resolve full names before removing request verbs (e.g. 张 in 张三).
    // Longest first keeps an overlapping 阿鲸鱼 distinct from 阿鲸.
    final roster =
        {
            for (final item in items)
              if (item['kind'] == 'photo') ..._people(item),
          }.where((name) => name.runes.length > 1).toList()
          ..sort((a, b) => b.length.compareTo(a.length));
    for (var input in [owner, plan]) {
      if (group) {
        for (final name in roster) {
          if (input.contains(name)) {
            named.add(name);
            input = input.replaceAll(name, ' ');
          }
        }
      }
      // Remove only recognized request language. Keep unknown names and
      // locations as constraints, even if the planner left them out.
      final stripped = input
          .replaceAllMapped(_day, (m) {
            when.add(m[0]!);
            return ' ';
          })
          .replaceAll(_itemId, '')
          .replaceAll(_ordinal, '')
          .replaceAll(_painting, '')
          .replaceAll(_group, '')
          .replaceAll(_filler, ' ');
      for (final part in stripped.split(
        RegExp(r'[\s，。！？?!、,；;“”「」《》]+|以及|跟|与|和'),
      )) {
        if (part.isNotEmpty && part != '画') terms.add(part);
      }
    }
    final matches = items.where((item) {
      if (painting
          ? item['kind'] != 'paint'
          : (photo || !anyKind) && item['kind'] != 'photo') {
        return false;
      }
      final names = _people(item);
      final title = safeText(item['what']);
      final together = names.isNotEmpty || _group.hasMatch(title);
      if (group && !together || solo && together) return false;
      if (named.isNotEmpty &&
          (names.isNotEmpty
              ? !names.containsAll(named)
              : !named.every(title.contains))) {
        return false;
      }
      final isArt = item['style'] == 'art' || RegExp('艺术照|写真').hasMatch(title);
      if (art && !isArt || plain && isArt) return false;
      final occasion = [
        for (final key in ['occasion', 'place', 'spot', 'location', 'shop_name'])
          if (item[key] is String) safeText(item[key]),
      ].join(' ');
      for (final term in terms) {
        if (names.contains(term)) continue;
        // A partial match of 阿鲸 in the participant 阿鲸鱼 is not evidence.
        if (!title.contains(term) && !occasion.contains(term)) return false;
      }
      return true;
    });
    final ordered = <Map>[];
    final dates = [for (final term in when) _dateFilter(today, term)];
    var unknownDate = false;
    for (final item in matches) {
      final date = _time(item);
      if (when.isNotEmpty) {
        if (date == null) {
          unknownDate = true;
          continue;
        }
        if (!dates.every((fits) => fits(date))) continue;
      }
      ordered.add(item);
    }
    if (ordered.isEmpty && unknownDate) {
      throw const IslandError('候选照片缺少可核实的拍摄时间，无法按日期定位。', code: 'photo_selection');
    }
    // The server's display order is the fallback for missing or equal times.
    if (ordered.length > 1 && ordered.every((item) => _time(item) != null)) {
      final positions = {for (final (i, item) in ordered.indexed) item: i};
      ordered.sort((a, b) {
        final byTime = _time(b)!.compareTo(_time(a)!);
        return byTime != 0 ? byTime : positions[a]!.compareTo(positions[b]!);
      });
    }
    if (ordinals.isNotEmpty) {
      final n = ordinals.single;
      final index = n < 0 ? ordered.length + n : n - 1;
      final selected = index < 0 ? null : ordered.elementAtOrNull(index);
      if (ids.isNotEmpty && selected?['item_id'] != ids.single) return null;
      return selected;
    }
    if (ids.isNotEmpty) {
      return ordered.where((item) => item['item_id'] == ids.single).firstOrNull;
    }
    if (ordered.length > 1 && when.any(_calendar.hasMatch) &&
        !RegExp('最新|最近').hasMatch(text) &&
        ordered.map((item) => _time(item)!.year).toSet().length > 1) {
      throw const IslandError('不同年份都有这一天的照片，请再指定年份。', code: 'photo_selection');
    }
    if (requireUnique && ordered.length > 1) {
      throw const IslandError(
        '找到了多张符合条件的岛照，需要再指定第几张或哪一张。',
        code: 'photo_selection',
      );
    }
    return ordered.firstOrNull;
  }

  static final _calendar = RegExp(
    r'(?<!\d)(?:(?:\d{4}年)?\d{1,2}月\d{1,2}[日号]?|(?:\d{4}[-/.])?\d{1,2}[-/.]\d{1,2})(?![\d张])',
  );
  static final _day = RegExp(
    '(?:今天|昨天|前天|今日|昨日|${_calendar.pattern})(?:上午|早上|下午|晚上|夜里)?|昨晚|今晚|前晚|今早|昨早',
  );

  static DateTime? _time(Map item) {
    for (final key in ['taken_at', 'ts', 'created_at']) {
      final v = item[key];
      final n = num.tryParse('$v');
      final ms = n != null && n >= 1000000000000 && n < 4102444800000
          ? n.round() : islandEpoch(v);
      if (ms != null) {
        return DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true)
            .add(const Duration(hours: 8));
      }
      if (v is String && v.contains(RegExp(r'^\d{4}-\d\d-\d\d[T ]\d\d:\d\d'))) {
        final parsed = DateTime.tryParse(v);
        if (parsed != null && parsed.isUtc) return parsed.add(const Duration(hours: 8));
      }
    }
    return null;
  }

  static bool Function(DateTime) _dateFilter(DateTime now, String term) {
    final int? year;
    final int month, day;
    if (_calendar.hasMatch(term)) {
      // Match real calendar components directly. DateTime would normalise
      // dates like February 30 into March and could select the wrong photo.
      final parts = RegExp(r'\d+').allMatches(term).map((m) => int.parse(m[0]!)).toList();
      year = parts.length == 3 ? parts.first : null;
      month = parts[parts.length - 2];
      day = parts.last;
    } else {
      final ago = term.startsWith('前') ? 2 : term.startsWith('昨') ? 1 : 0;
      final target = now.subtract(Duration(days: ago));
      year = target.year;
      month = target.month;
      day = target.day;
    }
    return (date) {
      if (year != null && date.year != year || date.month != month || date.day != day) return false;
      if (term.contains('晚') || term.endsWith('夜里')) return date.hour >= 18;
      if (term.endsWith('下午')) return date.hour >= 12 && date.hour < 18;
      if (term.contains('早') || term.endsWith('上午')) return date.hour < 12;
      return true;
    };
  }

  /// Only an unnamed pointer can refer to the last chat attachment.
  /// Keep any named location, person or ordinal ahead of the photo noun.
  static final _choice = RegExp(
    r'相册|第\s*(?:\d+|[一二三四五六七八九十]+)\s*张|al_[0-9a-f]{16}|最新|最近拍的|和.{1,20}(?:合照|合影)',
  );
  static final _sent = RegExp(
    r'你.{0,5}(?:发|分享|晒)(?:过|来的|的|给我(?:的|这张|那张)|出的)|(?:刚才|上次|刚刚|之前|刚).{0,5}(?:发|分享|晒)',
  );
  static final _noun = RegExp(
    r'[这那]张(?:照片|图片|相片|岛照|图|合照|合影|自拍|艺术照|普通照|(?=里|上|中|再发|重发|发给|发我|[，。！?？]|$))'
    r'|照片|图片|合照|合影|岛照|自拍|相片|[图照画][里上中]',
  );
  static final _intro = RegExp(
    r'哈{2,}|嘿{2,}|嘻{2,}|哎呀|小鲸鱼|鲸鱼岛|鱼缸岛|刚刚|刚才|刚|之前|上次|分享|重发|再发|'
    r'能不能|可不可以|可以|能否|能|觉得|描述|评价|给我|看到|看见|看下|看一看|看一下|'
    r'说说|说一下|再来|一下|一遍|一次|过来|帮我|麻烦|'
    r'[你我把将的发来过给晒看请再也呢啊，,。！!？?\s]',
  );

  static bool hasPhotoTarget(String text) =>
      _sent.hasMatch(text) || RegExp('这张|那张|再发|重发').hasMatch(text);

  static bool chatPointer(String text, {required bool send}) {
    if (_choice.hasMatch(text) || _day.hasMatch(text) || send && !hasPhotoTarget(text)) return false;
    final noun = _noun.firstMatch(text);
    if (noun == null) return false;
    return text.substring(0, noun.start).replaceAll(_intro, '').isEmpty;
  }

  /// Remove the request verbs and questions about pixels while preserving
  /// the owner's identifying terms for both inspection and resending.
  static String photoSelection(String text) {
    final value = text
        .trim()
        .replaceAll(RegExp(r'(?:鱼缸岛|鲸鱼岛)(?:里|上|内)'), ' ')
        .replaceFirst(RegExp(r'吗[？?。!！]*$'), '')
        .replaceAll(
          RegExp(r'刚(?=发|晒|分享)|说说|(?:重发|再发)(?:给我|我)?(?:一次|一遍)?|再(?=给我|传)'),
          ' ',
        )
        .replaceAll(
          RegExp(
            r'(?:能不能|可不可以|可以|你能|请|帮我|麻烦你|你)?(?:去|再)?'
            r'(?:看得[到见清]|看[到见]|看一下|看一看|看看|瞧瞧|读一下|识别|分析|描述|评价|欣赏)(?:一下|下)?'
            r'|(?:照片|图片)?(?:编号|ID)[：:\s]*(?=al_)',
            caseSensitive: false,
          ),
          ' ',
        );
    // Keep the named subject, kind and ordinal. A question about clothing
    // or scenery after “照片里” is not another title filter.
    final end = RegExp(
      r'(?:(?:照片|合影|合照|原图|图片|艺术照|普通照|自拍|画像|画作|那张|这张)'
      r'(?=里|中|上|[，,。！？!?]|你觉得|你看|能看|好看|好不好看|怎么样|是什么|的内容|的画面)'
      r'|al_[0-9a-f]{16}(?=[^0-9a-zA-Z_]|$))',
    ).firstMatch(value);
    if (end != null) {
      final tail = value.substring(end.end);
      if (!_itemId.hasMatch(tail) && !_ordinal.hasMatch(tail) && !_calendar.hasMatch(tail)) {
        return value.substring(0, end.end);
      }
    }
    return value;
  }

  // Keep the standalone send path strict. For a visual question the chat
  // before the request is context, not a list of mandatory title words.
  static final _photoSubject = RegExp(
    r'照片|图片|原图|艺术照|普通照|自拍|合影|合照|同框|写真|定制画|画像|画作|al_',
  );
  static final _photoClause = RegExp(
    r'[。！？!?，,；;\n]+|(?=你看看|帮我看|你能不能看|你可以看)',
  );
  static final _selectionClue = RegExp(
    r'第.{0,6}张|最新|最近拍|(?<!现)在|和|跟|与|一起拍|单人照|独照|'
    r'码头|港口|广场|公园|花园|[街路店桥站馆岛]边?(?:拍的|的)?$',
  );
  static final _appearance = RegExp(
    r'^(?:.*(?:看过|见过|看清|认识))?([^的，。！？]{1,32}?)(?:的样子|的长相|长什么样|长啥样)',
  );
  static final _trailingSelection = RegExp(
    r'al_|第.{0,6}张|(?:那张|这张|拍的|拍摄的)(?:哦|呀|啊|呢|吧)?$',
  );
  // A question can follow 合影 directly without 里. Only strip a complete
  // question at the end, so a name, location or ordinal cannot be swallowed.
  static final _visionQuestion = RegExp(
    r'(?<=照片|图片|原图|合影|合照|同框|自拍|艺术照|普通照|写真)\s*'
    r'(?:(?:还|都|一共|总共)?有(?:谁|哪些人|哪些鱼|(?:几|多少)(?:个人|人|位|条鱼))'
    r'|拍[得的]?(?:怎么样|怎样|咋样|如何|好不好看|好看吗))'
    r'[啊呀呢嘛吧哦哇]*[\s。！？!?]*$',
  );

  static String _visionTerms(String text) => text
        .replaceAll(RegExp('(?:合影|同框|合拍)照(?:片)?|合拍的照片'), '合影')
        .replaceAll(RegExp('相片|(?:鱼缸岛|鲸鱼岛|岛)照(?!片)'), '照片')
        .replaceFirst(_visionQuestion, '')
        .replaceAll(RegExp(r'(?<!原|地|截)图(?=$|里|上|中|[，,。！？!?])'), '图片')
        .replaceAllMapped(
          RegExp(r'(^|[\s，,。！？!?]|看看|看下|看一下|在|去)岛(?:上|里|内)?'
              r'(?=的|拍|照片|图片|合影|合照|相册|[，,。！？!?]|$)'),
          (m) => m[1]!,
        );

  static String _visionSelection(List<Map> items, String text) {
    final spoken = _visionTerms(text);
    final clauses = spoken.split(_photoClause).map((s) => s.trim())
        .where((s) => s.isNotEmpty).toList();
    final target = clauses.lastIndexWhere(_photoSubject.hasMatch);
    if (target < 0 || clauses.length == 1) return photoSelection(spoken);

    // Carry identifying clauses across pauses, including names mentioned
    // only in an appearance question. A name absent from the album must
    // still constrain the lookup, as must a street that has no matching shot.
    final context = <String>[];
    final names = {for (final item in items) ..._people(item)};
    var hasPerson = false;
    for (final clause in clauses.take(target)) {
      final person = _appearance.firstMatch(clause)?[1];
      final named = names.any(clause.contains);
      if (person != null && !const {'你', '我', '他', '她', '它'}.contains(person)) {
        context.add(person);
        context.addAll(_day.allMatches(clause).map((m) => m[0]!));
        hasPerson = true;
      } else if (_photoSubject.hasMatch(clause) || _selectionClue.hasMatch(clause) ||
          _day.hasMatch(clause) || named) {
        context.add(photoSelection(clause));
        if (named) hasPerson = true;
      }
    }
    var subject = photoSelection(clauses[target]);
    if (hasPerson) {
      subject = subject.replaceAll(RegExp(r'(?<=[和跟与])[他她它](?=的|一起|合影|合照|同框)'), '');
    }
    for (final suffix in clauses.skip(target + 1).where(
      (s) => _trailingSelection.hasMatch(s) || _calendar.hasMatch(s),
    )) {
      context.add(photoSelection(suffix.replaceFirst(RegExp('^(?:就是|是|要)'), '')));
    }
    return [...context, subject].join(' ');
  }

  static Map? selectForVision(List<Map> items, String query, String owner, {DateTime? reference}) {
    final requested = _visionSelection(items, owner);
    final plan = photoSelection(_visionTerms(query));
    final latest = RegExp('最新|最近').hasMatch(requested);
    return selectExisting(
      items,
      plan,
      ownerRequest: requested,
      requireUnique: !latest,
      reference: reference,
    );
  }

  static Set<String> _people(Map item) {
    final who = item['with'];
    return who is List
        ? who
              .map(
                (p) => islandNickname(safeText(p is Map ? p['name'] : p, 64)),
              )
              .where((name) => name.isNotEmpty)
              .toSet()
        : const <String>{};
  }

  static final _itemId = RegExp(r'al_[0-9a-f]{16}(?![0-9a-zA-Z_])');
  static final _ordinal = RegExp(
    r'(?:倒数)?第\s*([1-9][0-9]?|[一二三四五六七八九]|[二三四五六七八九]?十[一二三四五六七八九]?)\s*张',
  );
  static int _ordinalNumber(String text) {
    final numeric = int.tryParse(text);
    if (numeric != null) return numeric;
    int digit(String s) => '一二三四五六七八九'.indexOf(s) + 1;
    final parts = text.split('十');
    if (parts.length == 1) return digit(text);
    return (parts.first.isEmpty ? 1 : digit(parts.first)) * 10 +
        (parts.last.isEmpty ? 0 : digit(parts.last));
  }
  static final _group = RegExp('合照|合影|同框');
  static final _painting = RegExp(
    '定制绘画|定制的?那幅画|定制的?画|画的画|绘画|画作|画像|画的|张画|那幅画|这幅画|幅画|的画',
  );
  static final _filler = RegExp(
    r'哈{2,}|嘿{2,}|嘻{2,}|可不可以|能不能|能否|能看[到见]|看[到见]|鱼缸岛|鲸鱼岛|岛上|岛里|相册里|相册|里面|里的|最新|最近|刚才|刚刚|之前|上次|'
    r'给我看看|发给我|发过来|传过来|拿来|发我|给我|给你|给他|分享|看一下|看一看|看看|看下|一下|一张|那张|这张|'
    r'拍摄|拍过|拍下|拍的|照片|图片|原图|普通照|艺术照|写真|单人照|个人照|单独照|独照|自拍|'
    r'小鲸鱼|麻烦|请你|帮我|来张|那幅|一幅|这幅|一起|一块|[在把将你我的发传给请呢呀吧啊哦嘛来张拍晒看]',
  );

  static String caption(Map item) {
    final people = item['with'];
    final who = people is List
        ? people
              .whereType<Map>()
              .take(5)
              .map((p) => safeText(p['name'], 16))
              .where((e) => e.isNotEmpty)
              .join('、')
        : '';
    final name = safeText(item['what'], 66);
    final occasion = safeText(item['occasion'], 48);
    final type = item['kind'] == 'paint' ? '绘画' : '照片';
    return [
      '鱼缸岛 · ${name.isEmpty ? type : name}',
      if (who.isNotEmpty) '和$who',
      if (occasion.isNotEmpty) occasion,
    ].join(' · ');
  }

  static String mime(List<int> raw) {
    if (raw.length < 12 || raw.length > 8 * 1024 * 1024) {
      throw const IslandError('岛上图片大小不合适。');
    }
    bool starts(List<int> bytes, [int index = 0]) {
      for (int j = 0; j < bytes.length; j++) {
        if (raw[index + j] != bytes[j]) return false;
      }
      return true;
    }

    if (starts([137, 80, 78, 71, 13, 10, 26, 10])) return 'image/png';
    if (starts([255, 216, 255])) return 'image/jpeg';
    if (starts([82, 73, 70, 70]) && starts([87, 69, 66, 80], 8)) {
      return 'image/webp';
    }
    throw const IslandError('岛上返回的文件不是可用的照片。');
  }

  /// Deduplication can give two island originals a single album row. The
  /// stored row ID is a local file reference, never the other fish's key.
  Future<CompanionAlbumItem?> restoreItem(String identity, String album) async {
    final exact = await db.companionAlbumItemForSource(source, identity);
    if (exact != null || album.isEmpty || album == 'island-$identity') {
      return exact;
    }
    final rows = await (await db.database).query(
      'companion_album_candidates',
      where: 'id=?',
      whereArgs: [album],
      limit: 1,
    );
    return rows.isEmpty ? null : CompanionAlbumItem.fromDb(rows.single);
  }

  static bool restorable(CompanionAlbumItem item) =>
      !item.nsfw &&
      item.lifecycle == CompanionAlbumItem.saved &&
      item.hasOriginal &&
      item.blobId.isNotEmpty;

  static void _check(CompanionAlbumItem item) {
    if (!restorable(item)) {
      throw const IslandError('这张照片在本机已不可用。', code: 'LOCAL_PHOTO_UNAVAILABLE');
    }
  }

  /// Reuse a delivered painting without importing a second copy or
  /// acknowledging another delivery to the island.
  Future<List<int>?> verifiedOriginal(String identity, String album) async {
    final item = await restoreItem(identity, album);
    if (item == null || item.id != album || !restorable(item)) return null;
    final file = await CompanionAlbumStorage(db: db).fileFor(item.originalPath);
    if (!await file.exists() || await file.length() > 8 * 1024 * 1024) return null;
    final raw = await file.readAsBytes();
    if (sha256.convert(raw).toString() != item.originalContentSha256) return null;
    mime(raw);
    return raw;
  }

  Future<String> importPhoto({
    required String fish,
    required Map item,
    required Future<List<int>> Function(String id) download,
    required Future<bool> Function() current,
  }) async {
    final id = item['item_id'] as String;
    final identity = key(fish, id);
    final fence = await db.captureBrainWorkFence();
    if (fence == null) throw const IslandError('设备暂停中。');
    if (!await current() || !await fence.matches(await db.database)) {
      throw const IslandError('同步已暂停。');
    }
    final saved = await db.companionAlbumItemForSource(source, identity);
    if (saved != null) {
      _check(saved);
      final original = await CompanionAlbumStorage(
        db: db,
      ).fileFor(saved.originalPath);
      if (await original.exists() &&
          await MediaBlobStorage.contentSha256(original) ==
              saved.originalContentSha256) {
        return saved.id;
      }
    }
    final bytes = await download(id);
    if (!await current()) throw const IslandError('同步已暂停。');
    final storage = MessageAttachmentStorage(db: db);
    final draft = await storage.prepareImageBytes(
      bytes: Uint8List.fromList(bytes),
      source: source,
      mimeType: mime(bytes),
    );
    try {
      return await SharedMediaLock.run(() async {
        if (!await current() || !await fence.matches(await db.database)) {
          throw const IslandError('同步已暂停。');
        }
        final stored = await storage.blobStorage.store(
          original: draft.originalFile,
          thumbnail: draft.thumbnailFile,
          mimeType: draft.mimeType,
          width: draft.width,
          height: draft.height,
          createdAt: draft.createdAt,
        );
        await db.registerMediaBlob(stored);
        try {
          final blob = await db.mediaBlobById(stored.id);
          if (blob == null || !await current()) {
            throw const IslandError('照片还未完成保存。');
          }
          return await (await db.database).transaction((txn) async {
            if (!await fence.matches(txn)) {
              throw const IslandError('设备状态已改变，暂停保存。');
            }
            return publish(txn, blob, identity, caption(item), DateTime.now());
          });
        } finally {
          final unused = await db.removeUnreferencedMediaBlob(stored.id);
          if (unused != null) await storage.blobStorage.deleteBlobFiles(unused);
        }
      }, db: db);
    } finally {
      await storage.discardDraft(draft);
    }
  }

  static Future<String> publish(
    DatabaseExecutor txn,
    MediaBlob blob,
    String identity,
    String description,
    DateTime at,
  ) async {
    final rows = await txn.query(
      'companion_album_candidates',
      where: 'source_kind=? AND source_id=?',
      whereArgs: [source, identity],
      limit: 1,
    );
    if (rows.isNotEmpty) {
      final saved = CompanionAlbumItem.fromDb(rows.single);
      _check(saved);
      if (saved.originalContentSha256 != blob.originalSha256) {
        throw const IslandError('同一张岛上照片的内容发生了变化。');
      }
      return saved.id;
    }
    // A thumbnail collision cannot justify sending a different original.
    final existing = await txn.query(
      'companion_album_candidates',
      where: "content_sha256=? AND lifecycle_state IN ('saved','soft_deleted')",
      whereArgs: [blob.thumbnailSha256],
      limit: 1,
    );
    if (existing.isNotEmpty) {
      final saved = CompanionAlbumItem.fromDb(existing.single);
      _check(saved);
      if (saved.originalContentSha256 != blob.originalSha256) {
        throw const IslandError('岛上照片暂时无法与相册原图核对。');
      }
      if (saved.categorySource != 'user' && !tags.every(saved.tags.contains)) {
        await txn.update(
          'companion_album_candidates',
          {
            'user_tags_json': jsonEncode(
              normalizeAlbumTags([...saved.tags, ...tags]),
            ),
            'updated_at': at.millisecondsSinceEpoch,
          },
          where: 'id=?',
          whereArgs: [saved.id],
        );
      }
      return saved.id;
    }
    final now = at.millisecondsSinceEpoch;
    final localId = 'island-$identity';
    await txn.insert('companion_album_candidates', {
      'id': localId,
      'source_kind': source,
      'source_id': identity,
      'title': safeText(description, 100),
      'vision_summary': '岛上相册说明（未识图）· ${safeText(description)}',
      'vision_model': '',
      'ai_reason': '鱼缸岛相册中已完成的作品。',
      'category': tags.first,
      'user_tags_json': jsonEncode(normalizeAlbumTags(tags)),
      'category_source': 'fishbowl',
      'lifecycle_state': 'saved',
      'thumbnail_path': MediaBlobStorage.toReferencePath(blob.thumbnailPath),
      'content_sha256': blob.thumbnailSha256,
      'original_path': MediaBlobStorage.toReferencePath(blob.originalPath),
      'original_content_sha256': blob.originalSha256,
      'original_mime_type': blob.mimeType,
      'original_byte_size': blob.byteSize,
      'original_status': 'stored',
      'blob_id': blob.id,
      'width': blob.width,
      'height': blob.height,
      'created_at': now,
      'updated_at': now,
      'saved_at': now,
      'unread': 1,
    });
    if (await txn.rawUpdate(
          'UPDATE media_blobs SET album_ref_count=album_ref_count+1 WHERE id=?',
          [blob.id],
        ) !=
        1) {
      throw const IslandError('照片文件尚未保存。');
    }
    return localId;
  }

  Future<MessageAttachment> prepare(
    String albumId,
    String messageId,
    PendingMediaOwner pending, {
    Future<IslandChatPhoto> Function(String)? resolve,
  }) async {
    if (remote(albumId) || _sources.containsKey(albumId)) {
      final photo = _sources[albumId] ?? await resolve?.call(albumId);
      if (photo == null) throw const IslandError('这张岛照的分享已结束。');
      final bytes = await photo.load();
      final storage = MessageAttachmentStorage(db: db);
      final draft = await storage.prepareImageBytes(
        bytes: bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
        source: 'assistant_album_image:$albumId',
        mimeType: mime(bytes),
        previewFromOriginal: true,
      );
      final attachment = await storage.commitDraft(
        draft,
        messageId: messageId,
        pendingOwner: pending,
      );
      return attachment.copyWith(
        visionStatus: MessageAttachment.visionCompletedStatus,
        visionSummary: '岛上相册说明（未识图）· ${safeText(photo.description)}',
        visionModel: 'album_index',
        visionUpdatedAt: DateTime.now(),
      );
    }
    final rows = await (await db.database).query(
      'companion_album_candidates',
      where: 'id=?',
      whereArgs: [albumId],
      limit: 1,
    );
    if (rows.isEmpty) throw const IslandError('本机相册里找不到这张照片了。');
    final item = CompanionAlbumItem.fromDb(rows.single);
    _check(item);
    final file = await CompanionAlbumStorage(db: db).fileFor(item.originalPath);
    if (await MediaBlobStorage.contentSha256(file) !=
        item.originalContentSha256) {
      throw const IslandError('暂时核对不了照片原图。');
    }
    final ref = await MessageAttachmentStorage(db: db).referenceSharedImage(
      file,
      messageId: messageId,
      source: 'assistant_album_image:${item.id}',
      database: db,
      pendingOwner: pending,
    );
    return ref.copyWith(
      visionStatus: MessageAttachment.visionCompletedStatus,
      visionSummary: item.summary,
      visionModel: 'album_index',
      visionUpdatedAt: DateTime.now(),
    );
  }
}
