import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';
import '../../core/database/app_database.dart';
import 'bili_source.dart';
import 'video_reader.dart';

/// One job per installation. Only the selected part and its local reading
/// checkpoint are durable; CDN URLs and model credentials are never serialized.
class SharedVideoTask extends ChangeNotifier with WidgetsBindingObserver {
  SharedVideoTask({AppDatabase? database})
    : _db = database ?? AppDatabase.instance;
  final AppDatabase _db;
  StreamSubscription<String>? _scopeChanges;
  String _scope = '';
  int percent = 0;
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
  bool get locked => busy || pending;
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
    ++_generation;
    _scope = scope;
    _retry?.cancel();
    final reader = _reader;
    _reader = null;
    if (reader != null) unawaited(reader.close().catchError((Object _) {}));
    unawaited(_discardBeforeScope(scope));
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
    _scopeChanges?.cancel();
    _retry?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    link.dispose();
    note.dispose();
    cardTime.dispose();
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
    });
    try {
      final scope =
          await _db.getSetting(AppDatabase.videoRestoreScopeKey) ?? '';
      if (generation != _generation) return;
      _scope = scope;
      final raw = await _host.invokeMethod<String>('loadJob');
      if (generation != _generation || raw == null || raw.isEmpty) return;
      final v = jsonDecode(raw);
      if ((v['scope'] ?? '') != scope) {
        await _discardBeforeScope(scope);
        return;
      }
      id = v['id'];
      sharedAt = v['at'];
      sharedNote = v['note'];
      phase = v['phase'];
      if (phase == 'canceled') {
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
      listing = VideoListing(v['bv'], v['title'], [p], p.number);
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
        );
        await _clear(id);
      } else if (phase == 'running' || phase == 'waiting') {
        phase = 'waiting';
        _schedule(immediate: true);
      }
      if (phase == 'paused') status = '已暂停下载';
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

  Future<void> _persist({bool completed = false, VideoReading? reading}) {
    final v = listing!, p = part!, r = reading ?? result;
    return _host.invokeMethod<void>('saveJob', {
      'value': jsonEncode({
        'id': id,
        'at': sharedAt,
        'scope': _scope,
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
          'metrics': r.metrics,
        },
      }),
    });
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
    if (id.isNotEmpty || phase == 'canceled') mobile = false;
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
    part = listing!.parts.firstWhere((p) => p.cid == cid);
    result = null;
    id = '';
    phase = 'idle';
    error = '';
    notifyListeners();
  }

  void setUniform(bool value) {
    if (!locked) {
      uniform = value;
      notifyListeners();
    }
  }

  Future<void> resolve() async {
    if (locked) return;
    phase = 'resolving';
    error = '';
    final g = ++_generation;
    _stage('正在读取分 P 目录');
    VideoReader? reader;
    try {
      reader = await VideoReader.begin(mobile: mobile);
      if (g != _generation) return;
      _reader = reader;
      final value = await reader.source.resolve(link.text);
      if (g != _generation) return;
      listing = value;
      part = value.initial;
      if (part == null) error = '链接指定的分 P 不在当前目录，请重新选择';
    } catch (e) {
      if (g == _generation) error = videoError(e);
    } finally {
      await reader?.close();
      if (g == _generation) {
        _reader = null;
        phase = 'idle';
        _stage('');
      }
    }
  }

  Future<void> read() async {
    if (locked || part == null) return;
    percent = 0;
    id = const Uuid().v4();
    sharedAt = DateTime.now().millisecondsSinceEpoch;
    sharedNote = note.text;
    _checkpoint = {};
    result = null;
    await _run();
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

  Future<void> _run() async {
    _retry?.cancel();
    final g = ++_generation;
    phase = 'running';
    error = '';
    _stage('正在准备阅读');
    VideoReader? reader;
    try {
      await _persist();
      if (g != _generation) return;
      reader = await VideoReader.begin(job: id, mobile: mobile);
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
        checkpoint: _checkpoint,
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
      await _persist(completed: true, reading: value);
      if (g != _generation) return;
      result = value;
      phase = 'completed';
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
      final changed = e is PlatformException && e.code == 'source_changed';
      var waiting =
          e is PlatformException && {'network', 'foreground'}.contains(e.code);
      if (!waiting && !changed && reader != null) {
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
      await _persist();
    } finally {
      await reader?.close();
      if (g == _generation) {
        _reader = null;
        if (phase != 'waiting') await _host.invokeMethod<void>('finishJob');
        if (g == _generation) {
          _stage(phase == 'waiting' ? shortStatus : '');
          if (phase == 'waiting') _schedule();
        }
      }
    }
  }

  Future<void> _change(String next, {bool? network}) async {
    if (changing) return;
    changing = true;
    final g = ++_generation;
    _retry?.cancel();
    final reader = _reader;
    _reader = null;
    final stopping = network == false ? reader?.close() : null;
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
      if (id.isNotEmpty) await _persist();
      await (stopping ?? reader?.close());
      if (g != _generation) return;
      if (next != 'waiting') await _host.invokeMethod<void>('finishJob');
      if (g != _generation) return;
      if (next == 'canceled' && id.isNotEmpty) {
        await _clear(id);
        if (g != _generation) return;
        id = '';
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
    }
  }

  Future<void> pause() async {
    if (canPause && phase == 'running') await _change('paused');
  }

  Future<void> resume() async {
    if (!changing && {'paused', 'failed', 'waiting'}.contains(phase))
      await _run();
  }

  Future<void> cancel() async {
    if (pending || phase == 'resolving') await _change('canceled');
  }

  Future<void> restart() async {
    if (phase != 'changed') return;
    await cancel();
    if (phase == 'canceled') await read();
  }
}
