import 'island_service.dart';

/// Request-scoped: never carry an enabled fish over to another turn or restore.
/// Resolve only if a source marked by IslandStories is actually in the pool.
class IslandRecallScope {
  IslandRecallScope({
    required String mode,
    String ownerText = '',
    IslandService? service,
  }) : _service = service,
       _history =
           (mode == 'userTurn' || mode == 'explicitRecall') &&
           _isHistoryRequest(ownerText);

  final IslandService? _service;
  final bool _history;
  bool _resolved = false;
  bool get pending => !_resolved;
  String? _prefix;

  static bool _isHistoryRequest(String text) {
    if (!RegExp(r'鱼缸岛|鲸鱼岛').hasMatch(text) ||
        RegExp(r'别提|不要提|不想听|别说|不用查|别查|别回忆|不用回忆').hasMatch(text)) {
      return false;
    }
    return RegExp(
      r'还记得|回忆|以前|过去|之前|上次|那天|去年|昨天|前天|曾经|历史|那次|上周|上个月|那时候|[0-9]+月[0-9]+[日号]',
    ).hasMatch(text);
  }

  Future<void> resolveSources(Iterable<String> sources) async {
    if (pending && sources.any((source) => source.startsWith('fishbowl:'))) {
      await resolve();
    }
  }

  Future<void> resolveFor(Iterable<Map<String, Object?>> rows) =>
      resolveSources(rows.map((row) => row['source'] as String? ?? ''));

  Future<void> resolve() async {
    if (_resolved) return;
    _resolved = true;
    try {
      final fish = await (_service ?? IslandService.instance).recallFish(
        allowHistory: _history,
      );
      if (fish != null) _prefix = 'fishbowl:$fish:';
    } catch (_) {
      // A locked credential store must not make unrelated chat unusable.
    }
  }

  bool allows(String source) =>
      !source.startsWith('fishbowl:') ||
      (_prefix != null && source.startsWith(_prefix!));
}
