import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';
import '../../core/database/app_database.dart';
import '../../core/database/brain_work_fence.dart';
import '../../core/ai/generation_cancellation.dart';
import '../../core/ai/deepseek_client.dart';
import '../../core/desire/desire_engine.dart';
import '../../core/desire/proactive_engine.dart';
import '../../core/diagnostics/model_usage_telemetry.dart';
import '../../core/diagnostics/video_reply_diagnostic.dart';
import '../../core/platform/android_bridge.dart';
import 'bili_source.dart';
import 'video_reader.dart';
import 'video_asr.dart';
import 'video_visual_review.dart';
import 'video_share_reply_queue.dart';
import 'video_records.dart';

class _PauseAtBoundary implements Exception {
  const _PauseAtBoundary();
}

/// One job per installation. Only the selected part and its local reading
/// checkpoint are durable; CDN URLs and model credentials are never serialized.
class SharedVideoTask extends ChangeNotifier with WidgetsBindingObserver {
  SharedVideoTask({
    AppDatabase? database,
    Timer Function(Duration, void Function())? retryTimer,
    DeepSeekClient Function(Future<bool> Function() abortWhen)? createReplyClient,
  }) : _db = database ?? AppDatabase.instance,
       _retryTimer = retryTimer ?? Timer.new,
       _createReplyClient = createReplyClient;
  final Timer Function(Duration, void Function()) _retryTimer;
  final DeepSeekClient Function(Future<bool> Function() abortWhen)? _createReplyClient;
  final AppDatabase _db;
  StreamSubscription<String>? _scopeChanges;
  String _scope = '';
  int percent = 0;
  bool pauseRequested = false;
  BiliTracks? sizeInfo;
  int? _preciseDurationMs;
  int? get _selectedDurationMs => _preciseDurationMs ?? sizeInfo?.durationMs;
  bool get _needsDurationCheck {
    // The catalogue reports whole seconds. Even a play URL may return 30:00
    // rounded to the second. Verify this boundary against the actual track.
    if (_preciseDurationMs != null) return false;
    final ms = sizeInfo?.durationMs ?? part!.seconds * 1000;
    return ms <= 0 || ms == VideoDurationExceeded.limitMs;
  }
  bool _finishing = false;
  bool _disposed = false;
  int _cacheClearGeneration = 0;
  bool _followup = false;
  String get archiveScope => _scope;
  int? freeBytes;
  final archiveRevision = ValueNotifier<int>(0);
  final receiptWriter = ValueNotifier<Object?>(null);
  late final records = VideoRecords(_db);
  bool get downloading => phase == 'running' && status.startsWith('正在下载');
  bool get canRequestPause =>
      !changing && {'resolving', 'running', 'waiting'}.contains(phase);
  String get pauseLabel {
    if (!pauseRequested) return '暂停';
    if (phase == 'resolving') return '读取后暂停';
    if (downloading) return '当前轨完成或可续传时暂停';
    if (status.contains('整理')) return '正在收尾';
    return '当前步骤完成后暂停';
  }

  String? _localName, _localUri, _draftJob;
  int? localBytes;
  bool get isLocal => _localName != null;
  String get displayTitle => result?.suggestedTitle ?? listing?.title ?? '';
  static String? filenameTitle(String name) {
    final base = name.replaceFirst(RegExp(r'\.[a-zA-Z0-9]{1,6}$'), '').trim();
    final generated = RegExp(
      r'^(?:(?:vid(?:eo)?|img|pxl|mvimg|screen[_ -]?(?:record(?:ing)?|capture)|mmexport|wx_camera|录屏|视频)[_ -]*)?[\d_. :T()-]{5,}(?:[_ -]?\d+)*$|^[0-9a-f-]{20,}$',
      caseSensitive: false,
    );
    return base.isEmpty || generated.hasMatch(base) ? null : base;
  }

  void _forgetLocal() {
    final draft = _draftJob;
    _draftJob = _localName = _localUri = null;
    localBytes = null;
    if (draft != null) unawaited(_clear(draft).catchError((Object _) {}));
  }

  Future<void> pickLocal(Future<bool> Function(int?) confirmCopy) async {
    if (locked) return;
    final generation = ++_generation;
    final draft = const Uuid().v4();
    changing = true;
    error = '';
    notifyListeners();
    var adopted = false;
    try {
      final raw = await _host.invokeMapMethod<String, dynamic>('pickLocal', {
        'job': draft,
      });
      if (raw == null || generation != _generation) return;
      final size = raw['bytes'] as int?;
      int? ms = raw['duration'] as int?;
      String? uri = raw['uri'] as String;
      if (ms == null) {
        if (!await confirmCopy(size) || generation != _generation) return;
        _stage('正在临时复制所选视频');
        ms = await _host.invokeMethod<int>('copyLocal', {
          'job': draft,
          'uri': uri,
          'bytes': size,
        });
        uri = null;
      }
      if (generation != _generation || ms == null) return;
      _resetClipOptions();
      _forgetLocal();
      id = '';
      _draftJob = draft;
      adopted = true;
      _localName = raw['filename'] as String? ?? '';
      _localUri = uri;
      localBytes = size;
      _preciseDurationMs = ms > 0 ? ms : null;
      part = VideoPart(0, 0, '', ms ~/ 1000);
      listing = VideoListing('', filenameTitle(_localName!) ?? '相册视频', [
        part!,
      ], 0);
      link.clear();
      result = null;
      sizeInfo = null;
      phase = 'idle';
    } catch (e) {
      if (generation == _generation) error = videoError(e);
    } finally {
      if (!adopted) await _clear(draft).catchError((Object _) {});
      if (generation == _generation) {
        changing = false;
        _stage('');
      }
    }
  }

  Map<String, dynamic> get _info => {
    'id': id,
    'followup': _followup,
    if (_followup) 'receipt_state': 'pending',
    'at': sharedAt,
    'source': isLocal ? 'local' : 'bili',
    if (isLocal) 'filename': _localName,
    if (isLocal && localBytes != null) 'bytes': localBytes,
    if (_selectedDurationMs != null) 'durationMs': _selectedDurationMs,
    if (mobile) 'reviewMobile': true,
    if (!isLocal) 'bv': listing!.bvid,
    'title': listing!.title,
    if (!isLocal) 'author': listing!.author,
    if (!isLocal) 'cid': part!.cid,
    if (!isLocal) 'number': part!.number,
    if (!isLocal) 'part': part!.title,
    'seconds': part!.seconds,
    'note': sharedNote,
  };

  Future<bool> _archive(VideoReading reading, int completedAt) => records.complete(
    _scope,
    {
      ..._info,
      if (reading.suggestedTitle != null) 'title': reading.suggestedTitle,
      'reply': reading.reply,
      'metrics': reading.metrics,
    },
    reading.segments,
    reading.evidence,
    completedAt: completedAt,
  );

  Future<void> _retainCachedSource(
    String job,
    String scope,
    String? uri,
    int cacheGeneration,
  ) async {
    try {
      // On recovery, keep the original completion time. Reopening a manifest
      // must not extend the lifetime of a source or resurrect a deleted record.
      final at = (await records.readTimes(scope, [job]))[job];
      final now = DateTime.now().millisecondsSinceEpoch;
      if (at != null &&
          at <= now &&
          at > now - const Duration(hours: 24).inMilliseconds &&
          scope == _scope &&
          cacheGeneration == _cacheClearGeneration) {
        await _host.invokeMethod<bool>('cacheCompletedVideo', {
          'scope': scope,
          'job': job,
          'completedAt': at,
          'localUri': uri,
        });
      }
    } catch (e) {
      debugPrint('Video review cache was unavailable: ${e.runtimeType}');
    }
  }

  final _replies = VideoShareReplyQueue();

  void _scheduleReceipt(String job) => _startReply(job, receipt: true);

  void _startReply(String job, {bool receipt = false}) {
    final scope = _scope;
    final trace = VideoReplyDiagnostic(_db, job, receipt: receipt);
    final writer = Object();
    void hideWriter() {
      if (identical(receiptWriter.value, writer)) receiptWriter.value = null;
    }
    final queued = _replies.start(job: job, receipt: receipt,
      onStop: (reason) {
        hideWriter();
        trace.mark('stopped', reason);
      },
      attempt: (current) async {
        bool valid() => current() && scope == _scope;
        if (!receipt && valid()) await records.releaseReceiptForRead(scope, job);
        if (!valid() || !await _db.brainWorkAllowed()) {
          trace.mark('stopped', valid() ? 'device_locked' : 'owner_changed');
          return VideoReplyAttempt.finished;
        }
        if (await _db.blockingGenerationJob() != null || await _db.isLocalLeaseHeld('chat_turn_lease')) {
          trace.mark('waiting', 'chat_busy');
          return VideoReplyAttempt.writerBusy;
        }
        final offer = await records.waitingResponse(DateTime.now(), direct:job,
            includeBusy:true, expectedReceipt:receipt);
        if (!valid() || offer == null || (offer['receipt'] == true) != receipt) {
          trace.mark('stopped', valid() ? 'no_offer' : 'owner_changed');
          return VideoReplyAttempt.finished;
        }
        if (await _db.isLocalLeaseHeld('proactive_lease_until')) {
          trace.mark('waiting', 'writer_busy');
          return VideoReplyAttempt.writerBusy;
        }
        Future<bool> abortWhen() async => !valid() || !await _db.brainWorkAllowed();
        final client = _createReplyClient?.call(abortWhen) ?? DeepSeekClient(
          abortWhen: abortWhen,
          onUsage: (event) => ModelUsageTelemetry.record(_db, event),
        );
        try {
          if (!valid()) return VideoReplyAttempt.finished;
          if (receipt) receiptWriter.value = writer;
          trace.mark('attempt');
          final decision = await ProactiveEngine(db:_db, desireEngine:DesireEngine(_db),
            ai:client, android:AndroidBridge.instance).evaluate(directVideoId:job, expectedVideoReceipt:receipt);
          if (decision.sent) {
            trace.mark('sent');
            return VideoReplyAttempt.finished;
          }
          if (!valid()) return VideoReplyAttempt.finished;
          trace.mark(decision.writerBusy ? 'waiting' : 'retry', decision.reason);
          return decision.writerBusy ? VideoReplyAttempt.writerBusy : VideoReplyAttempt.failed;
        } catch (_) {
          if (valid()) trace.mark('retry', 'attempt_exception');
          return VideoReplyAttempt.failed;
        } finally {
          hideWriter();
          client.close();
        }
      },
    );
    if (queued) trace.mark('queued');
  }

  Future<void> deleteRecord(String job, String scope) async {
    VideoVisualReview.invalidate(scope:scope, id:job);
    await records.remove(job, scope);
    if (scope != _scope) return;
    try {
      await _host.invokeMethod<void>('deleteCachedVideo', {
        'scope': scope,
        'job': job,
      });
    } on PlatformException {
      // The deleted header also excludes this source during startup pruning.
    }
    if (scope != _scope) return;
    if (job == id && phase == 'completed') _resetInput();
    archiveRevision.value++;
  }

  Future<void> clearCachedSources(String scope) async {
    if (scope != _scope) return;
    _cacheClearGeneration++;
    VideoVisualReview.invalidate(scope:scope);
    await _host.invokeMethod<void>('clearVideoCache', {'scope': scope});
  }

  Future<void> _pruneCachedSources(String scope, int generation) async {
    try {
      final jobs = await _host.invokeListMethod<String>('pruneVideoCache', {
        'scope': scope,
      });
      if (jobs == null || jobs.isEmpty || generation != _generation) return;
      final times = await records.readTimes(scope, jobs);
      if (generation != _generation) return;
      final now = DateTime.now().millisecondsSinceEpoch;
      final cutoff = now - const Duration(hours: 24).inMilliseconds;
      for (final job in jobs) {
        if (generation != _generation) return;
        final at = times[job];
        if (at != null && at > cutoff && at <= now) continue;
        // Only retire this inspected entry. A different share can finish
        // between the initial snapshot and the database check.
        await _host.invokeMethod<void>('deleteCachedVideo', {
          'scope': scope,
          'job': job,
        });
      }
    } catch (e) {
      debugPrint('Could not prune video review cache: ${e.runtimeType}');
    }
  }

  static final instance = SharedVideoTask();
  static const _host = WifiVideoClient.channel;
  final cardTime = ValueNotifier<int?>(null);
  int sharedAt = 0;
  String sharedNote = '';
  @override
  void notifyListeners() {
    cardTime.value = showCard ? sharedAt : null;
    super.notifyListeners();
  }

  final link = TextEditingController(), note = TextEditingController();
  VideoListing? listing;
  VideoPart? part;
  VideoReading? result;
  String status = '', error = '', phase = 'idle', id = '';
  bool uniform = false, mobile = false, canPause = false, changing = false;
  double? fraction;
  int _generation = 0;
  Map<String, dynamic> _checkpoint = {};
  Timer? _retry;
  int? _lastRouteRevision, _failedRouteRevision;
  Object? _vpnWaitReason;
  VideoReader? _reader;
  BrainWorkFence? _readingOwner;
  bool _waitingForDevice = false;
  final _asrLimits = VideoAsrLimits();
  bool _waitingForForeground = false;
  bool _handledResume = false;
  bool get waitingForForeground => phase == 'waiting' && _waitingForForeground;
  int _retrySeconds = 5;
  int _scheduleRevision = 0;


  // The native manifest already carries the restore scope across launches.
  // Never renew a running reader's identity during a network retry.
  Future<bool> _eligible(int generation) async {
    if (_disposed || generation != _generation) return false;
    final owner = _readingOwner;
    if (owner != null) {
      return await _db.brainWorkFenceCurrent(owner) && !_disposed && generation == _generation;
    }
    final captured = await _db.captureBrainWorkFence(settingKeys:[AppDatabase.videoRestoreScopeKey]);
    if (_disposed || generation != _generation || captured == null ||
        captured.expectedSettings[AppDatabase.videoRestoreScopeKey] != _scope) return false;
    _readingOwner = captured;
    return true;
  }

  Future<void>? _ready;
  bool get busy => changing || phase == 'resolving' ||
      phase == 'checkingDuration' || phase == 'running';
  bool get pending => const {
    'running',
    'paused',
    'waiting',
    'failed',
    'changed',
  }.contains(phase);
  bool get locked => _finishing || busy || pending || phase == 'catalogPaused';
  bool get showCard => id.isNotEmpty && (pending || phase == 'completed');
  ({String short, String full})? get vpnWait =>
      phase == 'waiting' && !_waitingForDevice && !_waitingForForeground && !mobile ? videoVpnWaitHint(_vpnWaitReason) : null;
  String get panelStatus => waitingForForeground
      ? '系统暂时不允许启动视频服务。进度已保存，回到应用后会重试，也可点「继续阅读」。'
      : vpnWait?.full ?? status;
  String get shortStatus => switch (phase) {
    'paused' => '视频已暂停',
    'waiting' when _waitingForForeground => '回到应用后继续视频阅读',
    'waiting' => _waitingForDevice ? '等待本机恢复工作' : vpnWait?.short ?? (mobile ? '视频等待网络' : '视频等待 Wi-Fi'),
    'failed' || 'changed' => '视频待处理',
    'completed' => '视频阅读完成',
    _ =>
      fraction == null
          ? (status.startsWith('正在分析 ')
                ? status.replaceFirst('正在分析 ', '分析 ')
                : '视频阅读中')
          : '视频下载 ${(fraction! * 100).floor()}%',
  };

  void _advance(int value) {
    if (value > percent) percent = value.clamp(0, 99);
  }

  Future<void> _discardBeforeScope(String scope) async {
    VideoVisualReview.invalidate();
    try {
      await _host.invokeMethod<void>('discardBeforeScope', {'scope': scope});
    } on PlatformException {
      /* The new scope also fences the manifest after a restart. */
    }
  }

  void _afterRestore(String scope) {
    final unsharedJob = phase == 'checkingDuration' ? id : null;
    _replies.cancel();
    _failedRouteRevision = null;
    _vpnWaitReason = null;
    ++_generation;
    _forgetLocal();
    _finishing = false;
    _scope = scope;
    _readingOwner = null;
    _waitingForDevice = _waitingForForeground = false;
    _asrLimits.clear();
    _retrySeconds = 5;
    _retry?.cancel();
    final reader = _reader;
    _reader = null;
    if (reader != null) unawaited(reader.close().catchError((Object _) {}));
    unawaited(_discardBeforeScope(scope));
    if (unsharedJob != null) {
      unawaited(_clear(unsharedJob).catchError((Object _) {}));
    }
    pauseRequested = false;
    _preciseDurationMs = null;
    sizeInfo = null;
    archiveRevision.value++;
    phase = 'idle';
    id = sharedNote = status = error = '';
    link.clear();
    note.clear();
    sharedAt = percent = 0;
    fraction = null;
    canPause = changing = uniform = mobile = false;
    part = null;
    listing = null;
    result = null;
    _checkpoint = {};
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    ++_generation;
    final reader = _reader;
    if (reader != null) unawaited(reader.close().catchError((Object _) {}));
    _replies.cancel();
    _scopeChanges?.cancel();
    _retry?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    link.dispose();
    note.dispose();
    cardTime.dispose();
    receiptWriter.dispose();
    archiveRevision.dispose();
    super.dispose();
  }

  Future<void> initialize() => _ready ??= _restore();
  Future<void> _restore() async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    WidgetsBinding.instance.addObserver(this);
    final generation = _generation;
    _scopeChanges = _db.videoRestoreScopes.listen(_afterRestore);
    _host.setMethodCallHandler((call) async {
      if (_disposed) return;
      final a = call.arguments;
      if (call.method == 'networkChanged' && a is int) {
        _lastRouteRevision = a;
        if (phase == 'waiting' && !changing && _reader == null) {
          _schedule(immediate: true);
        } else if (phase == 'failed' && _reader == null && _failedRouteRevision != null &&
            _failedRouteRevision != a && !changing) {
          await _change('waiting');
        }
        return;
      }
      if (call.method != 'progress' ||
          a is! Map ||
          a['session'] != _reader?.id ||
          phase != 'running')
        return;
      final total = a['total'] as int, bytes = a['bytes'] as int;
      fraction = total > 0 ? (bytes / total).clamp(0.0, 1.0) : null;
      if (fraction != null) {
        _advance(
          a['track'] == 'audio'
              ? 22 + (8 * fraction!).floor()
              : (22 * fraction!).floor(),
        );
      }
      canPause = a['canPause'] == true && bytes < total;
      status =
          '正在下载${a['track'] == 'audio' ? '音轨' : '视频轨'} · ${(bytes / 1048576).toStringAsFixed(1)} MiB';
      notifyListeners();
      if (pauseRequested && canPause && !changing) await _change('paused');
    });
    try {
      final scope =
          await _db.getSetting(AppDatabase.videoRestoreScopeKey) ?? '';
      if (generation != _generation) return;
      _scope = scope;
      await _pruneCachedSources(scope, generation);
      if (generation != _generation) return;
      final priorCurrent = await _db.getSetting(VideoRecords.current);
      final raw = await _host.invokeMethod<String>('loadJob');
      if (generation != _generation) return;
      if (raw == null || raw.isEmpty) {
        // A completed native job can already have been cleaned when the
        // process stopped. Its unsent response lives in the local database.
        if (priorCurrent != null && priorCurrent.isNotEmpty) {
          await records.reconcileMissingTask(scope, priorCurrent);
        }
        final now = DateTime.now();
        final pending = await records.waitingResponse(now, includeBusy:true, recoverReceipt:true);
        if (pending != null && generation == _generation &&
            now.millisecondsSinceEpoch - ((pending['read_at'] ?? pending['at']) as int) <= const Duration(hours:2).inMilliseconds) {
          final job = pending['id'] as String;
          if (pending['receipt'] == true) _scheduleReceipt(job);
          _startReply(job);
        }
        return;
      }
      final v = jsonDecode(raw);
      if ((v['scope'] ?? '') != scope) {
        await _discardBeforeScope(scope);
        return;
      }
      id = v['id'];
      _followup = v['followup'] == true;
      _localName = v['filename'];
      _localUri = v['localUri'];
      localBytes = v['localBytes'];
      sharedAt = v['at'];
      sharedNote = v['note'];
      phase = v['phase'];
      _waitingForForeground = phase == 'waiting' && v['waitForeground'] == true &&
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed;
      if (phase == 'canceled') {
        await records.pending(scope, {'id':id}, clear:true);
        await _clear(id);
        if (generation != _generation) return;
        id = '';
        phase = 'idle';
        return;
      }
      final p = part = VideoPart(
        v['number'],
        v['cid'],
        v['part'],
        v['seconds'],
      );
      listing = VideoListing(
        v['bv'],
        v['title'],
        [p],
        p.number,
        v['author'] ?? '',
      );
      link.text = v['link'];
      note.text = v['note'];
      uniform = v['uniform'];
      mobile = v['mobile'];
      _checkpoint = Map.from(v['checkpoint']);
      final knownMs = _checkpoint['duration'] ?? v['durationMs'];
      _preciseDurationMs = knownMs is int && knownMs > 0 ? knownMs : null;
      percent = (v['percent'] as int? ?? 0).clamp(0, 100);
      _advance(_analysisPercent(_checkpoint));
      error = v['error'] ?? '';
      if (pending) {
        final ms = _selectedDurationMs ?? p.seconds * 1000;
        if (ms > VideoDurationExceeded.limitMs) {
          await _rejectDuration(VideoDurationExceeded(ms), generation, stored: true);
          return;
        }
      }
      if (phase == 'completed') {
        _finishing = true;
        result = VideoReading(
          v['reply'],
          List<String>.from(v['segments']),
          v['metrics'],
          List<String>.from(v['evidence'] ?? const []),
          v['suggestedTitle'],
        );
        final job = id;
        final uri = _localUri, cacheGeneration = _cacheClearGeneration;
        // Older completed manifests have only the share time. Use it when
        // recovering a missing archive header, without restarting the cache TTL.
        final completedAt = v['completedAt'] as int? ?? sharedAt;
        final kept = await _archive(result!, completedAt);
        if (generation != _generation) return;
        if (!kept) {
          id = '';
          result = null;
          phase = 'idle';
        }
        archiveRevision.value++;
        if (kept && _followup) {
          _scheduleReceipt(job);
          _startReply(job);
        }
        if (kept) await _retainCachedSource(job, scope, uri, cacheGeneration);
        await _clear(job);
        if (generation != _generation) return;
        _finishing = false;
      } else if (v['pauseRequested'] == true) {
        phase = 'paused';
      } else if (phase == 'running' || phase == 'waiting') {
        phase = 'waiting';
      }
      if (phase == 'paused') status = '已暂停';
      if (pending && part != null) {
        final stored = await records.pending(_scope, {..._info, 'phase': phase});
        if (generation != _generation) return;
        if (!stored) {
          id = '';
          phase = 'idle';
          resetInput();
          return;
        }
        if (_followup && !_needsDurationCheck) _scheduleReceipt(id);
        if (phase == 'waiting') {
          _stage(shortStatus);
          _schedule(immediate: true);
        }
      }
    } catch (e) {
      if (generation == _generation) error = videoError(e);
    } finally {
      if (generation == _generation) {
        _finishing = false;
        notifyListeners();
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _handledResume = false;
      return;
    }
    if (phase != 'waiting' || _disposed) return;
    if (_waitingForForeground) {
      if (_handledResume) return;
      _waitingForForeground = false;
      _handledResume = true;
      _stage(shortStatus);
    }
    _schedule(immediate: true);
  }

  static int _analysisPercent(Map<String, dynamic> data) {
    final duration = data['duration'] as int? ?? 0;
    if (duration <= 0) return 0;
    final count = (data['segments'] as List?)?.length ?? 0;
    return 30 + (65 * (count * 60000 / duration).clamp(0, 1)).floor();
  }

  Future<bool> _persist({
    int? completedAt,
    VideoReading? reading,
    bool updateChat = false,
  }) async {
    final completed = completedAt != null;
    final v = listing!, p = part!, r = reading ?? result;
    final info = _info, scope = _scope, savedPhase = phase;
    await _host.invokeMethod<void>('saveJob', {
      'value': jsonEncode({
        'id': id,
        'at': sharedAt,
        'scope': _scope,
        if (completed) 'completedAt': completedAt,
        'followup': _followup,
        'author': v.author,
        if (isLocal) 'filename': _localName,
        if (isLocal && !completed) 'localUri': _localUri,
        if (isLocal) 'localBytes': localBytes,
        if (r?.suggestedTitle != null) 'suggestedTitle': r!.suggestedTitle,
        'pauseRequested': pauseRequested && !completed,
        'percent': completed ? 100 : percent,
        'phase': completed ? 'completed' : phase,
        'bv': v.bvid,
        'title': v.title,
        'number': p.number,
        'cid': p.cid,
        'part': p.title,
        'seconds': p.seconds,
        if (_selectedDurationMs != null) 'durationMs': _selectedDurationMs,
        'link': link.text,
        'note': sharedNote,
        'mobile': mobile,
        'uniform': uniform,
        if (!completed && waitingForForeground) 'waitForeground': true,
        'checkpoint': completed ? const {} : _checkpoint,
        'error': error,
        if (r != null) ...{
          'reply': r.reply,
          'segments': r.segments,
          'evidence': r.evidence,
          'metrics': r.metrics,
        },
      }),
    });
    if (updateChat &&
        scope == _scope &&
        savedPhase == phase &&
        info['id'] == id) {
      return records.pending(scope, {
        ...info,
        'phase': savedPhase,
      }, clear: savedPhase == 'canceled');
    }
    return !updateChat;
  }

  Future<void> _clear(String job) =>
      _host.invokeMethod<void>('clearJob', {'job': job});
  void _stage(String value) {
    status = value;
    canPause = false;
    fraction = null;
    notifyListeners();
  }

  void resetInput() {
    if (locked) return;
    _resetInput();
  }

  void _resetClipOptions() {
    uniform = false;
    _asrLimits.clear();
    if (id.isNotEmpty || listing != null || phase == 'canceled') {
      mobile = false;
      note.clear();
    }
  }

  void _resetInput() {
    _resetClipOptions();
    _forgetLocal();
    _preciseDurationMs = null;
    sizeInfo = null;
    listing = null;
    part = null;
    id = '';
    phase = 'idle';
    result = null;
    error = '';
    status = '';
    notifyListeners();
  }

  void choose(int? cid) {
    if (cid == null || locked || cid == part?.cid) return;
    _resetClipOptions();
    _preciseDurationMs = null;
    sizeInfo = null;
    part = listing!.parts.firstWhere((p) => p.cid == cid);
    result = null;
    id = '';
    phase = 'idle';
    error = '';
    notifyListeners();
    unawaited(_catalog(onlySize: true));
  }

  void setUniform(bool value) {
    if (!locked) {
      uniform = value;
      notifyListeners();
    }
  }

  Future<void> resolve() => _catalog();
  Future<void> _catalog({bool onlySize = false}) async {
    if (locked) return;
    phase = 'resolving';
    error = '';
    final g = ++_generation;
    pauseRequested = false;
    _stage(onlySize ? '正在查询所选分 P 体积' : '正在读取分 P 目录');
    VideoReader? reader;
    try {
      if (!onlySize) VideoInput.parse(link.text);
      reader = await VideoReader.begin(mobile: mobile);
      if (g != _generation) return;
      _reader = reader;
      if (pauseRequested) return;
      if (!onlySize) {
        final value = await reader.source.resolve(link.text);
        if (g != _generation) return;
        _preciseDurationMs = null;
        sizeInfo = null;
        if (listing != null &&
            (listing!.bvid != value.bvid || part?.cid != value.initial?.cid)) {
          _resetClipOptions();
        }
        listing = value;
        part = value.initial;
        if (part == null) error = '链接指定的分 P 不在当前目录，请重新选择';
      }
      if (part != null && !pauseRequested) {
        try {
          final free = await _host.invokeMethod<int>('availableSpace');
          if (g != _generation || pauseRequested) return;
          freeBytes = free;
          final tracks = await reader.estimateBiliTracks(listing!.bvid, part!);
          if (g == _generation) sizeInfo = tracks;
        } catch (_) {
          /* Size is optional. Download validates the selected source again. */
        }
      }
    } catch (e) {
      if (g == _generation) error = videoError(e);
    } finally {
      await reader?.close();
      if (g == _generation) {
        _reader = null;
        phase = pauseRequested ? 'catalogPaused' : 'idle';
        pauseRequested = false;
        _stage(phase == 'catalogPaused' ? '目录读取已暂停' : '');
      }
    }
  }

  Future<void> read({
    VoidCallback? onShared,
    ValueChanged<String>? onDurationExceeded,
  }) async {
    if (locked || part == null) return;
    final ms = _selectedDurationMs ?? part!.seconds * 1000;
    if (ms > VideoDurationExceeded.limitMs) {
      error = VideoDurationExceeded(ms).message;
      notifyListeners();
      onDurationExceeded?.call(error);
      return;
    }
    final verifyBeforeShare = _needsDurationCheck;
    if (!verifyBeforeShare) _replies.cancel();
    percent = 0;
    _readingOwner = null;
    _waitingForDevice = _waitingForForeground = _handledResume = false;
    _asrLimits.clear();
    _retrySeconds = 5;
    id = _draftJob ?? const Uuid().v4();
    _draftJob = null;
    _followup = true;
    sharedAt = DateTime.now().millisecondsSinceEpoch;
    sharedNote = note.text;
    if (isLocal && filenameTitle(_localName!) == null) {
      final date = DateTime.fromMillisecondsSinceEpoch(
        sharedAt,
      ).toString().substring(0, 16);
      listing = VideoListing('', '本地视频 · $date', [part!], 0);
    }
    _checkpoint = {};
    result = null;
    await _run(
      onShared: onShared,
      onDurationExceeded: onDurationExceeded,
      verifyBeforeShare: verifyBeforeShare,
    );
  }

  void _schedule({bool immediate = false}) {
    _retry?.cancel();
    final revision = ++_scheduleRevision;
    if (_disposed || waitingForForeground) return;
    _retry = _retryTimer(
      immediate ? Duration.zero : Duration(seconds: _retrySeconds),
      () async {
        if (phase != 'waiting' || changing || _disposed || _waitingForForeground) return;
        if (!immediate) _retrySeconds = (_retrySeconds * 2).clamp(5, 60).toInt();
        final g = _generation;
        try {
          final waitForDevice = !await _eligible(g);
          if (_disposed || g != _generation || revision != _scheduleRevision ||
              phase != 'waiting' || changing) return;
          if (_waitingForDevice != waitForDevice) {
            _waitingForDevice = waitForDevice;
            _stage(shortStatus);
          }
          if (waitForDevice) {
            _schedule();
            return;
          }
          final network = await _host.invokeMethod<Object?>('network', {
            'mobile': mobile, 'withReason': true,
          });
          if (g != _generation || revision != _scheduleRevision ||
              phase != 'waiting' || changing) return;
          final reason = network is Map ? network['reason'] : null;
          if (_vpnWaitReason != reason) {
            _vpnWaitReason = reason;
            _stage(shortStatus);
          }
          if (network is Map ? network['allowed'] == true : network == true) {
            await _run();
            return;
          }
        } catch (_) {
          /* The Android host can be between activities. */
        }
        if (g == _generation && revision == _scheduleRevision && phase == 'waiting') _schedule();
      },
    );
  }

  Future<void> _rejectDuration(
    VideoDurationExceeded reason,
    int generation, {
    required bool stored,
  }) async {
    final job = id;
    _preciseDurationMs = reason.durationMs;
    error = reason.message;
    _followup = false;
    if (stored) {
      _replies.cancel();
      phase = 'canceled';
      final scope = _scope;
      try {
        await _persist(updateChat: true);
      } on PlatformException {
        await records.pending(scope, {'id': job}, clear: true);
      }
      if (generation != _generation) return;
    }
    try {
      await _clear(job);
    } on PlatformException {
      // The duration refusal remains authoritative if temporary cleanup fails.
    }
    if (generation != _generation) return;
    id = '';
    phase = 'idle';
    _checkpoint = {};
  }

  Future<void> _run({
    VoidCallback? onShared,
    ValueChanged<String>? onDurationExceeded,
    bool verifyBeforeShare = false,
  }) async {
    _retry?.cancel();
    final g = ++_generation;
    final resuming = pending;
    _waitingForForeground = false;
    _failedRouteRevision = null;
    _vpnWaitReason = null;
    phase = verifyBeforeShare ? 'checkingDuration' : 'running';
    error = '';
    pauseRequested = false;
    _stage(verifyBeforeShare ? '正在核对视频实际时长' : '正在准备阅读');
    VideoReader? reader;
    var suspended = false;
    Future<bool> current() async {
      if (suspended || !await _eligible(g)) {
        suspended = true;
        return false;
      }
      return true;
    }
    Future<void> requireOwner() async {
      if (!await current()) throw const GenerationSuspendedByRuntimeGateException();
    }
    var cardCommitted = false;
    var durationCleared = !_needsDurationCheck;
    void committedCard() {
      if (cardCommitted || !durationCleared || g != _generation) return;
      cardCommitted = true;
      if (_followup) _scheduleReceipt(id);
      onShared?.call();
    }
    Future<bool> storeCard() async {
      final stored = await _persist(updateChat: true);
      if (g != _generation) return false;
      if (!stored) {
        if (isLocal) _draftJob = id;
        id = '';
        phase = 'idle';
        error = '本次分享未能登记，存档或最近的分享记录已变化。';
        return false;
      }
      committedCard();
      return true;
    }
    try {
      if (resuming) await requireOwner();
      if (!verifyBeforeShare && !await storeCard()) return;
      if (pauseRequested) throw const _PauseAtBoundary();
      await requireOwner();
      _waitingForDevice = false;
      reader = await VideoReader.begin(
        asrLimits: _asrLimits,
        current: current,
        job: id,
        mobile: mobile,
        localUri: _localUri,
      );
      if (g != _generation) return;
      _reader = reader;
      _retrySeconds = 5;
      await requireOwner();
      final value = await reader.read(
        listing!,
        part!,
        sharedNote.trim(),
        uniform,
        (s) {
          if (g == _generation) _stage(s);
        },
        local: isLocal,
        selectedDurationMs: _selectedDurationMs,
        onDurationVerified: (ms) async {
          if (g != _generation) throw const _PauseAtBoundary();
          _preciseDurationMs = ms;
          durationCleared = true;
          if (verifyBeforeShare) {
            phase = 'running';
            if (!await storeCard()) throw const _PauseAtBoundary();
          } else {
            committedCard();
          }
        },
        requestTitle: isLocal && filenameTitle(_localName!) == null,
        checkpoint: _checkpoint,
        boundary: () {
          if (g != _generation || pauseRequested)
            throw const _PauseAtBoundary();
        },
        onTracks: (tracks) {
          if (g == _generation) sizeInfo = tracks;
        },
        progress: (value) {
          if (g == _generation) _advance(value);
        },
        save: (data) async {
          if (g != _generation) throw StateError('这次阅读已结束');
          await requireOwner();
          _checkpoint = data;
          _advance(_analysisPercent(data));
          await _persist();
        },
      );
      await requireOwner();
      if (g != _generation) return;
      _finishing = true;
      final job = id, scope = _scope, uri = _localUri;
      final cacheGeneration = _cacheClearGeneration;
      final completedAt = DateTime.now().millisecondsSinceEpoch;
      await _persist(completedAt: completedAt, reading: value);
      if (g != _generation) return;
      final kept = await _archive(value, completedAt);
      if (g != _generation) return;
      if (!kept) {
        phase = 'idle';
        id = '';
        result = null;
        await _clear(job);
        return;
      }
      archiveRevision.value++;
      pauseRequested = false;
      result = value;
      phase = 'completed';
      if (_followup) _startReply(id);
      percent = 100;
      _checkpoint = {};
      notifyListeners();
      if (g == _generation) {
        try {
          await _retainCachedSource(job, scope, uri, cacheGeneration);
          await _clear(job);
        } catch (_) {
          if (g == _generation) error = '阅读结果已保存，重新打开时会重试清理临时文件';
        }
      }
    } catch (e) {
      if (g != _generation || phase == 'idle') return;
      if (e is VideoDurationExceeded) {
        await _rejectDuration(e, g, stored: phase != 'checkingDuration');
        if (g == _generation) onDurationExceeded?.call(e.message);
        return;
      }
      if (phase == 'checkingDuration') {
        error = videoError(e);
        if (isLocal) {
          _draftJob = id;
        } else {
          try {
            await _clear(id);
          } on PlatformException {
            // Startup also removes temporary jobs without a manifest.
          }
          if (g != _generation) return;
        }
        id = '';
        phase = 'idle';
        return;
      }
      if (suspended && !pauseRequested) {
        // Leave the last durable checkpoint intact while writes are frozen.
        // A committed restore retires this generation through _afterRestore.
        _waitingForDevice = true;
        phase = 'waiting';
        error = '';
        return;
      }
      if (e is _PauseAtBoundary ||
          pauseRequested &&
              !(e is PlatformException &&
                  {'no_space', 'source_changed'}.contains(e.code))) {
        pauseRequested = false;
        phase = 'paused';
        if (await _persist(updateChat: true)) committedCard();
        return;
      }
      pauseRequested = false;
      final changed = e is PlatformException && e.code == 'source_changed';
      if (e is PlatformException && e.code == 'media_unavailable') {
        _failedRouteRevision = reader?.networkRevision;
      }
      _waitingForForeground = e is PlatformException && e.code == 'foreground';
      var waiting = _waitingForForeground ||
          (e is PlatformException && e.code == 'network');
      if (!waiting &&
          !changed &&
          !(e is PlatformException && e.code == 'no_space') &&
          reader != null) {
        waiting =
            await _host.invokeMethod<bool>('connectedSession', {
              'session': reader.id,
            }) ==
            false;
      }
      if (g != _generation) return;
      result = null;
      phase = waiting
          ? 'waiting'
          : changed
          ? 'changed'
          : 'failed';
      if (waiting && e is PlatformException && e.code == 'network') {
        _vpnWaitReason = e.details;
      }
      error = waiting ? '' : videoError(e);
      try {
        if (await _persist(updateChat: true)) committedCard();
      } catch (_) {
        // A full disk can also reject a manifest write. Preserve the previous checkpoint.
        if (e is! PlatformException || e.code != 'no_space') rethrow;
      }
    } finally {
      await reader?.close();
      if (g == _generation) {
        _reader = null;
        if (phase == 'waiting' && !suspended && !_waitingForForeground) {
          await _host.invokeMethod<void>('waitForNetwork', {'mobile': mobile});
        } else {
          await _host.invokeMethod<void>('finishJob');
        }
        if (g == _generation) {
          _finishing = false;
          _stage(phase == 'waiting' ? shortStatus : '');
          if (phase == 'waiting') {
            _schedule();
          } else if (phase == 'failed' && _failedRouteRevision != null &&
              _lastRouteRevision != null && _failedRouteRevision != _lastRouteRevision) {
            await _change('waiting');
          }
        }
      }
    }
  }

  Future<void> _change(String next, {bool? network}) async {
    if (changing || _finishing) return;
    if (next == 'canceled') _replies.cancel();
    changing = true;
    final g = ++_generation;
    _retry?.cancel();
    final reader = _reader;
    _reader = null;
    pauseRequested = false;
    final stopping = network == false || next == 'paused'
        ? reader?.close()
        : null;
    if (network != null) mobile = network;
    phase = next;
    if (next != 'waiting') _waitingForForeground = false;
    error = '';
    _stage(
      next == 'paused'
          ? '已暂停下载'
          : next == 'canceled'
          ? '已取消'
          : shortStatus,
    );
    try {
      if (id.isNotEmpty && part != null) await _persist(updateChat: true);
      await (stopping ?? reader?.close());
      if (g != _generation) return;
      if (next == 'waiting' && !_waitingForForeground) {
        await _host.invokeMethod<void>('waitForNetwork', {'mobile': mobile});
      } else {
        await _host.invokeMethod<void>('finishJob');
      }
      if (g != _generation) return;
      if (next == 'canceled' && id.isNotEmpty) {
        await _clear(id);
        if (g != _generation) return;
        id = '';
        _resetClipOptions();
        if (isLocal) {
          _forgetLocal();
          listing = null;
          part = null;
        }
        _checkpoint = {};
      }
    } catch (e) {
      if (g != _generation) return;
      phase = 'failed';
      error = videoError(e);
    } finally {
      if (g == _generation) {
        changing = false;
        notifyListeners();
      }
    }
    if (phase == 'waiting') _schedule(immediate: true);
  }

  Future<void> setMobile(bool v) async {
    if (changing || phase == 'resolving' || phase == 'checkingDuration') return;
    if (pending) {
      await _change(phase == 'running' ? 'waiting' : phase, network: v);
    } else {
      mobile = v;
      notifyListeners();
      if (phase == 'idle' && !isLocal && part != null && sizeInfo == null)
        await _catalog(onlySize: true);
    }
  }

  Future<void> pause() async {
    if (!canRequestPause || pauseRequested) return;
    if (phase == 'waiting' || canPause && phase == 'running') {
      await _change('paused');
      return;
    }
    pauseRequested = true;
    notifyListeners();
    if (phase == 'running' && !_finishing) await _persist();
  }

  Future<void> resume() async {
    if (phase == 'catalogPaused') {
      phase = 'idle';
      _stage('');
      if (listing == null) {
        await resolve();
      } else if (part != null && sizeInfo == null) {
        await _catalog(onlySize: true);
      }
      return;
    }
    if (!changing && {'paused', 'failed', 'waiting'}.contains(phase)) {
      // A manual resume can reacquire the same archive after a role change.
      _readingOwner = null;
      await _run();
    }
  }

  Future<void> cancel() async {
    if (phase == 'checkingDuration') {
      final g = ++_generation;
      final reader = _reader, job = id;
      _reader = null;
      changing = true;
      try {
        await reader?.close();
        if (g != _generation) return;
        await _host.invokeMethod<void>('finishJob');
        if (g != _generation) return;
        if (isLocal) {
          _draftJob = job;
        } else {
          await _clear(job);
        }
      } finally {
        if (g == _generation) {
          id = '';
          changing = false;
          phase = 'idle';
          _stage('');
        }
      }
      return;
    }
    if (phase == 'catalogPaused' || phase == 'resolving') {
      final g = ++_generation;
      final reader = _reader;
      _reader = null;
      pauseRequested = false;
      phase = 'idle';
      resetInput();
      await reader?.close();
      if (g == _generation) notifyListeners();
      return;
    }
    if (pending) await _change('canceled');
  }

  Future<void> restart() async {
    if (phase != 'changed' || changing || _finishing || id.isEmpty) return;
    final generation = ++_generation;
    changing = true;
    notifyListeners();
    try {
      // Restart only failed transport state. This is still the same share,
      // with its original chat position, receipt and completed minute notes.
      await _host.invokeMethod<void>('resetChangedTransfer', {'job': id});
    } on PlatformException catch (e) {
      if (generation == _generation) error = videoError(e);
      return;
    } finally {
      if (generation == _generation) {
        changing = false;
        notifyListeners();
      }
    }
    if (generation == _generation) await _run();
  }
}
