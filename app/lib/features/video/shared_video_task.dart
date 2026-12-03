import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';
import '../../core/database/app_database.dart';
import '../../core/ai/deepseek_client.dart';
import '../../core/desire/desire_engine.dart';
import '../../core/desire/proactive_engine.dart';
import '../../core/diagnostics/model_usage_telemetry.dart';
import '../../core/diagnostics/video_reply_diagnostic.dart';
import '../../core/platform/android_bridge.dart';
import 'bili_source.dart';
import 'video_reader.dart';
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
    DeepSeekClient Function(Future<bool> Function() abortWhen)? createReplyClient,
  }) : _db = database ?? AppDatabase.instance,
       _createReplyClient = createReplyClient;
  final DeepSeekClient Function(Future<bool> Function() abortWhen)? _createReplyClient;
  final AppDatabase _db;
  StreamSubscription<String>? _scopeChanges;
  String _scope = '';
  int percent = 0;
  bool pauseRequested = false;
  BiliTracks? sizeInfo;
  bool _finishing = false;
  bool _followup = false;
  String get archiveScope => _scope;
  int? freeBytes;
  final archiveRevision = ValueNotifier<int>(0);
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
      _forgetLocal();
      id = '';
      _draftJob = draft;
      adopted = true;
      _localName = raw['filename'] as String? ?? '';
      _localUri = uri;
      localBytes = size;
      part = VideoPart(0, 0, '', (ms / 1000).round());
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
    'at': sharedAt,
    'source': isLocal ? 'local' : 'bili',
    if (isLocal) 'filename': _localName,
    if (!isLocal) 'bv': listing!.bvid,
    'title': listing!.title,
    if (!isLocal) 'author': listing!.author,
    if (!isLocal) 'cid': part!.cid,
    if (!isLocal) 'number': part!.number,
    if (!isLocal) 'part': part!.title,
    'seconds': part!.seconds,
    'note': sharedNote,
  };

  Future<bool> _archive(VideoReading reading) => records.complete(
    _scope,
    {
      ..._info,
      if (reading.suggestedTitle != null) 'title': reading.suggestedTitle,
      'reply': reading.reply,
      'metrics': reading.metrics,
    },
    reading.segments,
    reading.evidence,
  );

  final _replies = VideoShareReplyQueue();

  void _scheduleReceipt(String job) => _startReply(job, receipt: true);

  void _startReply(String job, {bool receipt = false}) {
    final scope = _scope;
    final trace = VideoReplyDiagnostic(_db, job, receipt: receipt);
    final queued = _replies.start(job: job, receipt: receipt,
      onStop: (reason) => trace.mark('stopped', reason),
      attempt: (current) async {
        bool valid() => current() && scope == _scope;
        if (!valid() || !await _db.brainWorkAllowed()) {
          trace.mark('stopped', valid() ? 'device_locked' : 'owner_changed');
          return VideoReplyAttempt.finished;
        }
        if (await _db.blockingGenerationJob() != null || await _db.isLocalLeaseHeld('chat_turn_lease')) {
          trace.mark('waiting', 'chat_busy');
          return VideoReplyAttempt.writerBusy;
        }
        final offer = await records.waitingResponse(DateTime.now(), direct:job, includeBusy:true);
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
          client.close();
        }
      },
    );
    if (queued) trace.mark('queued');
  }

  Future<void> deleteRecord(String job, String scope) async {
    await records.remove(job, scope);
    if (scope != _scope) return;
    if (job == id && phase == 'completed') resetInput();
    archiveRevision.value++;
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
  VideoReader? _reader;
  Future<void>? _ready;
  bool get busy => changing || phase == 'resolving' || phase == 'running';
  bool get pending => const {
    'running',
    'paused',
    'waiting',
    'failed',
    'changed',
  }.contains(phase);
  bool get locked => busy || pending || phase == 'catalogPaused';
  bool get showCard => id.isNotEmpty && (pending || phase == 'completed');
  String get shortStatus => switch (phase) {
    'paused' => '视频已暂停',
    'waiting' => mobile ? '视频等待网络' : '视频等待 Wi-Fi',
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
    try {
      await _host.invokeMethod<void>('discardBeforeScope', {'scope': scope});
    } on PlatformException {
      /* The new scope also fences the manifest after a restart. */
    }
  }

  void _afterRestore(String scope) {
    _replies.cancel();
    ++_generation;
    _forgetLocal();
    _finishing = false;
    _scope = scope;
    _retry?.cancel();
    final reader = _reader;
    _reader = null;
    if (reader != null) unawaited(reader.close().catchError((Object _) {}));
    unawaited(_discardBeforeScope(scope));
    pauseRequested = false;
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
    _replies.cancel();
    _scopeChanges?.cancel();
    _retry?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    link.dispose();
    note.dispose();
    cardTime.dispose();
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
      final a = call.arguments;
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
        final pending = await records.waitingResponse(now, includeBusy:true);
        if (pending != null && generation == _generation &&
            now.millisecondsSinceEpoch - ((pending['read_at'] ?? pending['at']) as int) <= const Duration(hours:2).inMilliseconds) {
          _startReply(pending['id'] as String);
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
      percent = (v['percent'] as int? ?? 0).clamp(0, 100);
      _advance(_analysisPercent(_checkpoint));
      error = v['error'] ?? '';
      if (phase == 'completed') {
        result = VideoReading(
          v['reply'],
          List<String>.from(v['segments']),
          v['metrics'],
          List<String>.from(v['evidence'] ?? const []),
          v['suggestedTitle'],
        );
        final job = id;
        final kept = await _archive(result!);
        if (generation != _generation) return;
        if (!kept) {
          id = '';
          result = null;
          phase = 'idle';
        }
        archiveRevision.value++;
        if (kept && _followup) _startReply(job);
        await _clear(job);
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
        if (_followup) _scheduleReceipt(id);
        if (phase == 'waiting') _schedule(immediate: true);
      }
    } catch (e) {
      if (generation == _generation) error = videoError(e);
    } finally {
      if (generation == _generation) notifyListeners();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && phase == 'waiting')
      _schedule(immediate: true);
  }

  static int _analysisPercent(Map<String, dynamic> data) {
    final duration = data['duration'] as int? ?? 0;
    if (duration <= 0) return 0;
    final count = (data['segments'] as List?)?.length ?? 0;
    return 30 + (65 * (count * 60000 / duration).clamp(0, 1)).floor();
  }

  Future<bool> _persist({
    bool completed = false,
    VideoReading? reading,
    bool updateChat = false,
  }) async {
    final v = listing!, p = part!, r = reading ?? result;
    final info = _info, scope = _scope, savedPhase = phase;
    await _host.invokeMethod<void>('saveJob', {
      'value': jsonEncode({
        'id': id,
        'at': sharedAt,
        'scope': _scope,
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
        'link': link.text,
        'note': sharedNote,
        'mobile': mobile,
        'uniform': uniform,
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
    _forgetLocal();
    if (id.isNotEmpty || phase == 'canceled') mobile = false;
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
    if (cid == null || locked) return;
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
      reader = await VideoReader.begin(mobile: mobile);
      if (g != _generation) return;
      _reader = reader;
      if (pauseRequested) return;
      if (!onlySize) {
        final value = await reader.source.resolve(link.text);
        if (g != _generation) return;
        listing = value;
        part = value.initial;
        if (part == null) error = '链接指定的分 P 不在当前目录，请重新选择';
      }
      if (part != null && !pauseRequested) {
        try {
          final free = await _host.invokeMethod<int>('availableSpace');
          if (g != _generation || pauseRequested) return;
          freeBytes = free;
          final tracks = await reader.source.tracks(listing!.bvid, part!);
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

  Future<void> read({VoidCallback? onShared}) async {
    if (locked || part == null) return;
    _replies.cancel();
    percent = 0;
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
    await _run(onShared: onShared);
  }

  void _schedule({bool immediate = false}) {
    _retry?.cancel();
    _retry = Timer(
      immediate ? Duration.zero : const Duration(seconds: 5),
      () async {
        if (phase != 'waiting' || changing) return;
        final g = _generation;
        try {
          final available = await _host.invokeMethod<bool>('network', {
            'mobile': mobile,
          });
          if (g != _generation || phase != 'waiting' || changing) return;
          if (available == true) {
            await _run();
            return;
          }
        } catch (_) {
          /* The Android host can be between activities. */
        }
        if (g == _generation && phase == 'waiting') _schedule();
      },
    );
  }

  Future<void> _run({VoidCallback? onShared}) async {
    _retry?.cancel();
    final g = ++_generation;
    phase = 'running';
    error = '';
    pauseRequested = false;
    _stage('正在准备阅读');
    VideoReader? reader;
    var cardCommitted = false;
    void committedCard() {
      if (cardCommitted || g != _generation) return;
      cardCommitted = true;
      if (_followup) _scheduleReceipt(id);
      onShared?.call();
    }
    try {
      final stored = await _persist(updateChat: true);
      if (g != _generation) return;
      if (!stored) {
        if (isLocal) _draftJob = id;
        id = '';
        phase = 'idle';
        error = '本次分享未能登记，存档或最近的分享记录已变化。';
        return;
      }
      committedCard();
      if (pauseRequested) throw const _PauseAtBoundary();
      reader = await VideoReader.begin(
        job: id,
        mobile: mobile,
        localUri: _localUri,
      );
      if (g != _generation) return;
      _reader = reader;
      final value = await reader.read(
        listing!,
        part!,
        sharedNote.trim(),
        uniform,
        (s) {
          if (g == _generation) _stage(s);
        },
        local: isLocal,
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
          _checkpoint = data;
          _advance(_analysisPercent(data));
          await _persist();
        },
      );
      if (g != _generation) return;
      _finishing = true;
      await _persist(completed: true, reading: value);
      if (g != _generation) return;
      final kept = await _archive(value);
      if (g != _generation) return;
      if (!kept) {
        phase = 'idle';
        id = '';
        result = null;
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
          await _clear(id);
        } catch (_) {
          if (g == _generation) error = '阅读结果已保存，重新打开时会重试清理临时文件';
        }
      }
    } catch (e) {
      if (g != _generation) return;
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
      var waiting =
          e is PlatformException && {'network', 'foreground'}.contains(e.code);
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
        if (phase != 'waiting') await _host.invokeMethod<void>('finishJob');
        if (g == _generation) {
          _finishing = false;
          _stage(phase == 'waiting' ? shortStatus : '');
          if (phase == 'waiting') _schedule();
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
      if (next != 'waiting') await _host.invokeMethod<void>('finishJob');
      if (g != _generation) return;
      if (next == 'canceled' && id.isNotEmpty) {
        await _clear(id);
        if (g != _generation) return;
        id = '';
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
    if (changing || phase == 'resolving') return;
    if (pending) {
      await _change(phase == 'running' ? 'waiting' : phase, network: v);
    } else {
      mobile = v;
      notifyListeners();
      if (phase == 'idle' && part != null && sizeInfo == null)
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
    if (!changing && {'paused', 'failed', 'waiting'}.contains(phase))
      await _run();
  }

  Future<void> cancel() async {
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
    if (phase != 'changed') return;
    await cancel();
    if (phase == 'canceled') await read();
  }
}
