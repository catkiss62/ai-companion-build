import 'dart:convert';

/// Private chat uploads and web results qualify only after an actual save.
/// The independent Fish Archive collection is a public website, not island media.
const companionAlbumLibrarySources = <String>{
  'user_message', 'public_web', 'user_requested_web', 'fisharchive',
};

/// Only an explicit choice for this image overrides the normal album policy.
enum ChatImageAlbumChoice {
  skip,
  save,
  preference;

  static final _action = RegExp(
    r'保存|收藏|(?:收|放|加)(?:进|到|入)相册|'
    r'存(?=下|到|进|入|起来|一下|着|这|第|图|照片|相册|吗|过|了|吧|呀|$)',
  );
  static final _negative = RegExp(
    r'不$|不要|不用|不必|不准|不许|不需要|不想|不得|不允许|(?:^|[^能])不能|(?:^|[^特分])别|勿|禁止|无需',
  );
  static final _ordinal = RegExp(
    r'第([0-9]+|[一二三四五六七八九十])(?=张|幅|个|图)|图([0-9]+|[一二三四五六七八九十])',
  );
  static final _question = RegExp(
    r'存过|收藏过|收过|了[吗没]|有没有|是否|之前|以前|上次',
  );
  static final _bareRequest = RegExp(
    r'^(?:请|你|帮我|给我|都|只|也|先|可以|能不能)*'
    r'(?:保存|收藏|存)(?:一下|起来|下来|下|着|吧|吗|呀)*$',
  );

  /// [number] is one-based in the original message, including failed siblings.
  static ChatImageAlbumChoice forCaption(
    String caption, {
    int number = 1,
    int total = 1,
  }) {
    final text = caption.replaceAll('\n', '，').replaceAll(RegExp(r'\s+'), '');
    // An individual observation cannot select a winner across images.
    if (total > 1 && RegExp(r'(?:挑|选|最喜欢|最好看).{0,8}一张').hasMatch(text)) {
      return skip;
    }
    var choice = preference;
    for (final part in text.split(RegExp(r'[，,。！？!?；;]'))) {
      final action = _action.firstMatch(part);
      if (action == null) {
        if (RegExp(r'仅供阅读|只看不留|只发给我').hasMatch(part)) return skip;
        continue;
      }
      final targets = _ordinal.allMatches(part).map((match) {
        final value = (match[1] ?? match[2])!;
        return int.tryParse(value) ?? '零一二三四五六七八九十'.indexOf(value);
      }).toSet();
      final applies = targets.isEmpty || targets.contains(number);
      final prefix = part.substring(0, action.start);
      if (_negative.hasMatch(prefix) || _question.hasMatch(part)) {
        if (applies) return skip;
        continue;
      }
      if (targets.isNotEmpty && !applies) {
        if (choice != save) choice = skip;
      } else if (targets.isNotEmpty ||
          RegExp(r'这张|图片|照片|相册|张图').hasMatch(part) ||
          _bareRequest.hasMatch(part)) {
        choice = save;
      }
    }
    return choice;
  }
}

class CompanionAlbumItem {
  const CompanionAlbumItem({
    required this.id,
    required this.sourceKind,
    required this.sourceId,
    required this.sourceUrl,
    required this.sourceDomain,
    required this.title,
    required this.summary,
    required this.reason,
    required this.category,
    this.tags = const <String>['other'],
    required this.nsfw,
    required this.thumbnailPath,
    this.originalPath = '',
    this.originalContentSha256 = '',
    this.originalMimeType = '',
    this.originalByteSize = 0,
    this.originalStatus = 'missing',
    required this.contentSha256,
    required this.visualFingerprint,
    required this.perceptualHash,
    required this.visionModel,
    required this.width,
    required this.height,
    required this.lifecycle,
    required this.feedback,
    required this.comment,
    required this.categorySource,
    required this.createdAt,
    required this.savedAt,
    required this.deleteAfter,
    required this.unread,
    this.blobId = '',
  });

  static const String candidate = 'candidate';
  static const String recognized = 'recognized';
  static const String saved = 'saved';
  static const String rejected = 'rejected';
  static const String expired = 'expired';
  static const String softDeleted = 'soft_deleted';
  static const String deleted = 'deleted';

  final String id;
  final String sourceKind;
  final String sourceId;
  final String sourceUrl;
  final String sourceDomain;
  final String title;
  final String summary;
  final String reason;
  final String category;
  final List<String> tags;
  final bool nsfw;
  final String thumbnailPath;
  final String originalPath;
  final String originalContentSha256;
  final String originalMimeType;
  final int originalByteSize;
  final String originalStatus;
  final String contentSha256;
  final String visualFingerprint;
  final String perceptualHash;
  final String visionModel;
  final int width;
  final int height;
  final String lifecycle;
  final String feedback;
  final String comment;
  final String categorySource;
  final DateTime createdAt;
  final DateTime? savedAt;
  final DateTime? deleteAfter;
  final bool unread;
  final String blobId;

  bool get isVisible => lifecycle == saved || lifecycle == softDeleted;
  bool get isPendingDelete => lifecycle == softDeleted;
  bool get hasOriginal => originalStatus == 'stored' && originalPath.isNotEmpty;

  factory CompanionAlbumItem.fromDb(Map<String, Object?> row) {
    DateTime? date(String key) {
      final value = (row[key] as num?)?.toInt();
      return value == null || value <= 0
          ? null
          : DateTime.fromMillisecondsSinceEpoch(value);
    }

    return CompanionAlbumItem(
      id: row['id'] as String? ?? '',
      sourceKind: row['source_kind'] as String? ?? '',
      sourceId: row['source_id'] as String? ?? '',
      sourceUrl: row['source_url'] as String? ?? '',
      sourceDomain: row['source_domain'] as String? ?? '',
      title: row['title'] as String? ?? '',
      summary: row['vision_summary'] as String? ?? '',
      reason: row['ai_reason'] as String? ?? '',
      category: row['category'] == 'fishbowl'
          ? _decodeAlbumTags(row['user_tags_json'], fallback: 'other').first
          : row['category'] as String? ?? 'other',
      tags: _decodeAlbumTags(
        row['user_tags_json'],
        fallback: row['category'] as String? ?? 'other',
      ),
      nsfw: row['nsfw'] == 1,
      thumbnailPath: row['thumbnail_path'] as String? ?? '',
      originalPath: row['original_path'] as String? ?? '',
      originalContentSha256:
          row['original_content_sha256'] as String? ?? '',
      originalMimeType: row['original_mime_type'] as String? ?? '',
      originalByteSize: (row['original_byte_size'] as num?)?.toInt() ?? 0,
      originalStatus: row['original_status'] as String? ?? 'missing',
      contentSha256: row['content_sha256'] as String? ?? '',
      visualFingerprint: row['visual_fingerprint'] as String? ?? '',
      perceptualHash: row['perceptual_hash'] as String? ?? '',
      visionModel: row['vision_model'] as String? ?? '',
      width: (row['width'] as num?)?.toInt() ?? 0,
      height: (row['height'] as num?)?.toInt() ?? 0,
      lifecycle: row['lifecycle_state'] as String? ?? candidate,
      feedback: row['user_feedback'] as String? ?? 'neutral',
      comment: row['user_comment'] as String? ?? '',
      categorySource: row['category_source'] as String? ?? 'ai',
      createdAt: date('created_at') ?? DateTime.fromMillisecondsSinceEpoch(0),
      savedAt: date('saved_at'),
      deleteAfter: date('delete_after'),
      unread: row['unread'] == 1,
      blobId: row['blob_id'] as String? ?? '',
    );
  }

  static List<String> _decodeAlbumTags(Object? raw, {required String fallback}) {
    try {
      final decoded = jsonDecode(raw?.toString() ?? '[]');
      if (decoded is List && decoded.isNotEmpty) {
        final normalized = normalizeAlbumTags(
          decoded.map((value) => value.toString()),
        );
        if (normalized.isNotEmpty) return normalized;
      }
    } catch (_) {}
    return normalizeAlbumTags(<String>[fallback]);
  }
}

const Set<String> companionAlbumTagKeys = <String>{
  'memory',
  'self_image',
  'anime',
  'landscape',
  'sticker',
  'generated',
  'diary',
  'other',
};

List<String> normalizeAlbumTags(Iterable<String> values) {
  final tags = <String>{
    for (final value in values)
      if (companionAlbumTagKeys.contains(value.trim())) value.trim(),
  };
  if (tags.length > 1) tags.remove('other');
  if (tags.isEmpty) tags.add('other');
  return companionAlbumTagKeys.where(tags.contains).toList(growable: false);
}

class CompanionBrowserVisit {
  const CompanionBrowserVisit({
    required this.id,
    required this.title,
    required this.summary,
    required this.url,
    required this.domain,
    required this.provider,
    required this.discoveredAt,
    required this.actionRunId,
    this.readState = 'legacy_unverified',
    this.semanticState = 'legacy_unverified',
    this.keyPoints = const <String>[],
    this.topicTags = const <String>[],
    this.readAt,
    this.searchQuery = '',
    this.origin = 'unknown',
  });

  final String id;
  final String title;
  final String summary;
  final String url;
  final String domain;
  final String provider;
  final DateTime discoveredAt;
  final String actionRunId;
  final String readState;
  final String semanticState;
  final List<String> keyPoints;
  final List<String> topicTags;
  final DateTime? readAt;
  final String searchQuery;
  final String origin;

  bool get isLegacyUnverified => readState == 'legacy_unverified';

  factory CompanionBrowserVisit.fromDb(Map<String, Object?> row) {
    List<String> decodeStrings(Object? raw) {
      try {
        final value = jsonDecode(raw?.toString() ?? '[]');
        return value is List
            ? value.map((item) => item.toString()).toList(growable: false)
            : const <String>[];
      } catch (_) {
        return const <String>[];
      }
    }

    final rawReadAt = (row['read_at'] as num?)?.toInt();
    return CompanionBrowserVisit(
        id: row['id'] as String? ?? '',
        title: row['title'] as String? ?? '',
        summary: row['summary'] as String? ?? '',
        url: row['url'] as String? ?? '',
        domain: row['source_domain'] as String? ?? '',
        provider: row['provider'] as String? ?? '',
        discoveredAt: DateTime.fromMillisecondsSinceEpoch(
          (row['discovered_at'] as num?)?.toInt() ?? 0,
        ),
        actionRunId: row['action_run_id'] as String? ?? '',
        readState: row['read_state'] as String? ?? 'legacy_unverified',
        semanticState:
            row['semantic_state'] as String? ?? 'legacy_unverified',
        keyPoints: decodeStrings(row['key_points_json']),
        topicTags: decodeStrings(row['topic_tags_json']),
        readAt: rawReadAt == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(rawReadAt),
        searchQuery: row['search_query'] as String? ?? '',
        origin: row['origin'] as String? ?? 'unknown',
      );
  }
}
