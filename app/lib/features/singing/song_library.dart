part of 'singing_service.dart';

/// A device-local opt-in and URI cache, deliberately outside portable settings.
/// Only a current, completed recording may supply or consume a WAV.
class SongLibrary extends ChangeNotifier {
  SongLibrary._(this._songs);

  final SingingService _songs;
  static const _channel = MethodChannel('ai_companion/song_library');
  static const _table = 'device_song_library_v1';
  static const _switch = 'enabled';
  int _generation = 0;
  bool _pending = false;
  bool _queued = false;
  bool busy = false;
  String message = '';

  /// Read-only backup probes do not start the singer or its automatic
  /// publishing queue. Android only searches our Downloads rows and the
  /// previously authorized directory, even after automatic saving is off.
  static Future<bool> verifyForBackup(SingingJob job) => _readForBackup(job);

  /// The caller owns the unique .wav.<uuid>.local staging file and must
  /// validate it against the record before committing it, then clean it up.
  static Future<bool> copyForBackup(SingingJob job, File target) =>
      _readForBackup(job, target);

  static Future<bool> _readForBackup(SingingJob job, [File? target]) async {
    if (!job.hasRecordingKey) return false;
    try {
      return await _channel.invokeMethod<bool>(
        target == null ? 'verify' : 'copyTo',
        {
          'sha256': job.outputSha256,
          if (target != null) 'path': target.path,
        },
      ) == true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<bool> get supported async {
    try {
      return await _channel.invokeMethod<bool>('supported') == true;
    } on MissingPluginException {
      return false;
    }
  }

  Future<String?> _entry(DatabaseExecutor sql, String key) async {
    final rows = await sql.query(_table, where: 'sha=?', whereArgs: [key]);
    return rows.isEmpty ? null : rows.single['uri'] as String;
  }

  Future<String?> _consent() async {
    final sql = await _songs._db.database;
    final tables = await sql.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", [_table],
    );
    if (tables.isEmpty) return null;
    return _entry(sql, _switch);
  }

  Future<bool> get enabled async => (await _consent()) != null;

  Future<void> setEnabled(bool on) async {
    if (on && !await supported) throw UnsupportedError('本机暂不支持歌曲库');
    final sql = await _songs._db.database;
    await sql.execute('CREATE TABLE IF NOT EXISTS $_table '
        '(sha TEXT PRIMARY KEY, uri TEXT NOT NULL)');
    if (on) {
      await sql.rawInsert('INSERT OR IGNORE INTO $_table VALUES (?,?)',
          [_switch, const Uuid().v4()]);
      await sync();
    } else {
      _cancel();
      await sql.delete(_table, where: 'sha=?', whereArgs: [_switch]);
      _publish('已关闭，已有副本保留在下载目录。');
    }
  }

  Future<bool> pickDirectory() async {
    if (busy) return false;
    final ok = await _channel.invokeMethod<bool>('pickDirectory') == true;
    if (ok && !_songs._closed && await enabled) await sync();
    return ok;
  }

  void _publish(String value) {
    if (_songs._closed) return;
    message = value;
    notifyListeners();
  }

  void _cancel() {
    _generation++;
    _pending = false;
    message = '';
  }

  // Coalesce completion/recovery notifications. Never hold the service queue
  // while doing file I/O, and never wait for initialize inside _recover.
  void _schedule() {
    if (_songs._closed ||
        !_songs._jobs.values.any((j) => j.status == 'completed')) {
      return;
    }
    if (busy) {
      _pending = true;
      return;
    }
    if (_queued) return;
    _pending = false;
    _queued = true;
    scheduleMicrotask(() async {
      try {
        if (!_songs._closed && await enabled && !_songs._closed && !busy) {
          await sync(automatic: true);
        }
      } catch (e) {
        debugPrint('Song library: ${e.runtimeType}');
      } finally {
        _queued = false;
        if (_pending && !busy) _schedule();
      }
    });
  }

  bool _active(int generation) =>
      !_songs._closed && generation == _generation;

  static bool _matches(SingingJob? current, SingingJob card) =>
      current != null && current.status == 'completed' &&
      current.id == card.id && current.scope == card.scope &&
      current.attempt == card.attempt && current.outputSha256 == card.outputSha256;

  Future<bool> _allowed(DatabaseExecutor sql, SingingJob card,
      int generation, String token) async {
    if (!_active(generation) || await _entry(sql, _switch) != token) return false;
    final scope = await BrainWorkFence.value(sql, AppDatabase.videoRestoreScopeKey);
    final raw = await BrainWorkFence.value(sql, '${SingingService._prefix}${card.id}');
    return _active(generation) && scope == _songs._scope &&
        _matches(_songs.byId(card.id), card) &&
        _matches(SingingService._decode(raw, ''), card);
  }

  // Old versions have no digest. Only an extant, validated private take can
  // establish one. Never infer identity from the shared title or duration.
  Future<SingingJob?> _indexPrivate(SingingJob card, File file,
      int generation, String token) async {
    if (card.outputSha256.isNotEmpty || !card.playable) return null;
    final owner = await _songs._captureOwner();
    if (owner == null) return null;
    final digest = await SingingService._hashRecording(file, refresh: true);
    return _songs._serial(() async {
      final live = _songs.byId(card.id);
      if (!_active(generation) || live == null || !_matches(live, card)) return null;
      final updated = live.update(outputSha256: digest);
      final ok = await _songs._save(updated, _songs._scope, workFence: owner,
          guard: (txn) => _allowed(txn, card, generation, token));
      if (!ok || !_active(generation)) return null;
      _songs._refreshRecording(updated);
      return updated;
    });
  }

  Future<bool> _restore(SingingJob card, File file, String? uri,
      int generation, String token) async {
    if (!card.hasRecordingKey) return false;
    final temp = File('${file.path}.${const Uuid().v4()}.local');
    try {
      final copied = await _channel.invokeMethod<bool>('copyTo', {
        'path': temp.path, 'sha256': card.outputSha256, 'uri': ?uri,
      });
      if (!_active(generation) || copied != true ||
          await SingingService.recordingDuration(temp, card, refreshDigest: true) == null) {
        return false;
      }
      return await _songs._serial(() async {
        final db = await _songs._db.database;
        final restored = await db.transaction((txn) async {
          if (!await _allowed(txn, card, generation, token)) return false;
          // A different archive can own this path. Do not
          // overwrite any existing entry, including a dangling symlink.
          if (await FileSystemEntity.type(file.path, followLinks: false) !=
              FileSystemEntityType.notFound || !_active(generation)) {
            return false;
          }
          await temp.rename(file.path);
          return true;
        });
        if (!restored || !_active(generation)) return false;
        final live = _songs.byId(card.id);
        if (live == null || !_matches(live, card)) return false;
        _songs._refreshRecording(live.update(outputPath: file.path));
        return true;
      });
    } finally {
      await SingingService._discard(temp);
    }
  }

  Future<void> sync({bool automatic = false}) async {
    if (_songs._closed) return;
    if (busy) return;
    _pending = false;
    busy = true;
    final generation = _generation;
    var result = '';
    var saved = 0, recovered = 0, failed = 0, indexed = 0;
    try {
      await _songs.initialize();
      await _songs._checkScope();
      final token = await _consent();
      if (token == null || !_active(generation)) return;
      final sql = await _songs._db.database;
      final known = automatic
          ? (await sql.query(_table, columns: ['sha'])).map((r) => r['sha']).toSet()
          : const <Object?>{};
      final cards = _songs.jobs.where((j) => j.status == 'completed' &&
          !(j.playable && known.contains(j.outputSha256))).toList();
      if (cards.isEmpty && automatic) {
        result = message;
        return;
      }
      // Fill absent takes before spending space on an initial backfill.
      final ordered = [
        ...cards.where((j) => !j.playable),
        ...cards.where((j) => j.playable),
      ];
      _publish('正在核对 ${cards.length} 首录音…');
      for (final original in ordered) {
        if (!_active(generation) || await _entry(sql, _switch) != token) return;
        try {
          var card = original;
          final file = _songs._output(card);
          final uri = card.hasRecordingKey ? await _entry(sql, card.outputSha256) : null;
          if (!await _allowed(sql, card, generation, token)) continue;
          if (await SingingService.recordingDuration(file, card,
              refreshDigest: !automatic) == null) {
            if (await _restore(card, file, uri, generation, token)) {
              recovered++;
            } else {
              failed++;
            }
            continue;
          }
          if (!card.hasRecordingKey) {
            final updated = await _indexPrivate(card, file, generation, token);
            if (updated == null) {
              failed++;
              continue;
            }
            indexed++;
            card = updated;
          }
          if (!await _allowed(sql, card, generation, token)) continue;
          final target = await _channel.invokeMethod<String>('ensure', {
            'path': file.path, 'sha256': card.outputSha256, 'title': card.versionTitle,
          });
          if (target == null || target.isEmpty) {
            failed++;
            continue;
          }
          if (!_active(generation)) return;
          await sql.rawInsert('INSERT OR REPLACE INTO $_table VALUES (?,?)',
              [card.outputSha256, target]);
          saved++;
        } catch (e) {
          failed++;
          debugPrint('Song library item: ${e.runtimeType}');
        }
      }
      result = '已核对或补存 $saved 首，找回 $recovered 首。'
          '${failed == 0 ? "" : "另有 $failed 首未完成，请检查目录授权、空间和录音文件。"}'
          '${indexed == 0 ? "" : "已补齐 $indexed 首旧录音的校验信息，请重新导出存档。"}';
    } catch (e) {
      result = '歌曲库核对中断，可稍后重新补存。';
      debugPrint('Song library sync: ${e.runtimeType}');
    } finally {
      busy = false;
      _publish(_active(generation) ? result : message);
      if (_pending && !_queued) _schedule();
    }
  }
}
