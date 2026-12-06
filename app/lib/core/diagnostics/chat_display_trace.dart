import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show FramePhase, FrameTiming;

import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

/// Foreground-only, bounded, process-local. No message ids, text, per-frame
/// writes, or continuous idle polling. Wall time aligns delayed Flutter timing batches with
/// the sample; monotonic time measures timer gaps and scroll durations.
class ChatDisplayTrace {
  static final _recent = <_Sample>[];
  _Sample? _active;
  Timer? _timeout, _pulse, _finish;
  static const _native = MethodChannel('ai_companion/chat_window_trace');
  static int _sequence = 0;
  static _Sample? _visible;
  bool _settled = false, _speaking = false, _submitted = false;
  int _lastPulse = 0;

  static void jev(int encodeUs, int queueUs, int transactionUs) {
    final sample = _visible;
    if (sample == null) return;
    if (sample.jev.length == 16) sample.jev.removeAt(0);
    sample.jev.add({
      'endMs': DateTime.now().millisecondsSinceEpoch - sample.at,
      'encodeUs': encodeUs,
      'transactionQueueUs': queueUs,
      'transactionUs': transactionUs,
    });
  }

  Future<void> _android(_Sample sample, bool begin) async {
    try {
      if (begin) {
        sample.nativeStart = await _native.invokeMethod<int>(
          'begin',
          sample.sequence,
        );
      } else {
        sample.native = await _native.invokeMapMethod<String, int>(
          'end',
          sample.sequence,
        );
      }
    } catch (_) {
      /* Optional when no activity is attached. */
    }
  }

  void submit() {
    begin();
    _submitted = true;
  }

  void generation() {
    if (!_submitted) begin();
    _submitted = false;
  }

  void rejected() {
    if (_submitted) close();
  }

  void panelOpening() {
    final sample = _active;
    if (sample == null) return;
    final watch = Stopwatch()..start();
    sample.panelAt = _clock.elapsedMilliseconds;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      sample.panelFrame = watch.elapsedMilliseconds;
    });
  }

  void _measurePulse() {
    final sample = _active;
    if (sample == null) return;
    final now = _clock.elapsedMilliseconds;
    final lag = now - _lastPulse - 120;
    _lastPulse = now;
    if (lag > sample.loopLag) {
      sample.loopLag = lag;
      sample.loopAt = now;
    }
    if (lag >= 80 && sample.stalls.length < 12) {
      sample.stalls.add({'atMs': now, 'extraMs': lag});
    }
  }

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
    _visible = _active = sample;
    _lastPulse = 0;
    _settled = _speaking = _submitted = false;
    _pulse = Timer.periodic(
      const Duration(milliseconds: 120),
      (_) => _measurePulse(),
    );
    unawaited(_android(sample, true));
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
    _settled = true;
    _active!.settledAt ??= _clock.elapsedMilliseconds;
    _scheduleFinish();
  }

  void speech(bool running, {bool playing = false}) {
    if (running && _active == null) {
      begin();
      _settled = true; // A replay or a delayed start.
    }
    if (_active == null) return;
    if (playing) _active!.playingAt ??= _clock.elapsedMilliseconds;
    if (_speaking == running) return;
    _speaking = running;
    if (running) {
      _active!.ttsStart ??= _clock.elapsedMilliseconds;
      _active!.ttsEnd = null;
    } else {
      _active!.ttsEnd = _clock.elapsedMilliseconds;
    }
    _scheduleFinish();
  }

  void _scheduleFinish() {
    _finish?.cancel();
    if (_settled && !_speaking) {
      _finish = Timer(const Duration(seconds: 8), close);
    }
  }

  void close() {
    if (_active == null) return;
    _measurePulse();
    _pulse?.cancel();
    _finish?.cancel();
    _submitted = false;
    if (identical(_visible, _active)) _visible = null;
    unawaited(_android(_active!, false));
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
  final sequence = ++ChatDisplayTrace._sequence;
  int? nativeStart,
      loopAt,
      panelAt,
      panelFrame,
      settledAt,
      ttsStart,
      playingAt,
      ttsEnd;
  int loopLag = 0;
  Map<String, int>? native;
  final jev = <Map<String, int>>[];
  final stalls = <Map<String, int>>[];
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
    'nativeAt': nativeStart,
    'android': native,
    'dartLoopLagMs': loopLag,
    'dartLoopLagAtMs': loopAt,
    'dartStalls': [...stalls],
    'panelTapAtMs': panelAt,
    'panelFirstFrameMs': panelFrame,
    'textSettledAtMs': settledAt,
    'ttsStartMs': ttsStart,
    'ttsPlayingMs': playingAt,
    'ttsEndMs': ttsEnd,
    'jevWrites': [...jev],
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
