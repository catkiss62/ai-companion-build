import 'package:uuid/uuid.dart';

class SingingJob {
  const SingingJob({
    required this.id,
    required this.requestId,
    required this.title,
    required this.aCappella,
    required this.createdAt,
    required this.scope,
    required this.attempt,
    this.executionIdentity = const {},
    this.requestedArtist = '',
    this.sourceLink = '',
    this.selectedTitle = '',
    this.selectedArtist = '',
    this.selectedLink = '',
    this.allowMuxed = false,
    this.localChoices = const [],
    this.notifyChat = false,
    this.modelIdentity = '',
    this.modelName = '',
    this.replayOnly = false,
    this.forceNew = false,
    this.status = 'queued',
    this.stage = '等待开始',
    this.progress = 0,
    this.error = '',
    this.outputPath = '',
    this.sourceTitle = '',
    this.artist = '',
    this.provider = '',
    this.pageUrl = '',
    this.isPreview = false,
    this.durationMs = 0,
  });

  final String id, requestId, title, scope, attempt;
  final Map<String, String> executionIdentity;
  final String requestedArtist,
      sourceLink,
      selectedTitle,
      selectedArtist,
      selectedLink,
      modelIdentity,
      modelName;
  final List<String> localChoices;
  final bool allowMuxed, notifyChat, replayOnly, forceNew;
  final String status,
      stage,
      error,
      outputPath,
      sourceTitle,
      artist,
      provider,
      pageUrl;
  final bool aCappella, isPreview;
  final double progress;
  final int createdAt, durationMs;
  String get displayTitle => sourceTitle.isEmpty ? title : sourceTitle;
  bool get active => status == 'running' || status == 'queued';
  bool get canRetry =>
      !replayOnly &&
      localChoices.isEmpty &&
      const {'cancelled', 'failed', 'interrupted'}.contains(status);
  bool get playable => status == 'completed' && outputPath.isNotEmpty;

  static String idForRequest(String requestId) => const Uuid().v5(
    Namespace.url.value,
    'ai-companion/singing/v1/$requestId',
  );

  static final _uuid = RegExp(r'^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$');

  // A backup can come from another device. Rebuild all local paths from checked
  // IDs rather than following a path embedded in a backup.
  static SingingJob? fromMap(Map<String, dynamic> m, String songsPath) {
    final id = m['id'], attempt = m['attempt'], request = m['requestId'];
    if (id is! String ||
        attempt is! String ||
        request is! String ||
        !_uuid.hasMatch(attempt) ||
        id != idForRequest(request) ||
        m['title'] is! String ||
        m['createdAt'] is! int ||
        !{
          'queued',
          'running',
          'completed',
          'cancelled',
          'failed',
          'interrupted',
          'awaiting_confirmation',
          'unavailable',
        }.contains(m['status'])) {
      return null;
    }
    final done = m['status'] == 'completed';
    return SingingJob(
      id: id,
      attempt: attempt,
      requestId: request,
      title: m['title'],
      createdAt: m['createdAt'],
      scope: m['scope'] as String? ?? '',
      executionIdentity: m['executionIdentity'] == null
          ? const {}
          : Map<String, String>.from(m['executionIdentity'] as Map),
      requestedArtist: m['requestedArtist'] as String? ?? '',
      sourceLink: m['sourceLink'] as String? ?? '',
      selectedTitle: m['selectedTitle'] as String? ?? '',
      selectedArtist: m['selectedArtist'] as String? ?? '',
      selectedLink: m['selectedLink'] as String? ?? '',
      modelIdentity: m['modelIdentity'] as String? ?? '',
      modelName: m['modelName'] as String? ?? '',
      localChoices: (m['localChoices'] as List? ?? const [])
          .whereType<String>()
          .toList(),
      notifyChat: m['notifyChat'] == true,
      allowMuxed: m['allowMuxed'] == true,
      replayOnly: m['replayOnly'] == true,
      forceNew: m['forceNew'] == true,
      status: m['status'],
      stage: m['stage'] as String? ?? '',
      progress: (m['progress'] as num?)?.toDouble() ?? 0,
      error: m['error'] as String? ?? '',
      aCappella: m['aCappella'] == true,
      sourceTitle: m['sourceTitle'] as String? ?? '',
      artist: m['artist'] as String? ?? '',
      provider: m['provider'] as String? ?? '',
      pageUrl: m['pageUrl'] as String? ?? '',
      isPreview: m['isPreview'] == true,
      durationMs: m['durationMs'] as int? ?? 0,
      outputPath: done && songsPath.isNotEmpty
          ? '$songsPath/$id.$attempt.wav'
          : '',
    );
  }

  Map<String, Object?> toMap() => {
    'id': id,
    'requestId': requestId,
    'title': title,
    'aCappella': aCappella,
    'createdAt': createdAt,
    'attempt': attempt,
    'scope': scope,
    if (executionIdentity.isNotEmpty) 'executionIdentity': executionIdentity,
    if (requestedArtist.isNotEmpty) 'requestedArtist': requestedArtist,
    if (sourceLink.isNotEmpty) 'sourceLink': sourceLink,
    if (selectedTitle.isNotEmpty) 'selectedTitle': selectedTitle,
    if (selectedArtist.isNotEmpty) 'selectedArtist': selectedArtist,
    if (selectedLink.isNotEmpty) 'selectedLink': selectedLink,
    if (modelIdentity.isNotEmpty) 'modelIdentity': modelIdentity,
    if (modelName.isNotEmpty) 'modelName': modelName,
    if (localChoices.isNotEmpty) 'localChoices': localChoices,
    if (notifyChat) 'notifyChat': true,
    if (allowMuxed) 'allowMuxed': true,
    if (replayOnly) 'replayOnly': true,
    if (forceNew) 'forceNew': true,
    'status': status,
    'stage': stage,
    'progress': progress,
    'error': error,
    'sourceTitle': sourceTitle,
    'artist': artist,
    'provider': provider,
    'pageUrl': pageUrl,
    'isPreview': isPreview,
    'durationMs': durationMs,
  };

  SingingJob update({
    String? scope,
    String? selectedTitle,
    String? selectedArtist,
    String? selectedLink,
    String? modelIdentity,
    String? modelName,
    bool? allowMuxed,
    bool? notifyChat,
    List<String>? localChoices,
    String? attempt,
    Map<String, String>? executionIdentity,
    String? status,
    String? stage,
    double? progress,
    String? error,
    String? outputPath,
    String? sourceTitle,
    String? artist,
    String? provider,
    String? pageUrl,
    bool? isPreview,
    int? durationMs,
  }) => SingingJob(
    id: id,
    requestId: requestId,
    requestedArtist: requestedArtist,
    sourceLink: sourceLink,
    selectedTitle: selectedTitle ?? this.selectedTitle,
    selectedArtist: selectedArtist ?? this.selectedArtist,
    selectedLink: selectedLink ?? this.selectedLink,
    modelIdentity: modelIdentity ?? this.modelIdentity,
    modelName: modelName ?? this.modelName,
    localChoices: localChoices ?? this.localChoices,
    allowMuxed: allowMuxed ?? this.allowMuxed,
    replayOnly: replayOnly,
    notifyChat: notifyChat ?? this.notifyChat,
    forceNew: forceNew,
    title: title,
    aCappella: aCappella,
    createdAt: createdAt,
    scope: scope ?? this.scope,
    attempt: attempt ?? this.attempt,
    executionIdentity: executionIdentity ?? this.executionIdentity,
    status: status ?? this.status,
    stage: stage ?? this.stage,
    progress: progress ?? this.progress,
    error: error ?? this.error,
    outputPath: outputPath ?? this.outputPath,
    sourceTitle: sourceTitle ?? this.sourceTitle,
    artist: artist ?? this.artist,
    provider: provider ?? this.provider,
    pageUrl: pageUrl ?? this.pageUrl,
    isPreview: isPreview ?? this.isPreview,
    durationMs: durationMs ?? this.durationMs,
  );
}
