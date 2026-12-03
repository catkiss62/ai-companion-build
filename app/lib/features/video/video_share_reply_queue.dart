import 'dart:async';

enum VideoReplyAttempt { finished, writerBusy, failed }

typedef _VideoAttempt = Future<VideoReplyAttempt> Function(
  bool Function() current,
);

/// One writer per share. A completed reading can replace a queued receipt, but
/// an already running writer gets to finish before the new stage starts.
class VideoShareReplyQueue {
  Timer? _timer;
  String? _job;
  int _generation = 0;
  int _failures = 0;
  bool _receipt = false;
  bool _running = false;
  _VideoAttempt? _attempt;
  void Function(String reason)? _onStop;
  void Function(String reason)? _inFlightStop;

  void cancel() {
    ++_generation;
    _timer?.cancel();
    _timer = null;
    _job = null;
    _attempt = null;
    _running = false;
    _onStop?.call('owner_changed');
    if (_inFlightStop != _onStop) _inFlightStop?.call('owner_changed');
    _onStop = null;
    _inFlightStop = null;
  }

  bool start({
    required String job,
    required bool receipt,
    required _VideoAttempt attempt,
    void Function(String reason)? onStop,
  }) {
    if (job != _job) {
      cancel();
      _job = job;
    } else {
      if (!_receipt || receipt) return false;
      if (!_running) _onStop?.call('reading_finished');
    }
    _receipt = receipt;
    _attempt = attempt;
    _onStop = onStop;
    _failures = 0;
    if (!_running) _schedule(Duration.zero);
    return true;
  }

  void _schedule(Duration delay) {
    _timer?.cancel();
    _timer = Timer(delay, _run);
  }

  Future<void> _run() async {
    final attempt = _attempt;
    if (attempt == null) return;
    final generation = _generation;
    final receipt = _receipt;
    bool current() => generation == _generation;
    _running = true;
    _inFlightStop = _onStop;
    VideoReplyAttempt result;
    try {
      result = await attempt(current);
    } catch (_) {
      result = VideoReplyAttempt.failed;
    }
    if (!current()) return;
    _running = false;
    final previousStop = _inFlightStop;
    _inFlightStop = null;
    if (receipt != _receipt) {
      if (result != VideoReplyAttempt.finished)
        previousStop?.call('reading_finished');
      _schedule(Duration.zero);
    } else if (result == VideoReplyAttempt.writerBusy) {
      _schedule(const Duration(seconds: 5));
    } else if (result == VideoReplyAttempt.failed && ++_failures < 3) {
      _schedule(Duration(seconds: _failures == 1 ? 6 : 15));
    } else {
      if (result == VideoReplyAttempt.failed)
        _onStop?.call('attempts_exhausted');
      _onStop = null;
      _attempt = null;
    }
  }
}
