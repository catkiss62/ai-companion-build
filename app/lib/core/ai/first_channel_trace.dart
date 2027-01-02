part of 'first_channel_route.dart';

/// One invocation of the common router. A retry within this invocation keeps
/// the request id. A business-level correction gets a new request id.
class FirstChannelTrace {
  FirstChannelTrace._(String lane, this._write)
      : _lane = _lanes.contains(lane) ? lane : 'other';

  static Future<void> Function(Map<String, Object?> row)? writer;
  static Future<void> Function(Map<String, Object?> row)? qwenWriter;
  final Future<void> Function(Map<String, Object?> row) _write;
  final String _lane;
  final String _request = const Uuid().v4();
  int _number = 0;
  String? _nextReason;

  // Never accept arbitrary function names, execution ids or endpoint strings.
  static const _lanes = {
    'cedar_background_plan', 'cedar_outcome', 'cedar_game_choice',
    'cedar_puzzle_question', 'cedar_room_dialogue', 'cedar_room_final_reply',
    'fishbowl_event_share', 'fishbowl_visit', 'fishbowl_agency',
    'fishbowl_chat_plan', 'fishbowl_recap', 'fishbowl_report',
    'fishbowl_photo_vision', 'valley_decision', 'valley_share', 'vision_valley',
    'valley_npc_reply', 'valley_npc_summary',
    'creative_build', 'creative_inspiration', 'creative_visual_review',
    'creative_illustration_planning', 'creative_completion_final',
    'agent_tool_planning', 'commission_final_reply', 'commission_research_planning',
    'final_reply', 'proactive_final_reply', 'memory_extraction', 'deep_reflection',
    'conversation_summary', 'companion_wish', 'nightly_dream', 'vision', 'video_asr',
    'qq_archive_memory', 'qq_vision', 'qq_group_address_boundary',
    'qq_group_reply', 'qq_group_expression_learning', 'qq_private_reply',
    'unclassified', 'other',
  };
  static const _tags = <String, Set<String>>{
    'lane': _lanes,
    'provider': {'m_plan', 'official', 'custom', 'qwen'},
    'stage': {'initial', 'correction', 'outcome', 'other'},
    'reason': {'initial','retry','fallback','quota','cooldown','pinned',
      'config_changed','disabled','tool_retry','json_retry'},
    'mode': {'stream','json','vision'},
    'outcome': {'ok','cancelled','suspended','timeout','network','early_eof',
      'interrupted','rejected','invalid_response','incomplete','tool_rejected','empty'},
  };
  static const _visionValues = {
    'vision_task': {'videoMinute','videoMerge','videoFinal','videoReview',
      'lensAsk','lensGlance','lensTravel','chatImage','chatDetail','image'},
    'vision_finish': {'length','stop','content_filter','tool_calls','missing','other'},
    'vision_failure': {'length','filtered','json','fields','envelope','stopped'},
  };

  static FirstChannelTrace? qwenTrace() {
    final write = qwenWriter;
    return write == null ? null : (FirstChannelTrace._('vision',write).._nextReason='initial');
  }

  static final _uuid = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$');

  /// Project again on export. A corrupt settings row must not turn into an
  /// arbitrary text field in the redacted report.
  static Map<String, Object?>? project(Map raw) {
    final out = <String, Object?>{};
    for (final entry in _tags.entries) {
      final value = raw[entry.key];
      if (value is! String || !entry.value.contains(value)) return null;
      out[entry.key] = value;
    }
    for (final key in ['request_id', 'game_step']) {
      final id = raw[key];
      if (id is String && id.length == 36 && _uuid.hasMatch(id)) out[key] = id;
    }
    for (final key in ['usage','after_output','adapted','thinking','user_message','tools','complete']) {
      if (raw[key] is bool) out[key] = raw[key];
    }
    const bounds = {'at': 9999999999999, 'attempt': 64, 'elapsed_ms': 86400000,
      'first_output_ms': 86400000, 'http': 599, 'code': 99999};
    for (final item in bounds.entries) {
      final n = raw[item.key];
      if (n is int && n >= 0 && n <= item.value) out[item.key] = n;
    }
    if (out['mode'] == 'vision') {
      for (final key in _visionValues.keys) {
        final value = raw[key];
        if (value is String && _visionValues[key]!.contains(value)) out[key] = value;
      }
      for (final key in ['input_tokens','output_tokens','max_tokens','minute']) {
        final n = raw[key];
        if (n is int && n >= 0 && n <= (key == 'minute' ? 29 : 10000000)) out[key] = n;
      }
    }
    if (!out.containsKey('request_id') || !out.containsKey('at') ||
        !out.containsKey('attempt')) return null;
    return out;
  }

  /// Called at the transport boundary, after validation. No prompt, model
  /// name, secret, tool arguments or response body enters this object.
  FirstChannelAttempt begin({
    required bool plan, required bool official, required String mode,
    bool adapted = false, bool correction = false, bool thinking = false,
    bool userMessage = false, bool tools = false, String? gameStep,
  }) {
    final reason = _nextReason ?? (mode == 'stream' ? 'tool_retry' : 'json_retry');
    _nextReason = null;
    return FirstChannelAttempt._(_write, {
      'at': DateTime.now().millisecondsSinceEpoch,
      'request_id': _request, 'attempt': ++_number, 'lane': _lane,
      'provider': plan ? 'm_plan' : official ? 'official' : 'custom',
      'mode': mode, 'reason': reason, 'adapted': adapted,
      'stage': _lane == 'cedar_background_plan' ? (correction ? 'correction' : 'initial')
          : _lane == 'cedar_outcome' ? 'outcome' : 'other',
      if (_lane == 'cedar_background_plan' && gameStep != null) 'game_step': gameStep,
      'thinking': thinking, 'user_message': userMessage, 'tools': tools,
      'after_output': false, 'usage': false, 'complete': false,
    });
  }
}

class FirstChannelAttempt {
  FirstChannelAttempt._(this._write, this._row);
  final Future<void> Function(Map<String, Object?> row) _write;
  final Map<String, Object?> _row;
  final Stopwatch _clock = Stopwatch()..start();
  bool _closed = false;

  void vision(String task, Object? limit, int? minute, {bool qwen=false}) {
    _row['vision_task'] = task;
    _row['max_tokens'] = limit;
    if (minute != null) _row['minute'] = minute;
    if (qwen) _row['provider'] = 'qwen';
  }
  void visionFinish(String reason) => _row['vision_finish'] = reason;
  void visionFailure(String reason) => _row['vision_failure'] = reason;
  void status(int value) => _row['http'] = value;
  void usage(Object? value) {
    if (value is! Map) return;
    bool valid(Object? n) => n is num && n.isFinite && n >= 0 && n == n.truncateToDouble();
    if (valid(value['prompt_tokens'] ?? value['input_tokens']) &&
        valid(value['completion_tokens'] ?? value['output_tokens'])) {
      _row['usage'] = true;
      if (_row['mode']=='vision') {
        _row['input_tokens'] = ((value['prompt_tokens'] ?? value['input_tokens']) as num).toInt();
        _row['output_tokens'] = ((value['completion_tokens'] ?? value['output_tokens']) as num).toInt();
      }
    }
  }

  void output() {
    _row['after_output'] = true;
    _row['first_output_ms'] ??= _clock.elapsedMilliseconds;
  }

  void complete() {
    if (_row['outcome'] != 'incomplete') _row['complete'] = true;
  }
  void truncated() {
    _row['outcome'] = 'incomplete';
    _row['complete'] = false;
  }

  void failed(Object error, {bool cancelled = false, bool suspended = false,
      bool empty = false, bool incomplete = false}) {
    // A finish_reason can precede a provider error in the same response.
    _row['complete'] = false;
    if (error is FirstChannelFailure) {
      status(error.status);
      if (error.structuredCode && error.code != 0) _row['code'] = error.code;
    }
    _row['outcome'] = cancelled || error is GenerationCancelledByUserException ? 'cancelled'
        : suspended || error is GenerationSuspendedByRuntimeGateException ? 'suspended'
        : error is TimeoutException ? 'timeout'
        : error is _EarlyDisconnect ? 'early_eof'
        : error is PlanOptionalToolRejected ? 'tool_rejected'
        : error is FirstChannelFailure || ((_row['http'] as int?) ?? 0) >= 400 ? 'rejected'
        : FirstChannelSession._network(error) ? 'network'
        : empty ? 'empty' : incomplete ? 'incomplete' : 'invalid_response';
  }

  void finish({bool cancelled = false, bool suspended = false}) {
    if (_closed) return;
    _closed = true;
    _row['elapsed_ms'] = _clock.elapsedMilliseconds;
    _row['outcome'] ??= cancelled ? 'cancelled' : suspended ? 'suspended'
        : ((_row['http'] as int?) ?? 0) >= 400 ? 'rejected'
        : _row['complete'] == true && _row['after_output'] == true ? 'ok'
        : _row['after_output'] == true ? 'interrupted' : 'early_eof';
    // A failed or slow diagnostic must never consume the caller's retry
    // budget, change a response, or initiate an additional paid request.
    try {
      final row = FirstChannelTrace.project(_row);
      if (row != null) unawaited(_write(row).catchError((Object _) {}));
    } catch (_) {}
  }
}
