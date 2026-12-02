import 'dart:async';

enum VideoReplyAttempt { finished, writerBusy, failed }

/// A held writer lease does not consume a model attempt. Replacing a receipt
/// with the completed reading invalidates its timer and any in-flight request.
class VideoShareReplyQueue {
  Timer? _timer;
  int _generation = 0;

  void cancel() {
    ++_generation;
    _timer?.cancel();
    _timer = null;
  }

  void start({
    required bool receipt,
    required Future<VideoReplyAttempt> Function(bool Function() current)
    attempt,
  }) {
    cancel();
    final generation = _generation;
    var failures = 0;
    bool current() => generation == _generation;
    void schedule(Duration delay) {
      if (!current()) return;
      _timer = Timer(delay, () async {
        if (!current()) return;
        VideoReplyAttempt result;
        try {
          result = await attempt(current);
        } catch (_) {
          result = VideoReplyAttempt.failed;
        }
        if (!current() || result == VideoReplyAttempt.finished) return;
        if (result == VideoReplyAttempt.writerBusy) {
          schedule(const Duration(seconds: 5));
        } else if (++failures < 3) {
          schedule(Duration(seconds: failures == 1 ? 6 : 15));
        }
      });
    }

    schedule(receipt ? const Duration(seconds: 3) : Duration.zero);
  }
}
