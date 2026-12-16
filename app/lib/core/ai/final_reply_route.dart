import 'third_channel_event.dart';

/// Per visible generation, including any semantic correction. A grounding
/// rejection is not a transport failure and never switches the provider.
class FinalReplyRoute {
  FinalReplyRoute({required this.secondChannelEnabled, this.onThirdDiagnostic});
  final void Function(ThirdChannelEvent)? onThirdDiagnostic;
  String currentProvider = '';
  String? firstModelName;
  String? firstFallbackReason;
  bool thirdAttempted = false;
  String thirdFailureCode = '';
  final bool secondChannelEnabled;
  Object? _failure;
  Object? _thirdFailure;
  String thirdModelName = '';
  bool usedThirdChannel = false;
  bool thirdChannelIncomplete = false;
  bool get thirdChannelAvailable => _thirdFailure == null;
  Object? get thirdChannelFailure => _thirdFailure;
  void recordThirdFailure(Object error, {String code = 'unknown'}) {
    _thirdFailure = error; usedThirdChannel = false; thirdFailureCode = ThirdChannelEvent.safeCode(code);
  }
  bool get useSecondChannel => secondChannelEnabled && _failure == null;
  void recordFailure(Object error) { _failure = error; }

  /// Relay APIs may turn system-only messages into an empty contents array.
  /// This is an internal task envelope, never persisted as a real user turn.
  static List<Map<String, Object?>> prepareMessages(
      List<Map<String, Object?>> messages) {
    if (messages.any((m) => m['role'] == 'user')) return messages;
    return [
      ...messages,
      const {
        'role': 'user',
        'content': '【内部表达任务；不是真实用户发言】依据前述事实、事件和表达要求生成本次正文。'
            '这条任务封装不代表用户刚刚说话、提问或在线。',
      },
    ];
  }
}
