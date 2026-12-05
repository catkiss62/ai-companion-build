import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show FramePhase, FrameTiming;

import 'package:flutter/scheduler.dart';

/// Foreground-only, bounded, process-local. No message ids, text, per-frame
/// writes, or polling. Wall time aligns delayed Flutter timing batches with
/// the sample; monotonic time measures timer gaps and scroll durations.
class ChatDisplayTrace {
  static final _recent = <_Sample>[];
  _Sample? _active;
  Timer? _timeout;
  final _clock = Stopwatch();
  int? _lastTick;
  int? _scrollStart;
  int _plannedPause = 0;

  static Map<String, Object> snapshot() => {
    'scope': 'visible_chat_this_process',
    'slowFrameBudgetMs': 32,
    'syncIsWallTime': true,
    'scrollIsJumpCallOnly': true,
    'samples': [for (final row in _recent) row.export()],
  };

  void begin() {
    close();
    final sample = _Sample();
    _active = sample;
    _recent.add(sample);
    if (_recent.length > 6) _recent.removeAt(0);
    _clock
      ..reset()
      ..start();
    SchedulerBinding.instance.addTimingsCallback(_frames);
    _timeout = Timer(const Duration(minutes: 4), close);
  }

  void reply() {
    if (_active == null) begin();
    _active!.replyAt ??= _clock.elapsedMilliseconds;
  }

  void settle() {
    if (_active == null) return;
    _timeout?.cancel();
    // Release builds deliver timings in batches. Keep the listener briefly
    // after presentation to include the last rasterized frames.
    _timeout = Timer(const Duration(seconds: 2), close);
  }

  void close() {
    if (_active == null) return;
    SchedulerBinding.instance.removeTimingsCallback(_frames);
    _timeout?.cancel();
    _clock.stop();
    _active!.duration = _clock.elapsedMilliseconds;
    _active = null;
    _lastTick = _scrollStart = null;
    _plannedPause = 0;
  }

  void _frames(List<FrameTiming> frames) {
    final sample = _active;
    if (sample == null) return;
    for (final frame in frames) {
      final at =
          frame.timestampInMicroseconds(FramePhase.rasterFinishWallTime) ~/
              1000 -
          sample.at;
      if (at < 0) continue;
      sample.frames++;
      final build = frame.buildDuration.inMicroseconds;
      final raster = frame.rasterDuration.inMicroseconds;
      final queued = frame.vsyncOverhead.inMicroseconds;
      sample.build = math.max(sample.build, build);
      sample.raster = math.max(sample.raster, raster);
      sample.queue = math.max(sample.queue, queued);
      if (math.max(queued, math.max(build, raster)) >= 32000) {
        sample.slow++;
        if (sample.slowAt.length < 8) sample.slowAt.add(at);
      }
    }
  }

  void sync(int ms, {required bool full}) {
    final sample = _active;
    if (sample == null) return;
    sample.polls++;
    if (full) sample.reads++;
    if (ms > sample.syncMs) {
      sample.syncMs = ms;
      sample.syncEnd = _clock.elapsedMilliseconds;
    }
  }

  void tick(int intervalMs, {required bool divider}) {
    final sample = _active;
    if (sample == null) return;
    if (divider) {
      _plannedPause += 180;
      return;
    }
    final now = _clock.elapsedMilliseconds;
    final previous = _lastTick;
    if (previous != null) {
      final lag = now - previous - intervalMs - _plannedPause;
      if (lag > sample.tickLag) {
        sample.tickLag = lag;
        sample.tickAt = now;
      }
    }
    sample.ticks++;
    _lastTick = now;
    _plannedPause = 0;
  }

  void scroll(bool start) {
    final sample = _active;
    if (sample == null) return;
    if (start) {
      _scrollStart = _clock.elapsedMicroseconds;
    } else if (_scrollStart != null) {
      sample.scrolls++;
      sample.scrollUs = math.max(
        sample.scrollUs,
        _clock.elapsedMicroseconds - _scrollStart!,
      );
      _scrollStart = null;
    }
  }
}

class _Sample {
  final int at = DateTime.now().millisecondsSinceEpoch;
  final slowAt = <int>[];
  int? duration, replyAt, tickAt, syncEnd;
  int frames = 0, slow = 0, build = 0, raster = 0, queue = 0;
  int reads = 0,
      polls = 0,
      syncMs = 0,
      ticks = 0,
      tickLag = 0,
      scrolls = 0,
      scrollUs = 0;

  Map<String, Object?> export() => {
    'at': at,
    'durationMs': duration,
    'replyAtMs': replyAt,
    'frames': frames,
    'slowFrames': slow,
    'slowFrameEndMs': [...slowAt],
    'maxBuildUs': build,
    'maxRasterUs': raster,
    'maxVsyncOverheadUs': queue,
    'syncCount': polls,
    'fullHistoryReads': reads,
    'maxSyncMs': syncMs,
    'maxSyncEndMs': syncEnd,
    'glyphTicks': ticks,
    'maxExtraGlyphGapMs': tickLag,
    'maxGapAtMs': tickAt,
    'tailJumps': scrolls,
    'maxJumpUs': scrollUs,
  };
}
