import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show Endian;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../../core/database/app_database.dart';
import 'singing_model_store.dart';
import 'singing_models.dart';
import 'song_source.dart';

export 'singing_models.dart';

class SingingService extends ChangeNotifier with WidgetsBindingObserver {
  SingingService({
    AppDatabase? database,
    Future<Directory> Function()? supportDirectory,
    Future<Directory> Function()? cacheDirectory,
    SongSource? source,
  }) : _db = database ?? AppDatabase.instance,
       _support = supportDirectory ?? getApplicationSupportDirectory,
       _temp = cacheDirectory ?? getTemporaryDirectory,
       _source = source ?? SongSource();

  static final instance = SingingService();
  static const _channel = MethodChannel('com.aicompanion.localfirst/singing');
  static const _prefix = 'singing_record_v1:';
  static const _missingModel = '请先在「能力 → 唱歌记录」导入歌声模型包，再重试。';
  final AppDatabase _db;
  final Future<Directory> Function() _support, _temp;
  final SongSource _source;
  final _jobs = <String, SingingJob>{};
  late Directory _songs, _cache;
  late File _workerMarker;
  late SingingModelStore _models;
  SingingPack? _pack;
  StreamSubscription<String>? _restores;
  Future<void>? _ready;
  Future<void> _operations = Future<void>.value();
  String _scope = '';
  String? _running;
  int _epoch = 0;
  bool _modelBusy = false, _closed = false;

  List<SingingJob> get jobs =>
      _jobs.values.toList()..sort((a, b) => b.createdAt.compareTo(a.createdAt));
  SingingJob? byId(String id) => _jobs[id];
  bool get hasModel => _pack != null;
  String get modelName => _pack?.name ?? '';
  int get modelBytes => _pack?.bytes ?? 0;
  bool get modelBusy => _modelBusy;
  bool get busy => _running != null || _jobs.values.any((job) => job.active);

  // A background chat engine can describe an accepted request without starting
  // a second scheduler or assuming that its own process has the song file.
  static Future<SingingJob?> readForRequest(String requestId) async {
    final value = await AppDatabase.instance.getSetting(
      '$_prefix${SingingJob.idForRequest(requestId)}',
    );
    return _decode(value, '');
  }

  static SingingJob? _decode(String? value, String path) {
    if (value == null) return null;
    try {
      return SingingJob.fromMap(
        jsonDecode(value) as Map<String, dynamic>,
        path,
      );
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }

  Future<T> _serial<T>(Future<T> Function() action) {
    final next = _operations.then((_) => action());
    _operations = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  Future<void> initialize() => _ready ??= _prepare().catchError((Object e) {
    _ready = null;
    throw e;
  });

  Future<void> _prepare() async {
    final root = (await _support()).path;
    _models = SingingModelStore(Directory('$root/singing/models'));
    _songs = await Directory('$root/singing/songs').create(recursive: true);
    _cache = await Directory(
      '${(await _temp()).path}/singing',
    ).create(recursive: true);
    _workerMarker = File('$root/singing/native-attempt');
    _pack = await _models.recover();
    // A fresh restore scope is committed by restoreBackup in the same SQLite
    // transaction as the chat/record rollback. Fence this engine immediately.
    if (_restores == null) {
      WidgetsBinding.instance.addObserver(this);
      _restores = _db.videoRestoreScopes.listen(_restored);
    }
    await _serial(_recover);
  }

  void _restored(String scope) {
    if (_closed || _scope == scope) return;
    _epoch++;
    _scope = scope;
    _jobs.clear();
    notifyListeners();
    unawaited(
      _serial(_recover).catchError((Object e) {
        debugPrint('Singing recovery: ${e.runtimeType}');
        // Retrying reconciles the same private worker marker.
        _ready = null;
      }),
    );
  }

  Future<void> _checkScope() async {
    final epoch = _epoch;
    final scope = await _db.getSetting(AppDatabase.videoRestoreScopeKey) ?? '';
    if (epoch == _epoch) _restored(scope);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_closed) {
      unawaited(
        _checkScope().catchError((Object e) {
          debugPrint('Singing scope: ${e.runtimeType}');
        }),
      );
    }
  }

  // The Android foreground worker can outlive its Flutter process, even when
  // restoring a snapshot erased every DB row referencing it. Never sweep its
  // open output or let a replacement worker start until cancellation completes.
  Future<void> _drainWorker() async {
    if (!await _workerMarker.exists()) return;
    final attempt = await _workerMarker.readAsString();
    if (!await _hostStop(attempt, wait: const Duration(seconds: 45))) {
      throw StateError('上一首歌还在结束，请稍后重试');
    }
    await _discard(_workerMarker);
  }

  Future<void> _recover() async {
    final epoch = _epoch;
    await _drainWorker();
    final db = await _db.database;
    final scope = await _db.getSetting(AppDatabase.videoRestoreScopeKey) ?? '';
    final rows = await db.query(
      'settings',
      columns: ['key', 'value'],
      where: 'key GLOB ?',
      whereArgs: ['$_prefix*'],
    );
    if (epoch != _epoch || _closed) return;
    _scope = scope;
    _jobs.clear();
    final kept = <String>{};
    for (final row in rows) {
      var job = _decode(row['value'] as String?, _songs.path);
      if (job == null || row['key'] != '$_prefix${job.id}') continue;
      final original = job;
      if (job.active) {
        final out = _output(job);
        int? duration;
        if (job.status == 'running' && job.scope == scope) {
          duration = await _waveDuration(out);
          if (duration == null) {
            // Android publishes a closed complete mix to this exact attempt
            // by rename. Flutter may die before it moves it to its final name.
            final part = _partial(job);
            duration = await _waveDuration(part);
            if (epoch != _epoch || _closed) return;
            if (duration != null) await part.rename(out.path);
          }
        }
        if (duration != null) {
          job = job.update(
            status: 'completed',
            stage: '已完成',
            progress: 1,
            outputPath: out.path,
            durationMs: duration,
            error: '',
          );
        } else {
          job = job.update(
            status: 'interrupted',
            stage: '已中断',
            error: '上次生成中断，可以在这张卡片上重试。',
          );
        }
      } else if (job.playable &&
          await _waveDuration(File(job.outputPath)) == null) {
        job = job.update(
          status: 'failed',
          stage: '音频不在本机',
          error: '这条记录已恢复，歌曲文件不在本机，可以重新生成。',
          outputPath: '',
        );
      }
      if (epoch != _epoch || _closed) return;
      if (job.playable) kept.add(job.outputPath);
      if (identical(original, job)) {
        _jobs[job.id] = job;
      } else if (!await _save(job, scope)) {
        return;
      }
    }
    // This directory contains only this feature's outputs. On rollback, test
    // songs which have disappeared from the restored index release their space.
    for (final entry in await _songs.list(followLinks: false).toList()) {
      if (epoch != _epoch || _closed) return;
      if (entry is File && !kept.contains(entry.path)) await _discard(entry);
    }
    for (final entry in await _cache.list(followLinks: false).toList()) {
      if (epoch != _epoch || _closed) return;
      if (entry is Directory) await _discard(entry);
    }
    if (epoch == _epoch && !_closed) notifyListeners();
  }

  Future<bool> _save(
    SingingJob job,
    String scope, {
    bool requireUserTurn = false,
  }) async {
    if (scope != _scope || _closed) return false;
    final ok = await _db.setSettingsAtomically(
      {'$_prefix${job.id}': jsonEncode(job.toMap())},
      guardKey: AppDatabase.videoRestoreScopeKey,
      expectedGuardValue: scope,
      sourceGuard: requireUserTurn
          ? (txn) async {
              final rows = await txn.rawQuery(
                "SELECT 1 FROM messages WHERE id = ? AND role = 'user' LIMIT 1",
                [job.requestId],
              );
              return rows.isNotEmpty;
            }
          : null,
    );
    if (ok && scope == _scope && !_closed) {
      _jobs[job.id] = job;
      return true;
    }
    if (!ok) await _checkScope();
    return false;
  }

  Future<void> _beginModelOperation() async {
    await initialize();
    await _serial(() async {
      if (busy || _modelBusy) throw StateError('请等当前任务结束后再管理模型');
      _modelBusy = true;
      notifyListeners();
    });
  }

  Future<void> importModel() async {
    await _beginModelOperation();
    try {
      final path = await _channel.invokeMethod<String>('pickPack');
      if (path == null) return;
      final zip = File(path);
      try {
        _pack = await _models.install(zip);
      } finally {
        await _discard(zip);
      }
    } finally {
      _modelBusy = false;
      notifyListeners();
      _kick();
    }
  }

  Future<void> removeModel() async {
    await _beginModelOperation();
    try {
      await _models.remove();
      _pack = null;
    } finally {
      _modelBusy = false;
      notifyListeners();
    }
  }

  Future<SingingJob> enqueueFromChat(
    String title, {
    required String requestId,
    bool aCappella = false,
  }) async {
    await initialize();
    title = title.trim();
    if (title.isEmpty ||
        title.length > 200 ||
        requestId.trim().isEmpty ||
        requestId.length > 512) {
      throw const FormatException('歌名或点歌消息无效');
    }
    final epoch = _epoch;
    return _serial(() async {
      if (epoch != _epoch) throw StateError('存档已切换');
      final id = SingingJob.idForRequest(requestId);
      final existing = byId(id);
      if (existing != null) return existing;
      final job = SingingJob(
        id: id,
        requestId: requestId,
        title: title,
        aCappella: aCappella,
        scope: _scope,
        attempt: const Uuid().v4(),
        createdAt: DateTime.now().millisecondsSinceEpoch,
      );
      return _queue(job, requireUserTurn: true);
    });
  }

  Future<SingingJob> _queue(
    SingingJob job, {
    bool requireUserTurn = false,
  }) async {
    final next = _modelBusy
        ? job.update(
            status: 'failed',
            stage: '模型处理中',
            error: '正在管理歌声模型包，请在操作结束后重试。',
          )
        : !hasModel
        ? job.update(status: 'failed', stage: '等待导入模型', error: _missingModel)
        : job;
    if (!await _save(next, _scope, requireUserTurn: requireUserTurn)) {
      throw StateError('点歌消息已移除或存档已切换');
    }
    notifyListeners();
    _kick();
    return next;
  }

  Future<void> retry(String id) async {
    await initialize();
    await _serial(() async {
      final job = byId(id);
      if (job == null || job.active || job.playable) return;
      final next = SingingJob(
        id: job.id,
        requestId: job.requestId,
        title: job.title,
        aCappella: job.aCappella,
        createdAt: job.createdAt,
        scope: _scope,
        attempt: const Uuid().v4(),
      );
      await _queue(next);
    });
  }

  Future<void> cancel(String id) async {
    await initialize();
    await _serial(() async {
      final job = byId(id);
      if (job == null || !job.active) return;
      if (!await _save(
        job.update(status: 'cancelled', stage: '已取消', error: ''),
        _scope,
      )) {
        return;
      }
      notifyListeners();
      if (_running == job.attempt) await _hostStop(job.attempt);
    });
  }

  Future<void> deleteRecord(String id) async {
    await initialize();
    await _serial(() async {
      final job = byId(id);
      if (job == null) return;
      if (job.active || _running == job.attempt) {
        throw StateError('请先取消并等待当前任务结束');
      }
      if (!await _db.setSettingsAtomically(
        {},
        guardKey: AppDatabase.videoRestoreScopeKey,
        expectedGuardValue: _scope,
        sourceGuard: (txn) async {
          await txn.delete(
            'settings',
            where: 'key = ?',
            whereArgs: ['$_prefix$id'],
          );
          return true;
        },
      )) {
        return;
      }
      _jobs.remove(id);
      notifyListeners();
      await _discard(_output(job));
    });
  }

  void _kick() {
    if (_running != null || _closed || _modelBusy) return;
    final queued = jobs.reversed.where((job) => job.status == 'queued');
    if (queued.isEmpty) return;
    final job = queued.first;
    _running = job.attempt;
    // begin() is reached on the same UI operation that accepted the request.
    unawaited(_run(job));
  }

  bool _owned(SingingJob job) =>
      !_closed &&
      _scope == job.scope &&
      byId(job.id)?.attempt == job.attempt &&
      byId(job.id)?.active == true;

  Future<bool> _change(
    SingingJob owner,
    SingingJob Function(SingingJob) change,
  ) => _serial(() async {
    if (!_owned(owner)) return false;
    final ok = await _save(change(byId(owner.id)!), owner.scope);
    if (ok) notifyListeners();
    return ok;
  });

  File _output(SingingJob job) =>
      File('${_songs.path}/${job.id}.${job.attempt}.wav');
  File _partial(SingingJob job) =>
      File('${_songs.path}/${job.id}.${job.attempt}.part');

  static Future<void> _discard(FileSystemEntity entry) async {
    try {
      if (await entry.exists()) await entry.delete(recursive: true);
    } on FileSystemException {
      /* Reclamation retries when records are reconciled. */
    }
  }

  // Mirrors the native renderer's fixed canonical PCM16 WAV header. Check the
  // physical length, format and complete frames before publishing any artifact.
  static Future<int?> _waveDuration(File file) async {
    if (!await file.exists()) return null;
    final stream = await file.open();
    try {
      final header = await stream.read(44);
      if (header.length != 44) return null;
      final fields = ByteData.sublistView(header);
      int u16(int offset) => fields.getUint16(offset, Endian.little);
      int u32(int offset) => fields.getUint32(offset, Endian.little);
      bool tag(int offset, String name) =>
          ascii.decode(
            header.sublist(offset, offset + 4),
            allowInvalid: true,
          ) ==
          name;
      final channels = u16(22),
          block = u16(32),
          rate = u32(24),
          bytes = u32(40);
      if (!tag(0, 'RIFF') ||
          !tag(8, 'WAVE') ||
          !tag(12, 'fmt ') ||
          !tag(36, 'data') ||
          u32(16) != 16 ||
          u16(20) != 1 ||
          (channels != 1 && channels != 2) ||
          rate != 44100 ||
          u16(34) != 16 ||
          block != channels * 2 ||
          u32(28) != rate * block ||
          bytes <= 0 ||
          bytes % block != 0 ||
          u32(4) != 36 + bytes ||
          await stream.length() != 44 + bytes) {
        return null;
      }
      return (bytes ~/ block) * 1000 ~/ rate;
    } finally {
      await stream.close();
    }
  }

  static Future<bool> _hostStop(
    String attempt, {
    Duration wait = const Duration(seconds: 3),
  }) async {
    try {
      await _channel
          .invokeMethod<void>('cancel', {'jobId': attempt})
          .timeout(wait);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _run(SingingJob job) async {
    final arg = {'jobId': job.attempt};
    final work = Directory('${_cache.path}/${job.attempt}');
    final out = _output(job);
    final part = _partial(job);
    Timer? poll;
    bool reading = false;
    try {
      final claimed = await _serial(() async {
        if (!_owned(job)) return false;
        await _drainWorker();
        final pending = File('${_workerMarker.path}.new');
        await pending.writeAsString(job.attempt, flush: true);
        await pending.rename(_workerMarker.path);
        if (!_owned(job)) return false;
        await _channel
            .invokeMethod<void>('begin', arg)
            .timeout(const Duration(seconds: 30));
        return true;
      });
      if (!claimed) return;
      if (!await _change(
        job,
        (j) => j.update(status: 'running', stage: '正在找歌', progress: .02),
      )) {
        return;
      }
      await work.create(recursive: true);
      final track = await _source.download(
        title: job.title,
        directory: work,
        isCancelled: () => !_owned(job),
      );
      if (!await _change(
        job,
        (j) => j.update(
          sourceTitle: track.title,
          artist: track.artist,
          provider: track.provider,
          pageUrl: track.pageUrl,
          isPreview: track.isPreview,
          stage: '正在准备音轨',
          progress: .14,
        ),
      )) {
        return;
      }
      poll = Timer.periodic(const Duration(seconds: 1), (_) async {
        if (reading || !_owned(job)) return;
        reading = true;
        try {
          final result = await _channel.invokeMapMethod<String, dynamic>(
            'status',
            arg,
          );
          if (result == null || !_owned(job)) return;
          final stage = const {
            'decode': '正在解码',
            'separate': '正在分离人声与伴奏',
            'convert': '正在用歌声模型演唱',
            'mix': '正在合成音频',
          }[result['stage']];
          if (stage == null) return;
          final fraction = ((result['progress'] as num?)?.toDouble() ?? 0)
              .clamp(0, 1);
          final progress = .15 + .84 * fraction;
          final current = byId(job.id)!;
          if (stage == current.stage && progress <= current.progress) return;
          _jobs[job.id] = current.update(
            stage: stage,
            progress: progress.clamp(current.progress, 1).toDouble(),
          );
          notifyListeners();
        } catch (_) {
          /* render reports terminal errors; polling is advisory. */
        } finally {
          reading = false;
        }
      });
      final rendered = await _channel
          .invokeMapMethod<String, dynamic>('render', {
            ...arg,
            'modelDir': _models.current.path,
            'inputPath': track.file.path,
            'outputPath': part.path,
            'aCappella': job.aCappella,
          });
      poll.cancel();
      if (!_owned(job)) return;
      final duration = await _waveDuration(part);
      if (rendered?['path'] != part.path || duration == null) {
        throw const FormatException('生成未返回可播放的 WAV 文件');
      }
      await part.rename(out.path);
      final kept = await _change(
        job,
        (j) => j.update(
          status: 'completed',
          stage: '已完成',
          progress: 1,
          outputPath: out.path,
          durationMs: duration,
        ),
      );
      if (!kept) await _discard(out);
    } catch (e) {
      try {
        await _change(
          job,
          (j) => j.update(status: 'failed', stage: '生成失败', error: _error(e)),
        );
      } catch (_) {
        // A full or unavailable database may reject the failure checkpoint too.
        // Retire the UI attempt to avoid rerunning a still-queued song in a loop.
        if (_owned(job)) {
          _jobs[job.id] = byId(
            job.id,
          )!.update(status: 'failed', stage: '无法保存记录', error: '请检查剩余空间后重试。');
        }
      }
    } finally {
      poll?.cancel();
      var ended = false;
      try {
        await _channel
            .invokeMethod<void>('end', arg)
            .timeout(const Duration(seconds: 3));
        ended = true;
      } catch (_) {
        /* The next owner drains the marker before opening the engine. */
      }
      await _serial(() async {
        if (ended) {
          if (await _workerMarker.exists() &&
              await _workerMarker.readAsString() == job.attempt) {
            await _discard(_workerMarker);
          }
          await _discard(part);
          await _discard(work);
        }
      });
      _running = null;
      if (!_closed) {
        notifyListeners();
        _kick();
      }
    }
  }

  static String _error(Object e) => switch (e) {
    PlatformException p =>
      p.message?.trim().isNotEmpty == true ? p.message! : '手机上的歌声引擎未能完成这一步',
    FileSystemException _ => '无法读写歌曲文件，请检查剩余存储空间',
    FormatException f => f.message,
    SongSourceException s => s.toString(),
    _ => '唱歌任务中断，可以重试',
  };

  @override
  void dispose() {
    _closed = true;
    if (_restores != null) WidgetsBinding.instance.removeObserver(this);
    _restores?.cancel();
    final attempt = _running;
    if (attempt != null) unawaited(_hostStop(attempt));
    super.dispose();
  }
}
