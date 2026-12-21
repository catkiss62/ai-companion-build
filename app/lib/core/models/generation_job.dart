import 'dart:convert';

/// The author of one completed candidate. The job's model is still its
/// first-channel input, including when the user requests a fresh generation.
class GenerationReplySource {
  const GenerationReplySource({
    required this.model,
    required this.provider,
    required this.reason,
    this.thirdAttempted = false,
    this.thirdFailureCode = '',
    this.firstFallbackReason,
  });

  final String model, provider, reason, thirdFailureCode;
  final String? firstFallbackReason;
  final bool thirdAttempted;

  static String draftKey(String id) => 'generation_draft_source_v1:$id';

  String encode(String id) => jsonEncode(_fields(id));

  Map<String, Object?> _fields(String id) => {
    'jobId': id, 'model': model, 'provider': provider, 'reason': reason,
    'thirdAttempted': thirdAttempted, 'thirdFailureCode': thirdFailureCode,
    if (firstFallbackReason != null) 'firstFallbackReason': firstFallbackReason,
    'contentIncluded': false,
  };

  // Keep source IDs and versions beside the parked draft, never in the
  // route diagnostic. Some failed streams have text but no provider label.
  static String encodeDraft(String id, GenerationReplySource? source, String? worldBook) =>
      jsonEncode({
        if (source == null) 'jobId': id else ...source._fields(id),
        if (worldBook != null && worldBook.isNotEmpty) 'worldBookContext': worldBook,
      });

  static ({GenerationReplySource? source, String worldBookContextJson}) decodeDraft(
      String id, String? raw) {
    if (raw != null && raw.isNotEmpty) {
      try {
        final item = jsonDecode(raw);
        if (item is Map && item['jobId'] == id) {
          final book = item['worldBookContext'];
          return (source: _read(id, item), worldBookContextJson: book is String ? book : '');
        }
      } on FormatException { /* A legacy draft may have no metadata. */ }
    }
    return (source: null, worldBookContextJson: '');
  }

  static GenerationReplySource? decode(String id, String? raw) => decodeDraft(id, raw).source;

  static GenerationReplySource? _read(String id, Object? item) {
    try {
      if (item is! Map || item['jobId'] != id || item['model'] is! String ||
          (item['model'] as String).trim().isEmpty) return null;
      return GenerationReplySource(
        model: item['model'] as String,
        provider: item['provider'] as String,
        reason: item['reason'] as String,
        thirdAttempted: item['thirdAttempted'] == true,
        thirdFailureCode: item['thirdFailureCode'] as String? ?? '',
        firstFallbackReason: item['firstFallbackReason'] as String?,
      );
    } catch (_) {
      // Older or damaged metadata must not block the user's draft.
      return null;
    }
  }
}

class GenerationJob {
  // Fixed local reason. Never store an authentication response or a key.
  static const accessDenied = '第一通道认证或权限被拒绝。请检查密钥和模型权限，修正后保存第一通道或手动重试。';
  static const accessPaused = 'awaiting_first_channel_access';
  const GenerationJob({
    required this.id,
    required this.userMessageId,
    required this.assistantMessageId,
    required this.status,
    required this.attempts,
    required this.model,
    required this.reasoningEffort,
    required this.thinking,
    required this.partialReasoning,
    required this.partialContent,
    required this.runToken,
    required this.createdAt,
    required this.updatedAt,
    this.deepThinking = false,
    this.deviceId,
    this.startedAt,
    this.completedAt,
    this.lastCheckpointAt,
    this.nextRetryAt,
    this.lastError = '',
    this.resumeReason = '',
    this.formContextJson = '',
    this.assistantSourceRevision = 0,
  });

  final String id;
  final String userMessageId;
  final String assistantMessageId;
  final String status;
  final int attempts;
  final String model;
  final String reasoningEffort;
  final bool thinking;
  final bool deepThinking;
  final String partialReasoning;
  final String partialContent;
  final String runToken;
  final String? deviceId;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? startedAt;
  final DateTime? completedAt;
  final DateTime? lastCheckpointAt;
  final DateTime? nextRetryAt;
  final String lastError;
  final String resumeReason;
  final String formContextJson;
  final int assistantSourceRevision;

  bool get isTerminal =>
      status == 'completed' ||
      status == 'failed' ||
      status == 'cancelled' ||
      status == 'cancelled_by_user' ||
      status == 'interrupted';

  bool get isBlocking => !isTerminal;

  String get waitingStatusText => switch (status) {
    'retry_wait' => '回复中断，等待重试…',
    'pending' => attempts > 0 ? '正在恢复上次回复…' : '等待开始回复…',
    'failed' => '这次回复失败，请重试。',
    'awaiting_confirmation' => '回复已截断，请到主聊天页处理。',
    _ => '',
  };

  factory GenerationJob.fromDb(Map<String, Object?> row) => GenerationJob(
        id: row['id'] as String,
        assistantSourceRevision: (row['assistant_source_revision'] as num?)?.toInt() ?? 0,
        userMessageId: row['user_message_id'] as String,
        assistantMessageId: row['assistant_message_id'] as String,
        status: row['status'] as String? ?? 'pending',
        attempts: row['attempts'] as int? ?? 0,
        model: row['model'] as String? ?? '',
        reasoningEffort: row['reasoning_effort'] as String? ?? 'high',
        thinking: (row['thinking'] as int? ?? 1) != 0,
        deepThinking: (row['deep_thinking'] as int? ?? 0) == 1,
        partialReasoning: row['partial_reasoning'] as String? ?? '',
        partialContent: row['partial_content'] as String? ?? '',
        runToken: row['run_token'] as String? ?? '',
        deviceId: row['device_id'] as String?,
        createdAt: DateTime.fromMillisecondsSinceEpoch(row['created_at'] as int),
        updatedAt: DateTime.fromMillisecondsSinceEpoch(row['updated_at'] as int),
        startedAt: _date(row['started_at']),
        completedAt: _date(row['completed_at']),
        lastCheckpointAt: _date(row['last_checkpoint_at']),
        nextRetryAt: _date(row['next_retry_at']),
        lastError: row['last_error'] as String? ?? '',
        resumeReason: row['resume_reason'] as String? ?? '',
        formContextJson: row['form_context_json'] as String? ?? '',
      );

  static DateTime? _date(Object? value) {
    if (value is! int) return null;
    return DateTime.fromMillisecondsSinceEpoch(value);
  }
}

/// A local-only timeline fact produced when a reply is stopped or interrupted.
///
/// It is projected from generation_jobs rather than inserted into messages, so
/// it can be rendered by both chat surfaces without ever entering prompts,
/// memory extraction, summaries, or relationship learning.
class GenerationInterruption {
  const GenerationInterruption({
    required this.jobId,
    required this.createdAt,
    required this.reason,
    this.userContent = '',
  });

  final String jobId;
  final DateTime createdAt;
  final String reason;
  final String userContent;

  bool get hasDisplayOnlyUserContent => userContent.trim().isNotEmpty;

  String get notice => reason == 'cancelled_by_user'
      ? '已停止生成'
      : '这一轮对话已中断';
}

/// User-authored text retained only so it can be copied or re-edited after a
/// cancelled turn. Rows of this type are deliberately stored outside every
/// effective conversation table.
class InterruptedTurnDisplay {
  const InterruptedTurnDisplay({
    required this.id,
    required this.surface,
    required this.contextId,
    required this.sourceJobId,
    required this.sourceMessageId,
    required this.userContent,
    required this.createdAt,
    required this.interruptedAt,
  });

  final String id;
  final String surface;
  final String contextId;
  final String sourceJobId;
  final String sourceMessageId;
  final String userContent;
  final DateTime createdAt;
  final DateTime interruptedAt;

  factory InterruptedTurnDisplay.fromDb(Map<String, Object?> row) =>
      InterruptedTurnDisplay(
        id: row['id'] as String,
        surface: row['surface'] as String? ?? '',
        contextId: row['context_id'] as String? ?? '',
        sourceJobId: row['source_job_id'] as String? ?? '',
        sourceMessageId: row['source_message_id'] as String? ?? '',
        userContent: row['user_content'] as String? ?? '',
        createdAt: DateTime.fromMillisecondsSinceEpoch(
          (row['created_at'] as num).toInt(),
        ),
        interruptedAt: DateTime.fromMillisecondsSinceEpoch(
          (row['interrupted_at'] as num).toInt(),
        ),
      );
}
