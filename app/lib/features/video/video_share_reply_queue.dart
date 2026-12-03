import 'dart:async';

enum VideoReplyAttempt { finished, writerBusy, failed }

typedef _VideoAttempt = Future<VideoReplyAttempt> Function(
  bool Function() current,
);

typedef _ReplyStage = ({
  _VideoAttempt attempt,
  void Function(String reason)? onStop,
});

/// One writer per share. Finishing the download queues a separate read reply
/// behind the receipt, including when its writer is busy or still retrying.
class VideoShareReplyQueue {
  final _pending = <_ReplyStage>[];
  Timer? _timer;
  String? _job;
  int _generation = 0;
  int _failures = 0;
  bool _receiptScheduled = false;
  bool _readScheduled = false;

  void cancel() {
    ++_generation;
    _timer?.cancel();
    _timer = null;
    for (final stage in _pending) {
      stage.onStop?.call('owner_changed');
    }
    _pending.clear();
    _job = null;
    _failures = 0;
    _receiptScheduled = _readScheduled = false;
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
    }
    if (_readScheduled || (receipt && _receiptScheduled)) return false;
    if (receipt) {
      _receiptScheduled = true;
    } else {
      _readScheduled = true;
    }
    _pending.add((attempt: attempt, onStop: onStop));
    if (_pending.length == 1) _schedule(Duration.zero);
    return true;
  }

  void _schedule(Duration delay) {
    _timer?.cancel();
    _timer = Timer(delay, _run);
  }

  Future<void> _run() async {
    final stage = _pending.first;
    final generation = _generation;
    bool current() => generation == _generation;
    VideoReplyAttempt result;
    try {
      result = await stage.attempt(current);
    } catch (_) {
      result = VideoReplyAttempt.failed;
    }
    if (!current()) return;
    if (result == VideoReplyAttempt.writerBusy) {
      _schedule(const Duration(seconds: 5));
    } else if (result == VideoReplyAttempt.failed && ++_failures < 3) {
      _schedule(Duration(seconds: _failures == 1 ? 6 : 15));
    } else {
      if (result == VideoReplyAttempt.failed) {
        stage.onStop?.call('attempts_exhausted');
      }
      _pending.removeAt(0);
      _failures = 0;
      if (_pending.isNotEmpty) _schedule(Duration.zero);
    }
  }
}
