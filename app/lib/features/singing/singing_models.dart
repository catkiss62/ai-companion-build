import 'package:uuid/uuid.dart';

import 'singing_request.dart';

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
    this.outputSha256 = '',
    this.previouslyUploaded = false,
    this.sourceTitle = '',
    this.recordingTitle = '',
    this.artist = '',
    this.provider = '',
    this.pageUrl = '',
    this.isPreview = false,
    this.segmentMode = 'full',
    this.segmentStartMs = 0,
    this.segmentEndMs = 0,
    this.pitchMode = 'original',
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
      outputSha256,
      sourceTitle,
      recordingTitle,
      artist,
      provider,
      pageUrl;
  // Read-only hint for a missing take in a legacy archive. It grants no
  // access, never makes a take playable, and is not written to new records.
  final bool previouslyUploaded;
  final bool aCappella, isPreview;
  final double progress;
  final int createdAt, durationMs, segmentStartMs, segmentEndMs;
  final String segmentMode, pitchMode;
  String get segmentLabel {
    final times = segmentEndMs > segmentStartMs
        ? '${formatSingingTime(segmentStartMs)}–${formatSingingTime(segmentEndMs)}'
        : '';
    if (isPreview && segmentMode == 'full') return '试听片段';
    return switch (segmentMode) {
      'chorus' => times.isEmpty ? '副歌' : '副歌 $times',
      'custom' => '自选 $times',
      _ => '整首',
    };
  }

  static int? semitonesFor(Object? mode) {
    if (mode == 'original') return 0;
    if (mode == 'octave') return 12;
    if (mode is! String || !RegExp(r'^shift:-?[1-8]$').hasMatch(mode)) return null;
    return int.parse(mode.substring(6));
  }

  static bool isGroupApproval(String id) => id.startsWith('qq-song-approval-');
  bool get isPitchEdit => requestId.startsWith('retune:');
  int get semitones => semitonesFor(pitchMode)!;
  String get pitchLabel => pitchMode == 'octave' ? '人声升八度'
      : semitones == 0 ? '原调' : '${semitones > 0 ? "+" : ""}$semitones 半音';
  String get versionTitle => pitchMode.startsWith('shift:') ? '《$displayTitle》$pitchLabel' : displayTitle;
  // A chorus request refers to the chorus as located by the renderer. Its
  // actual bounds are saved after detection, while custom bounds are exact.
  bool matchesSegment(String mode, int start, int end) =>
      segmentMode == mode &&
      (mode != 'custom' || segmentStartMs == start && segmentEndMs == end);
  String get displayTitle => recordingTitle.isNotEmpty
      ? recordingTitle
      : sourceTitle.isEmpty
      ? title
      : sourceTitle;

  Iterable<String> get catalogTitles sync* {
    if (recordingTitle.isNotEmpty) yield recordingTitle;
    if (sourceTitle.isNotEmpty) yield sourceTitle;
    if (selectedTitle.isNotEmpty) yield selectedTitle;
    if (selectedTitle.isEmpty && sourceLink.isEmpty) yield title;
  }

  bool get active => status == 'running' || status == 'queued';
  bool get canRetry =>
      !replayOnly &&
      localChoices.isEmpty &&
      (const {'cancelled', 'failed', 'interrupted'}.contains(status) ||
          (status == 'completed' && !playable && !hasRecordingKey));
  bool get hasRecordingKey => status == 'completed' &&
      RegExp(r'^[0-9a-f]{64}$').hasMatch(outputSha256);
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
          'awaiting_segment',
          'unavailable',
        }.contains(m['status'])) {
      return null;
    }
    final segment = m['segmentMode'] ?? 'full',
        pitch = m['pitchMode'] ?? 'original';
    final start = m['segmentStartMs'] ?? 0, end = m['segmentEndMs'] ?? 0;
    if (!const {'full', 'chorus', 'custom'}.contains(segment) ||
        pitch is! String || semitonesFor(pitch) == null ||
        start is! int ||
        end is! int ||
        start < 0 ||
        end < 0 ||
        (segment == 'full' && (start != 0 || end != 0)) ||
        ((segment == 'custom' || end != 0 || start != 0) && end <= start)) {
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
      recordingTitle: m['recordingTitle'] as String? ?? '',
      sourceTitle: m['sourceTitle'] as String? ?? '',
      artist: m['artist'] as String? ?? '',
      provider: m['provider'] as String? ?? '',
      pageUrl: m['pageUrl'] as String? ?? '',
      segmentMode: segment,
      segmentStartMs: start,
      segmentEndMs: end,
      pitchMode: pitch,
      isPreview: m['isPreview'] == true,
      durationMs: m['durationMs'] as int? ?? 0,
      outputPath: done && songsPath.isNotEmpty
          ? '$songsPath/$id.$attempt.wav'
          : '',
      outputSha256: done ? m['outputSha256'] as String? ?? '' : '',
      previouslyUploaded: done && m['outputSha256'] is String &&
          RegExp(r'^[0-9a-f]{64}$').hasMatch(m['outputSha256'] as String) &&
          m['cloudSha256'] == m['outputSha256'],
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
    if (status == 'completed' && outputSha256.isNotEmpty)
      'outputSha256': outputSha256,
    'stage': stage,
    'progress': progress,
    'error': error,
    if (recordingTitle.isNotEmpty) 'recordingTitle': recordingTitle,
    'sourceTitle': sourceTitle,
    'artist': artist,
    'provider': provider,
    'pageUrl': pageUrl,
    'segmentMode': segmentMode,
    'segmentStartMs': segmentStartMs,
    'segmentEndMs': segmentEndMs,
    'pitchMode': pitchMode,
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
    String? outputSha256,
    String? sourceTitle,
    String? recordingTitle,
    String? artist,
    String? provider,
    String? pageUrl,
    String? segmentMode,
    int? segmentStartMs,
    int? segmentEndMs,
    String? pitchMode,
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
    previouslyUploaded: previouslyUploaded &&
        (attempt == null || attempt == this.attempt) &&
        (outputSha256 == null || outputSha256 == this.outputSha256),
    outputSha256: outputSha256 ??
        (attempt == null || attempt == this.attempt ? this.outputSha256 : ''),
    recordingTitle: recordingTitle ?? this.recordingTitle,
    sourceTitle: sourceTitle ?? this.sourceTitle,
    artist: artist ?? this.artist,
    provider: provider ?? this.provider,
    pageUrl: pageUrl ?? this.pageUrl,
    segmentMode: segmentMode ?? this.segmentMode,
    segmentStartMs: segmentStartMs ?? this.segmentStartMs,
    segmentEndMs: segmentEndMs ?? this.segmentEndMs,
    pitchMode: pitchMode ?? this.pitchMode,
    isPreview: isPreview ?? this.isPreview,
    durationMs: durationMs ?? this.durationMs,
  );
}
