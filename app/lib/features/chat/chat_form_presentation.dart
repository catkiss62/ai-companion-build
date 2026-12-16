import '../../core/personality/playful_form_state.dart';

/// A form refresh can see the settled turn before the page receives its reply.
/// Keep the new heat immediately, but let the reply take over the portrait.
class ChatFormPresentation {
  PlayfulFormState _state = const PlayfulFormState();
  PlayfulFormState get state => _state;
  String? _pendingExitId;

  void update(PlayfulFormState next, {required String? activeReplyId}) {
    if (next.qForm ||
        next.manualRevision != _state.manualRevision ||
        next.lastAssistantTurn.isEmpty ||
        next.lastAssistantTurn != activeReplyId) {
      _pendingExitId = null;
    } else if (_state.qForm) {
      _pendingExitId = activeReplyId;
    }
    _state = next;
  }

  bool showSmall({
    required String? activeReplyId,
    required Set<String> knownMessageIds,
    required bool holdingReply,
  }) =>
      _state.qForm ||
      holdingReply ||
      (activeReplyId != null &&
          activeReplyId == _pendingExitId &&
          !knownMessageIds.contains(activeReplyId));
}
