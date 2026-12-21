part of 'singing_service.dart';

/// Only completed rows form the queue. Reopening the app or restoring a save
/// reconstructs pending work without importing a device path or credential.
class SongBackup extends ChangeNotifier {
  SongBackup._(this._songs);
  final SingingService _songs;
  static const _bridge = MethodChannel('little_whale/song_backup');
  bool configured = false, automatic = true, wifiOnly = true, busy = false;
  String message = '';
  bool _attached = false, _disposed = false, _autoRunning = false;
  int _generation = 0;
  Timer? _timer;
  SongCloudStore? _store;

  void _attach() {
    if (_attached || _disposed) return;
    _attached = true;
    _bridge.setMethodCallHandler((call) async {
      if (call.method != 'networkChanged' || _disposed) return;
      final generation = _generation;
      if (_autoRunning && !await _connected() &&
          _autoRunning && generation == _generation) {
        _cancel();
      }
      _schedule();
    });
    _schedule();
  }

  Future<bool> _connected() async {
    try {
      return await _bridge.invokeMethod<bool>(wifiOnly ? 'wifi' : 'online') == true;
    } catch (_) {
      return false;
    }
  }

  bool get _pending => _songs._jobs.values.any((j) => j.playable && !j.backedUp);

  void _schedule([Duration delay = const Duration(seconds: 3)]) {
    if (!_attached || _disposed) return;
    _timer?.cancel();
    if (!_pending) return;
    _timer = Timer(delay, () async {
      if (_disposed || !_pending) return;
      if (busy) {
        _schedule(const Duration(seconds: 20));
        return;
      }
      await uploadPending();
      if (_pending && automatic && configured) {
        _schedule(const Duration(minutes: 15));
      }
    });
  }

  void _cancel() {
    _generation++;
    _timer?.cancel();
    _store?.close();
  }

  @override
  void dispose() {
    _disposed = true;
    _cancel();
    if (_attached) _bridge.setMethodCallHandler(null);
    super.dispose();
  }

  void _publish(String result) {
    if (_disposed) return;
    message = result;
    notifyListeners();
  }

  Future<String> _settings() async {
    automatic = await _bridge.invokeMethod<bool>('auto') ?? true;
    wifiOnly = await _bridge.invokeMethod<bool>('wifiOnly') ?? true;
    final token = await _bridge.invokeMethod<String>('readToken') ?? '';
    configured = token.isNotEmpty;
    return token;
  }

  Future<void> load() async {
    try {
      await _songs.initialize();
      await _settings();
      if (!_disposed) notifyListeners();
    } catch (_) {
      _publish('无法读取歌曲备份设置，请重新保存 Token');
    }
  }

  Future<String> _save(String key, Object value, String result) async {
    if (busy || _disposed) return '正在处理歌曲备份，请稍后再试';
    busy = true;
    _publish('正在保存…');
    try {
      await _bridge.invokeMethod<void>(key, value);
      await _settings();
      _schedule();
    } catch (_) {
      result = '无法保存歌曲备份设置，请重试';
    } finally {
      busy = false;
    }
    _publish(result);
    return result;
  }

  Future<String> saveToken(String token) =>
      _save('saveToken', token.trim(), token.trim().isEmpty ? '已清除本机 Token' : 'Token 已保存在本机');
  Future<String> setAutomatic(bool enabled) =>
      _save('saveAuto', enabled, enabled ? '已开启自动上传' : '已关闭自动上传');
  Future<String> setWifiOnly(bool enabled) =>
      _save('saveWifiOnly', enabled, enabled ? '仅在 Wi-Fi 下自动上传' : '允许使用移动网络自动上传');
  Future<String> check() => _transfer(test: true);
  Future<String> uploadPending() => _transfer(upload: true, background: true);
  Future<String> uploadAll() => _transfer(upload: true);
  Future<String> downloadAll() => _transfer();
  Future<String> download(SingingJob job) => _transfer(one: job);

  void _require(int generation) {
    if (_disposed || _generation != generation) {
      throw const SongCloudFailure('存档或网络已变化，传输已停止');
    }
  }

  static const _stale = SongCloudFailure('歌曲记录已变化，请刷新后重试');

  SingingJob _current(SingingJob card, int generation) {
    _require(generation);
    final job = _songs.byId(card.id);
    if (job == null || job.attempt != card.attempt || job.status != 'completed' ||
        job.outputSha256 != card.outputSha256) throw _stale;
    return job;
  }

  Future<String> _transfer({
    SingingJob? one,
    bool upload = false,
    bool background = false,
    bool test = false,
  }) async {
    if (busy || _disposed) return '正在处理歌曲备份，请稍后再试';
    busy = true;
    _autoRunning = background;
    final generation = ++_generation;
    if (!background) _publish('正在连接 GitHub…');
    var result = '';
    var count = 0, missing = 0, skipped = 0, damaged = 0, invalid = 0;
    try {
      await _songs.initialize();
      await _songs._checkScope();
      final token = await _settings();
      _require(generation);
      if (background && (!automatic || !configured)) return result = message;
      if (!configured) throw const SongCloudFailure('请先在「数据与高级 → 歌曲云端备份」保存 Token');
      if (background && !await _connected()) {
        return result = wifiOnly ? '等待可用的 Wi-Fi' : '等待网络连接';
      }
      _require(generation);
      final store = _store = _songs._cloudStore(token);
      if (test) {
        await store.check();
        _require(generation);
        return result = '连接成功，已确认私有仓库可读';
      }
      final cards = one == null
          ? _songs.jobs.where((j) => j.status == 'completed').toList()
          : [_current(one, generation)];
      final verified = <String>{};
      for (final card in cards) {
        final job = _current(card, generation);
        if (upload && (!job.playable || (background && job.backedUp))) continue;
        if (!upload && !job.hasRecordingKey) {
          if (!job.playable) skipped++;
          continue;
        }
        final file = _songs._output(job);
        if (!upload && job.playable && await SingingService.recordingDuration(file, job) != null) {
          continue;
        }
        _publish('${upload ? "正在备份" : "正在下载"} · ${job.versionTitle}');
        try {
          if (upload) {
            if (!await _upload(job, file, generation, store, verified)) {
              damaged++;
              continue;
            }
          } else {
            await _download(job, file, generation, store);
          }
          count++;
        } on SongCloudFailure catch (error) {
          if (error.missing) {
            missing++;
          } else if (one == null && error.invalidRecording) {
            invalid++;
          } else {
            rethrow;
          }
        }
      }
      _require(generation);
      result = [
        if (upload) '已核对并备份 $count 首' else '已下载 $count 首',
        if (damaged > 0) '$damaged 首本地录音缺失或损坏，已跳过',
        if (invalid > 0) '$invalid 首录音校验失败，已跳过并保留原文件',
        if (missing > 0) '云端未找到 $missing 首',
        if (skipped > 0) '$skipped 首缺少校验值，需从有原件的设备补传后重新导出存档',
      ].join('，');
    } catch (error) {
      result = _generation != generation
          ? '存档或网络已变化，传输已停止'
          : error is SongCloudFailure ? error.message
          : error is FileSystemException ? '歌曲文件读写失败，请检查存储空间'
          : error is PlatformException ? '无法读取本机 Token，请重新保存'
          : '歌曲备份未完成，请稍后重试';
      if (count > 0) result = '已完成 $count 首，$result';
    } finally {
      _store?.close();
      _store = null;
      busy = _autoRunning = false;
      _publish(result);
    }
    return result;
  }

  Future<bool> _upload(SingingJob card, File file, int generation,
      SongCloudStore store, Set<String> verified) async {
    if (await SingingService.recordingDuration(file, card, refreshDigest: true) == null) {
      return false;
    }
    final digest = await SingingService._hashRecording(file);
    final fence = await _songs._captureOwner();
    if (fence == null) throw const SongCloudFailure('请在当前主设备上传');
    await _songs._checkScope();
    if (_autoRunning && !await _connected()) {
      throw const SongCloudFailure('网络已变化，等待下次自动上传');
    }
    _current(card, generation);
    if (!verified.contains(digest)) {
      await store.upload(digest, file);
      verified.add(digest);
    }
    await _songs._serial(() async {
      final live = _current(card, generation);
      if (live.backedUp) return;
      final updated = live.update(outputSha256: digest, cloudSha256: digest);
      final saved = await _songs._save(updated, _songs._scope,
        workFence: fence,
        guard: (txn) => SingingChatRecords.stillSame(txn, live),
      );
      if (!saved) throw _stale;
      _require(generation);
      _songs._refreshRecording(updated);
    });
    return true;
  }

  Future<void> _download(SingingJob card, File file, int generation,
      SongCloudStore store) async {
    final owner = card.backedUp ? null : await _songs._captureOwner();
    _current(card, generation);
    final temp = File('${file.path}.${const Uuid().v4()}.download');
    try {
      await store.download(card.outputSha256, temp);
      if (await SingingService.recordingDuration(temp, card, refreshDigest: true) == null) {
        throw const SongCloudFailure(
          '下载的歌曲校验失败，未替换本地文件',
          invalidRecording: true,
        );
      }
      // Never replay chat or enqueue a render. Serialize a restore/delete
      // against verification, recording metadata and the atomic rename.
      await _songs._serial(() async {
        final db = await _songs._db.database;
        await db.transaction((txn) async {
          final scope = await BrainWorkFence.value(txn, AppDatabase.videoRestoreScopeKey);
          final key = '${SingingService._prefix}${card.id}';
          final raw = await BrainWorkFence.value(txn, key);
          final saved = SingingService._decode(raw, '');
          if (scope != _songs._scope || saved == null || saved.status != 'completed' ||
              saved.id != card.id || saved.scope != card.scope ||
              saved.attempt != card.attempt || saved.outputSha256 != card.outputSha256) {
            throw _stale;
          }
          // Older snapshots may predate the successful upload. Only the
          // active device can backfill that fact. Merge into the current row
          // so a concurrent title edit is not lost. A failed rename rolls back.
          if (!saved.backedUp && owner != null && await owner.matches(txn)) {
            final row = jsonDecode(raw) as Map<String, dynamic>;
            row['cloudSha256'] = saved.outputSha256;
            await txn.update('settings', {'value': jsonEncode(row)},
                where: 'key = ?', whereArgs: [key]);
          }
          _current(card, generation);
          await temp.rename(file.path);
        });
        final live = _current(card, generation);
        _songs._refreshRecording(live.update(outputPath: file.path, cloudSha256: card.outputSha256));
      });
    } finally {
      await SingingService._discard(temp);
    }
  }
}
