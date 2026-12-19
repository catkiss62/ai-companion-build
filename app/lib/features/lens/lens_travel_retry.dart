/// Retain only the retry window, never the failed JPEG or its contact sheet.
class LensTravelRetry {
  Duration? _until;

  void arm(Duration began) => _until = began + const Duration(seconds: 60);
  void clear() => _until = null;

  Future<({Map<Object?, Object?>? data, bool retryable})> select(
    Map<Object?, Object?>? sample,
    Duration now,
    Future<Map<Object?, Object?>?> Function() takeLatest,
  ) async {
    final until = _until;
    clear();
    // A new scene takes precedence and has its own retry allowance.
    if (sample?['frame'] != null) return (data: sample, retryable: true);
    if (until != null && now < until) {
      // Native glance bypasses the scene-change gate, not the 2.2s age
      // check. The model still runs in travel mode and can stay silent.
      return (data: await takeLatest(), retryable: false);
    }
    return (data: sample, retryable: false);
  }
}
