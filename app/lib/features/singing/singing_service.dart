import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';
import 'package:sqflite/sqflite.dart' show DatabaseExecutor, DatabaseException;

import '../../core/database/app_database.dart';
import '../../core/database/brain_work_fence.dart';
import 'singing_model_store.dart';
import 'singing_checkpoint_store.dart';
import 'song_chorus.dart';
import 'singing_request.dart';
import 'singing_chat_delivery.dart';
import 'singing_chat_records.dart';
import 'song_title_match.dart';
import 'singing_wave.dart';
import 'singing_models.dart';
import 'song_source.dart';

export 'singing_models.dart';

part 'singing_catalog.dart';
part 'song_library.dart';

class SingingService extends ChangeNotifier with WidgetsBindingObserver {
  SingingService({
    AppDatabase? database,
    Future<Directory> Function()? supportDirectory,
    Future<Directory> Function()? cacheDirectory,
    SongSource? source,
    SongChorusSource? chorus,
  }) : _db = database ?? AppDatabase.instance,
       _support = supportDirectory ?? getApplicationSupportDirectory,
       _temp = cacheDirectory ?? getTemporaryDirectory,
       _source = source ?? SongSource(),
       _chorus = chorus ?? SongChorusSource();

  static final instance = SingingService();
  late final library = SongLibrary._(this);
  static const _channel = MethodChannel('com.aicompanion.localfirst/singing');
  static const _prefix = 'singing_record_v1:';
  static const _linkPrefix = 'singing_link_v1:';
  static const _uuidName = r'[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}';
  static final _finishedName = RegExp(
    '^' + _uuidName + r'\.' + _uuidName + r'\.wav$',
  );
  static final _libraryStageName = RegExp(
    '^' + _uuidName + r'\.' + _uuidName + r'\.wav\.' + _uuidName + r'\.local$',
  );
  static const _missingModel = '请先在「能力 → 唱歌记录」导入歌声模型包，再重试。';
  static const _devicePaused = '本机已待机或正在交接。请在当前主设备重试。';
  final AppDatabase _db;
  final Future<Directory> Function() _support, _temp;
  final SongSource _source;
  final SongChorusSource _chorus;
  late SingingCheckpointStore _checkpoints;
  Timer? _expireCache;
  final _jobs = <String, SingingJob>{};
  final _links = <String, String>{};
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
  bool _modelBusy = false, _closed = false, _needsReconcile = false;

  List<SingingJob> get jobs =>
      _jobs.values.toList()..sort((a, b) => b.createdAt.compareTo(a.createdAt));
  SingingJob? byId(String id) => _jobs[id];

  SingingJob? get progressJob {
    SingingJob? next;
    for (final job in _jobs.values) {
      if (!job.active) continue;
      if (job.attempt == _running || job.status == 'running') return job;
      if (next == null || job.createdAt < next.createdAt) next = job;
    }
    return next;
  }

  SingingJob? forRequest(String requestId) {
    if (_jobs.isEmpty) return null;
    final id = SingingJob.idForRequest(requestId);
    return _jobs[id] ?? _jobs[_links[id]];
  }

  void _adoptRecordingLinks(
    Map<String, String> links,
    SingingJob? waiting,
    SingingJob target,
  ) {
    if (waiting != null) {
      _jobs.remove(waiting.id);
      _links.updateAll((_, value) => value == waiting.id ? target.id : value);
    }
    _links.addAll(links);
    notifyListeners();
  }

  bool get hasModel => _pack != null;
  String get modelName => _pack?.name ?? '';
  String get modelIdentity => _pack?.identity ?? '';
  int get modelBytes => _pack?.bytes ?? 0;
  bool get modelBusy => _modelBusy;
  bool get busy => _running != null || _jobs.values.any((job) => job.active);

  // A background chat engine can describe an accepted request without starting
  // a second scheduler or assuming that its own process has the song file.
  static Future<SingingJob?> readForRequest(
    String requestId, {
    AppDatabase? database,
  }) async {
    final db = await (database ?? AppDatabase.instance).database;
    final id = SingingJob.idForRequest(requestId);
    // Both lookups use the primary-key index in one SQLite snapshot; ordinary
    // chat never opens a scheduler or scans the singing history for a receipt.
    final rows = await db.rawQuery(
      'SELECT value FROM settings WHERE key = ? || COALESCE('
      '(SELECT value FROM settings WHERE key = ?), ?)',
      [_prefix, '$_linkPrefix$id', id],
    );
    return rows.isEmpty ? null : _decode(rows.single['value'] as String?, '');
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
    final temp = await _temp();
    _cache = await Directory('${temp.path}/singing').create(recursive: true);
    _checkpoints = SingingCheckpointStore(
      Directory('${temp.path}/singing-resume'),
    );
    _workerMarker = File('$root/singing/native-attempt');
    _pack = await _models.recover();
    // A fresh restore scope is committed by restoreBackup in the same SQLite
    // transaction as the chat/record rollback. Fence this engine immediately.
    if (_restores == null) {
      WidgetsBinding.instance.addObserver(this);
      _restores = _db.videoRestoreScopes.listen(_restored);
    }
    await _serial(_recover);
    await _restoreAccepted();
    if (identical(this, instance)) {
      ensureSingingChatDelivery(this);
    }
  }

  void _restored(String scope) {
    if (_closed || _scope == scope) return;
    _epoch++;
    library._cancel();
    _scope = scope;
    _jobs.clear();
    _links.clear();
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

  Future<BrainWorkFence?> _captureOwner() => _db.captureBrainWorkFence(
    settingKeys: const [AppDatabase.singingAuthorityRevisionKey],
  );

  Map<String, String> _identity(BrainWorkFence fence) => {
    ...fence.identity,
    ...fence.expectedSettings,
  };

  Future<void> _onResume() async {
    await _checkScope();
    if (_needsReconcile && !busy && await _db.brainWorkAllowed()) {
      await _serial(() async {
        if (_needsReconcile && !busy && !_closed) await _recover();
      });
    }
    if (!_closed) await _restoreAccepted();
    if (!_closed && identical(this, instance)) {
      ensureSingingChatDelivery(this);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_closed) {
      unawaited(
        _onResume().catchError((Object e) {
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

  bool _canRecoverOutput(SingingJob job, BrainWorkFence? fence) {
    if (fence == null) return false;
    if (job.executionIdentity.isNotEmpty) {
      return mapEquals(job.executionIdentity, _identity(fence));
    }
    // Older builds recorded the restore scope but not the device owner.
    // Their interrupted work is recoverable only before the first revocation.
    final revision =
        fence.expectedSettings[AppDatabase.singingAuthorityRevisionKey];
    return revision == null || revision.isEmpty;
  }

  Future<void> _recover() async {
    final epoch = _epoch;
    await _drainWorker();
    final db = await _db.database;
    final (scope, fence, rows) = await db.transaction(
      (txn) async => (
        await BrainWorkFence.value(txn, AppDatabase.videoRestoreScopeKey),
        await _db.captureBrainWorkFenceInTransaction(
          txn,
          settingKeys: const [AppDatabase.singingAuthorityRevisionKey],
        ),
        await txn.query(
          'settings',
          columns: ['key', 'value'],
          where: 'key GLOB ? OR key GLOB ?',
          whereArgs: ['$_prefix*', '$_linkPrefix*'],
        ),
      ),
    );
    if (epoch != _epoch || _closed) return;
    _scope = scope;
    _needsReconcile = false;
    _jobs.clear();
    _links.clear();
    for (final row in rows) {
      final key = row['key'] as String;
      if (key.startsWith(_linkPrefix)) {
        if (row['value'] is String) {
          _links[key.substring(_linkPrefix.length)] = row['value'] as String;
        }
        continue;
      }
      var job = _decode(row['value'] as String?, _songs.path);
      if (job == null || row['key'] != '$_prefix${job.id}') continue;
      final original = job;
      if (job.active) {
        final out = _output(job);
        int? duration;
        if (job.status == 'running' &&
            job.scope == scope &&
            _canRecoverOutput(job, fence)) {
          duration = await recordingDuration(out, job);
          if (duration == null) {
            // Android publishes a closed complete mix to this exact attempt
            // by rename. Flutter may die before it moves it to its final name.
            final part = _partial(job);
            // An octave render must acknowledge its applied pitch before Flutter
            // publishes the final path. An orphan native .part has no such receipt.
            if (job.pitchMode != 'octave') {
              duration = await recordingDuration(part, job);
            }
            if (epoch != _epoch || _closed) return;
            if (duration != null) await part.rename(out.path);
          }
        }
        String? digest;
        if (duration != null) {
          try {
            digest = await _hashRecording(out);
          } on FileSystemException {
            // One unreadable take must not prevent the rest of the catalog
            // from opening.
          }
        }
        if (duration != null && digest != null) {
          job = job.update(
            status: 'completed',
            stage: '已完成',
            progress: 1,
            outputPath: out.path,
            outputSha256: digest,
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
      } else if ({
            'awaiting_confirmation',
            'awaiting_segment',
          }.contains(job.status) &&
          job.scope != scope) {
        job = job.update(status: 'cancelled', stage: '原存档中的确认已结束', error: '');
      } else if (job.playable && await recordingDuration(
          File(job.outputPath), job,
          // Keep ordinary cold opens header-only. A live restore, preflight
          // and every use (including QQ delivery) check the recording digest.
          verifyDigest: epoch != 0 || _verified.containsKey(job.outputPath),
        ) == null) {
        // File availability belongs to this device. Keep the completed
        // row and its digest intact through any number of snapshot exports.
        if (epoch != _epoch || _closed) return;
        _jobs[job.id] = job.update(outputPath: '');
        continue;
      }
      if (epoch != _epoch || _closed) return;
      if (identical(original, job)) {
        _jobs[job.id] = job;
      } else if (fence == null || !await _save(job, scope, workFence: fence)) {
        if (_closed || epoch != _epoch) return;
        // Browsing on standby is allowed. Only project unavailable/stopped
        // records locally until the active device can reconcile the index.
        if (original.active) job = _interrupted(original);
        _jobs[job.id] = job;
        _needsReconcile = true;
      }
    }
    // A different snapshot can still own a finished take. Only DB rows
    // populate _jobs, never files on disk.
    final staleBefore = DateTime.now().subtract(const Duration(hours: 1));
    await for (final entry in _songs.list(followLinks: false)) {
      if (epoch != _epoch || _closed) return;
      if (entry is! File) continue;
      final name = entry.uri.pathSegments.last;
      if (_finishedName.hasMatch(name)) continue;
      // Another engine can be staging a verified Downloads copy for an
      // export or restore. The owner cleans up in finally. Collect only stale
      // leftovers here, without affecting renderer .part recovery.
      if (_libraryStageName.hasMatch(name)) {
        final stat = await entry.stat();
        if (stat.type != FileSystemEntityType.file || stat.modified.isAfter(staleBefore)) {
          continue;
        }
      }
      await _discard(entry);
    }
    for (final entry in await _cache.list(followLinks: false).toList()) {
      if (epoch != _epoch || _closed) return;
      if (entry is Directory) await _discard(entry);
    }
    if (epoch == _epoch && !_closed) await _cleanCheckpoints();
    if (epoch == _epoch && !_closed) {
      notifyListeners();
      library._schedule();
    }
  }

  Future<void> _cleanCheckpoints({bool protectRunning = false}) async {
    try {
      await _sweepCache(protectRunning: protectRunning);
    } on FileSystemException {
      // Android may remove cache entries between stat and list.
    } on DatabaseException {
      // A failed maintenance pass must never strand the running-job slot.
    }
  }

  Future<void> _sweepCache({required bool protectRunning}) async {
    _expireCache?.cancel();
    if (_closed || !await _checkpoints.root.exists()) return;
    // A timed-out 'end' keeps this marker. Android may still hold an input or
    // a stage open; idle maintenance must wait until recovery drains it.
    if (!protectRunning && await _workerMarker.exists()) return;
    final fence = await _captureOwner();
    final live = <String>{};
    String? active;
    for (final job in _jobs.values) {
      final key = SingingCheckpointStore.key(job);
      if (protectRunning && _running == job.attempt) active = key;
      if (job.scope == _scope &&
          _pack != null &&
          job.modelIdentity == _pack!.identity &&
          _canRecoverOutput(job, fence) &&
          (job.active ||
              job.status == 'failed' ||
              job.status == 'interrupted' ||
              job.status == 'awaiting_segment')) {
        live.add(key);
      }
    }
    int? free;
    try {
      final space = await _channel.invokeMethod<Object?>('availableSpace');
      if (space is int && space >= 0) free = space;
    } on PlatformException {
      // Reconciliation also works with just the application cache-size budget.
    } on MissingPluginException {
      // Older hosts do not report free space.
    }
    final next = await _checkpoints.sweep(
      live,
      active: active,
      availableBytes: free,
    );
    if (next != null && !_closed) {
      _expireCache = Timer(
        next <= Duration.zero ? const Duration(seconds: 1) : next,
        () {
          // A native worker can still hold files while it finishes/cancels.
          if (!_closed && _running == null) {
            unawaited(_serial(_cleanCheckpoints));
          }
        },
      );
    }
  }

  Future<bool> _save(
    SingingJob job,
    String scope, {
    required BrainWorkFence workFence,
    bool requireUserTurn = false,
    Map<String, String> aliases = const {},
    Future<bool> Function(DatabaseExecutor)? guard,
  }) async {
    if (scope != _scope || _closed) return false;
    final ok = await _db.setSettingsAtomically(
      {
        '$_prefix${job.id}': jsonEncode(job.toMap()),
        for (final entry in aliases.entries)
          '$_linkPrefix${entry.key}': entry.value,
      },
      guardKey: AppDatabase.videoRestoreScopeKey,
      expectedGuardValue: scope,
      workFence: workFence,
      sourceGuard: requireUserTurn || guard != null
          ? (txn) async {
              if (guard != null && !await guard(txn)) return false;
              // A group approval is authorized by the live ticket in this
              // transaction. Ordinary App requests still require their message.
              if (!requireUserTurn ||
                  (guard != null && SingingJob.isGroupApproval(job.requestId))) {
                return true;
              }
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
      _links.addAll(aliases);
      return true;
    }
    if (!ok) await _checkScope();
    return false;
  }

  void _refreshRecording(SingingJob job) {
    _jobs[job.id] = job;
    notifyListeners();
  }

  Future<void> _beginModelOperation() async {
    await initialize();
    await _serial(() async {
      if (busy || _modelBusy) throw StateError('请等当前任务结束后再管理模型');
      await _drainWorker();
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
      } on FileSystemException {
        _pack = await _models.describe();
        rethrow;
      } finally {
        await _discard(zip);
      }
    } finally {
      await _serial(_cleanCheckpoints);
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
    } on FileSystemException {
      // The active directory may already have been detached before cleanup failed.
      _pack = await _models.describe();
      rethrow;
    } finally {
      await _serial(_cleanCheckpoints);
      _modelBusy = false;
      notifyListeners();
    }
  }

  Future<SingingJob> enqueueFromChat(
    String title, {
    required String requestId,
    bool aCappella = false,
  }) => enqueueRequest(
    SingingRequest(title, aCappella: aCappella),
    requestId: requestId,
  );

  Future<SingingJob> enqueueRequest(
    SingingRequest request, {
    required String requestId,
    Future<bool> Function(DatabaseExecutor)? approvalGuard,
  }) async {
    await initialize();
    return _enqueuePrepared(
      request,
      requestId: requestId,
      approvalGuard: approvalGuard,
    );
  }

  Future<void> finishAccepted(String userId) async {
    await initialize();
    final key = '${AppDatabase.pendingSongPrefix}$userId';
    final raw = await _db.getSetting(key);
    if (raw != null) await _finishIntent(key, raw);
  }

  // Pure validation shared by chat submission and old, already committed
  // requests. Network and storage exceptions must never discard a receipt.
  static String validatedLink(SingingRequest request, String requestId) {
    final link = request.sourceLink.trim().isEmpty
        ? ''
        : SongSource.normalizeShare(request.sourceLink);
    final title = request.title.trim();
    if (!const {'full', 'chorus', 'custom'}.contains(request.segmentMode) ||
        !const {'original', 'octave'}.contains(request.pitchMode) ||
        (request.segmentMode == 'custom'
            ? request.segmentStartMs < 0 ||
                  request.segmentEndMs <= request.segmentStartMs
            : request.segmentStartMs != 0 || request.segmentEndMs != 0)) {
      throw const FormatException('演唱范围或音高设置无效。');
    }
    if ((title.isEmpty && link.isEmpty) ||
        title.length > 200 ||
        request.artist.length > 120 ||
        requestId.trim().isEmpty ||
        requestId.length > 512) {
      throw const FormatException('歌名或点歌消息无效');
    }
    return link;
  }

  static String? rejection(SingingRequest request, String requestId) {
    try {
      validatedLink(request, requestId);
      return null;
    } on FormatException catch (error) {
      return error.message;
    }
  }

  Future<void> _restoreAccepted() async {
    final rows = await (await _db.database).query(
      'settings',
      where: 'key GLOB ?',
      whereArgs: ['${AppDatabase.pendingSongPrefix}*'],
    );
    for (final row in rows) {
      try {
        await _finishIntent(row['key'] as String, row['value'] as String);
      } on Exception {
        // Leave this receipt pending for finishAccepted or the next restart.
        // A temporary fault for one request cannot block the others.
        debugPrint('Singing: one pending request could not be restored.');
      }
    }
  }

  Future<void> _finishIntent(String key, String raw) async {
    final sql = await _db.database;
    final id = key.substring(AppDatabase.pendingSongPrefix.length);
    Future<void> retire() async {
      await sql.delete(
        'settings',
        where: 'key=? AND value=?',
        whereArgs: [key, raw],
      );
    }

    late final BrainWorkFence owner;
    late final SingingRequest request;
    try {
      final data = jsonDecode(raw) as Map;
      owner = BrainWorkFence(identity: Map<String, String>.from(data['owner']));
      request = SingingRequest.fromMap(data['request']);
      validatedLink(request, id);
    } on FormatException {
      await retire();
      return;
    } on TypeError {
      // Malformed legacy JSON. Never touch the source message or a job.
      await retire();
      return;
    }
    Future<bool> current(DatabaseExecutor txn) async =>
        await BrainWorkFence.value(txn, key) == raw &&
        await owner.matches(txn) &&
        (await txn.query(
          'messages',
          columns: ['id'],
          where: "id=? AND role='user'",
          whereArgs: [id],
          limit: 1,
        )).isNotEmpty;
    if (await current(sql)) {
      // Older clients could also persist an answer to a segment card as a
      // new song. Check the actual message so 《整首歌》 remains a valid title.
      if (request.sourceLink.isEmpty) {
        final row = (await sql.query(
          'messages',
          columns: ['content'],
          where: 'id=?',
          whereArgs: [id],
          limit: 1,
        )).firstOrNull;
        if (SingingRequest.parseSegmentReply(
              row?['content'] as String? ?? '',
            ) !=
            null) {
          await retire();
          return;
        }
      }
      try {
        await _enqueuePrepared(request, requestId: id, approvalGuard: current);
      } catch (_) {
        if (await current(sql)) rethrow;
      }
    }
    await retire();
  }

  Future<SingingJob> _enqueuePrepared(
    SingingRequest request, {
    required String requestId,
    Future<bool> Function(DatabaseExecutor)? approvalGuard,
  }) async {
    final link = validatedLink(request, requestId);
    final title = request.title.trim();
    final epoch = _epoch;
    var canonical = link;
    if (!request.forceNew &&
        SongSource.isShortLink(link) &&
        _jobs.values.any((j) => j.playable)) {
      final known = _jobs.values
          .where(
            (j) =>
                j.playable &&
                j.sourceLink == link &&
                j.pageUrl.isNotEmpty &&
                SongSource.agreesWithRecording(link, j.pageUrl),
          )
          .firstOrNull;
      canonical = known?.pageUrl ?? await _source.catalogLink(link);
    }
    return _serial(() async {
      if (epoch != _epoch || _closed) throw StateError('存档已切换');
      final existing = forRequest(requestId);
      if (existing != null) return existing;
      final job = SingingJob(
        id: SingingJob.idForRequest(requestId),
        requestId: requestId,
        title: title.isEmpty ? '分享的歌曲' : title,
        recordingTitle: link.isEmpty ? '' : title,
        aCappella: request.aCappella,
        segmentMode: request.segmentMode,
        segmentStartMs: request.segmentStartMs,
        segmentEndMs: request.segmentEndMs,
        pitchMode: request.pitchMode,
        requestedArtist: request.artist.trim(),
        sourceLink: link,
        selectedLink: canonical == link ? '' : canonical,
        notifyChat: !SingingJob.isGroupApproval(requestId),
        replayOnly: request.replayOnly,
        forceNew: request.forceNew,
        scope: _scope,
        attempt: const Uuid().v4(),
        createdAt: DateTime.now().millisecondsSinceEpoch,
      );
      if (!request.forceNew) {
        final found = await _checkCatalog(request, job, approvalGuard);
        if (found != null) return found;
      }
      return _queue(job, requireUserTurn: true, guard: approvalGuard);
    });
  }

  Future<SingingJob> _queue(
    SingingJob job, {
    bool requireUserTurn = false,
    Map<String, String> aliases = const {},
    Future<bool> Function(DatabaseExecutor)? guard,
  }) async {
    final fence = await _captureOwner();
    if (fence == null) throw StateError(_devicePaused);
    // A pitch edit can return here after a download or segment question.
    // Confirmation does not authorize replacing the original voice pack.
    if (job.isPitchEdit && job.status == 'queued' &&
        (job.modelIdentity.isEmpty || _pack?.identity != job.modelIdentity)) {
      throw StateError('请先恢复这条录音的原音色');
    }
    job = job.update(
      executionIdentity: _identity(fence),
      modelIdentity: job.isPitchEdit ? job.modelIdentity : _pack?.identity ?? '',
      modelName: job.isPitchEdit ? job.modelName : _pack?.name ?? '',
    );
    if (job.status == 'queued') {
      if (_modelBusy) {
        job = job.update(
          status: 'failed',
          stage: '模型处理中',
          error: '正在管理歌声模型包，请在操作结束后重试。',
        );
      } else if (!hasModel) {
        job = job.update(
          status: 'failed',
          stage: '等待导入模型',
          error: _missingModel,
        );
      }
    }
    if (!await _save(
      job,
      job.scope,
      workFence: fence,
      requireUserTurn: requireUserTurn,
      aliases: aliases,
      guard: guard,
    )) {
      if (!await _db.brainWorkFenceCurrent(fence)) {
        throw StateError(_devicePaused);
      }
      throw StateError('点歌消息已移除或存档已切换');
    }
    notifyListeners();
    _kick();
    return job;
  }

  Future<void> retry(String id) async {
    await initialize();
    await _serial(() async {
      final job = byId(id);
      if (job == null || !job.canRetry) return;
      if (job.status == 'cancelled') await _checkpoints.invalidate(job);
      final fence = await _captureOwner();
      final sameSource =
          job.status != 'cancelled' &&
          job.scope == _scope &&
          _pack?.identity == job.modelIdentity &&
          _canRecoverOutput(job, fence);
      if (job.isPitchEdit && _pack?.identity != job.modelIdentity) {
        throw StateError('请先恢复这条录音的原音色');
      }
      final pinned = sameSource || job.isPitchEdit;
      final next = job.update(
        notifyChat: !job.isPitchEdit && !SingingJob.isGroupApproval(job.requestId),
        scope: _scope,
        attempt: const Uuid().v4(),
        status: 'queued',
        stage: '等待开始',
        error: '',
        outputPath: '',
        progress: 0,
        durationMs: 0,
        sourceTitle: '',
        artist: job.isPitchEdit ? job.artist : '',
        provider: '',
        pageUrl: pinned ? job.pageUrl : '',
        isPreview: false,
        // A declined or interrupted question must be asked again before downloading.
        selectedTitle: pinned ? job.selectedTitle : '',
        selectedArtist: pinned ? job.selectedArtist : '',
        selectedLink: pinned ? job.selectedLink : '',
        allowMuxed: sameSource && job.allowMuxed,
        segmentStartMs: !pinned && job.segmentMode == 'chorus'
            ? 0
            : job.segmentStartMs,
        segmentEndMs: !pinned && job.segmentMode == 'chorus'
            ? 0
            : job.segmentEndMs,
        localChoices: [],
      );
      await _queue(next);
    });
  }

  Future<void> chooseSegment(
    String id, {
    int startMs = 0,
    int endMs = 0,
    bool fullSong = false,
  }) async {
    await initialize();
    await _serial(() async {
      final pending = byId(id);
      if (pending == null ||
          pending.status != 'awaiting_segment' ||
          pending.scope != _scope) {
        throw StateError('这张点歌卡已更新，请查看当前记录。');
      }
      await _chooseSegment(pending, startMs, endMs, fullSong);
    });
  }

  Future<SingingJob?> respondToSegment(
    String text, {
    required String requestId,
    required String jobId,
    required String questionMessageId,
  }) async {
    final choice = SingingRequest.parseSegmentReply(text);
    if (choice == null) return null;
    await initialize();
    return _serial(() async {
      final pending = byId(jobId), prior = forRequest(requestId);
      if (prior != null) return prior.id == jobId ? prior : null;
      if (pending == null ||
          pending.status != 'awaiting_segment' ||
          pending.scope != _scope) {
        return null;
      }
      return _chooseSegment(
        pending,
        choice.startMs,
        choice.endMs,
        choice.fullSong,
        requestId: requestId,
        questionMessageId: questionMessageId,
      );
    });
  }

  Future<SingingJob> _chooseSegment(
    SingingJob pending,
    int startMs,
    int endMs,
    bool fullSong, {
    String? requestId,
    String? questionMessageId,
  }) {
    if (!fullSong && (startMs < 0 || endMs <= startMs)) {
      throw const FormatException('请指定有效的起止时间。');
    }
    final next = pending.update(
      segmentMode: fullSong ? 'full' : 'custom',
      segmentStartMs: fullSong ? 0 : startMs,
      segmentEndMs: fullSong ? 0 : endMs,
      attempt: const Uuid().v4(),
      status: 'queued',
      stage: '等待开始',
      progress: 0,
      error: '',
    );
    return _queue(
      next,
      aliases: {
        if (requestId != null) SingingJob.idForRequest(requestId): pending.id,
      },
      guard: (txn) async {
        if (!await SingingChatRecords.stillSame(txn, pending)) return false;
        if (requestId == null) return true;
        final prior = await SingingChatRecords.previousTurn(txn, requestId);
        return prior != null &&
            prior.jobId == pending.id &&
            prior.messageId == questionMessageId &&
            prior.attempt == pending.attempt &&
            prior.scope == pending.scope &&
            prior.status == pending.status;
      },
    );
  }

  Future<void> _askSegment(
    SingingJob job,
    BrainWorkFence fence,
    String explanation,
  ) async {
    await _change(
      job,
      fence,
      (j) => j.update(
        status: 'awaiting_segment',
        stage: '请选择演唱时间',
        error: '$explanation 请告诉我起止时间（例如 0:30 到 1:05），或明确选择唱整首。',
      ),
    );
  }

  Future<void> cancel(String id) async {
    await initialize();
    await _serial(() async {
      final job = byId(id);
      if (job == null ||
          !job.active &&
              !{
                'awaiting_confirmation',
                'awaiting_segment',
              }.contains(job.status)) {
        return;
      }
      final fence = BrainWorkFence(identity: job.executionIdentity);
      if (!await _save(
        job.update(status: 'cancelled', stage: '已取消', error: ''),
        job.scope,
        workFence: fence,
      )) {
        _retire(job);
      }
      notifyListeners();
      // A caller may immediately queue a fresh attempt while native is still
      // unwinding. Invalidate the receipt now; reclaim open files after drain.
      await _checkpoints.invalidate(job);
      if (_running == job.attempt) {
        await _hostStop(job.attempt);
      } else {
        await _checkpoints.forget(job);
      }
    });
  }

  Future<void> renameRecording(SingingJob card, String value) =>
      editRecording(card, value, card.artist, card.semitones);

  Future<void> editRecording(SingingJob card, String value, String singer, int pitch) async {
    final name = value.trim(), artist = singer.trim();
    if (name.isEmpty || name.length > 200 || artist.length > 120 ||
        (pitch != card.semitones && (pitch < -8 || pitch > 8))) {
      throw const FormatException('歌名、歌手或音高设置无效');
    }
    await initialize();
    await _serial(() async {
      final job = byId(card.id);
      if (job == null || !job.playable || job.scope != card.scope || job.attempt != card.attempt) {
        throw StateError('录音已变动，请刷新后重试');
      }
      if (pitch != job.semitones) {
        if (job.pageUrl.isEmpty) throw StateError('这份旧录音没有保存原音源，无法重新调音');
        if (job.modelIdentity.isEmpty || _pack?.identity != job.modelIdentity) {
          throw StateError('请先导入这条录音使用的歌声音色 ${job.modelName}');
        }
        final requestId = 'retune:${const Uuid().v4()}';
        final version = SingingJob(
          id: SingingJob.idForRequest(requestId), requestId: requestId,
          scope: _scope, attempt: const Uuid().v4(), createdAt: DateTime.now().millisecondsSinceEpoch,
          title: job.title, recordingTitle: name, artist: artist,
          modelIdentity: job.modelIdentity, modelName: job.modelName,
          requestedArtist: job.requestedArtist, selectedArtist: job.selectedArtist,
          selectedTitle: job.sourceTitle.isEmpty ? job.selectedTitle : job.sourceTitle,
          sourceTitle: job.sourceTitle, sourceLink: job.sourceLink, selectedLink: job.pageUrl,
          pageUrl: job.pageUrl, forceNew: true,
          aCappella: job.aCappella, segmentMode: job.segmentMode,
          segmentStartMs: job.segmentStartMs, segmentEndMs: job.segmentEndMs,
          pitchMode: pitch == 0 ? 'original' : 'shift:$pitch',
        );
        await _queue(version, guard: (txn) => SingingChatRecords.stillSame(txn, job));
        return;
      }
      final fence = await _captureOwner();
      if (fence == null) throw StateError(_devicePaused);
      if (!await _save(job.update(recordingTitle: name, artist: artist), _scope,
          workFence: fence, guard: (txn) => SingingChatRecords.stillSame(txn, job))) {
        throw StateError('录音或存档已变动，请刷新后重试');
      }
      notifyListeners();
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
      if (_running == null) await _drainWorker();
      final fence = await _captureOwner();
      if (fence == null) throw StateError(_devicePaused);
      // A different snapshot can contain an earlier, unfinished version of
      // this exact attempt. Deleting that card must not delete the later WAV.
      final removeAudio = job.playable &&
          await recordingDuration(_output(job), job, refreshDigest: true) != null;
      if (!await _db.setSettingsAtomically(
        {},
        workFence: fence,
        guardKey: AppDatabase.videoRestoreScopeKey,
        expectedGuardValue: _scope,
        sourceGuard: (txn) async {
          if (!await SingingChatRecords.stillSame(txn, job)) return false;
          await txn.delete(
            'settings',
            where: 'key = ?',
            whereArgs: ['$_prefix$id'],
          );
          await txn.delete(
            'settings',
            where: 'key GLOB ? AND value = ?',
            whereArgs: ['$_linkPrefix*', id],
          );
          return true;
        },
      )) {
        throw StateError('设备或存档已切换，请刷新后重试');
      }
      _jobs.remove(id);
      _links.removeWhere((_, target) => target == id);
      notifyListeners();
      if (removeAudio) {
        await _discard(_output(job));
        _verified.remove(job.outputPath);
      }
      await _checkpoints.forget(job);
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

  SingingJob _interrupted(SingingJob job) => job.update(
    status: 'interrupted',
    stage: '任务已中断',
    error: '设备执行权已切换，可在当前主设备重试。',
  );

  void _retire(SingingJob job) {
    if (!_owned(job)) return;
    _jobs[job.id] = _interrupted(byId(job.id)!);
    _needsReconcile = true;
    notifyListeners();
  }

  Future<bool> _canRun(SingingJob job, BrainWorkFence fence) async {
    if (!_owned(job)) return false;
    if (await _db.brainWorkFenceCurrent(fence)) return _owned(job);
    _retire(job);
    return false;
  }

  Future<bool> _stopIfRevoked(SingingJob job) async {
    // Called once per second only during an active song. The revision covers
    // even a short offline/freeze interval. Importing another snapshot changes
    // the restore scope, including across Flutter engines.
    final db = await _db.database;
    final rows = await db.query(
      'settings',
      columns: ['key', 'value'],
      where: 'key IN (?, ?)',
      whereArgs: const [
        AppDatabase.singingAuthorityRevisionKey,
        AppDatabase.videoRestoreScopeKey,
      ],
    );
    final current = {for (final row in rows) row['key']: row['value']};
    if (!_owned(job)) return true;
    if ((current[AppDatabase.singingAuthorityRevisionKey] ?? '') ==
            job.executionIdentity[AppDatabase.singingAuthorityRevisionKey] &&
        (current[AppDatabase.videoRestoreScopeKey] ?? '') == job.scope) {
      return false;
    }
    _retire(job);
    await _hostStop(job.attempt);
    return true;
  }

  Future<bool> _change(
    SingingJob owner,
    BrainWorkFence fence,
    SingingJob Function(SingingJob) change,
  ) => _serial(() async {
    if (!_owned(owner)) return false;
    final ok = await _save(
      change(byId(owner.id)!),
      owner.scope,
      workFence: fence,
    );
    if (ok) {
      notifyListeners();
    } else {
      _retire(owner);
    }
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

  /// Inspect the validated settings table without starting a renderer, a job,
  /// the chat delivery pump, or touching local DB state. Ignore embedded paths.
  static Future<({int available, int missing})> inspectBackupRecordings(
    Iterable<Object?> settings, {
    Directory? supportDirectory,
  }) async {
    String? root;
    var available = 0, missing = 0;
    for (final row in settings) {
      if (row is! Map) continue;
      final key = row['key'], value = row['value'];
      if (key is! String || !key.startsWith(_prefix) || value is! String) continue;
      root ??= (supportDirectory ?? await getApplicationSupportDirectory()).path;
      final job = _decode(value, '$root/singing/songs');
      if (job == null || !job.playable || key != '$_prefix${job.id}') continue;
      final file = File(job.outputPath);
      if (await recordingDuration(file, job, refreshDigest: true) != null) {
        available++;
      } else {
        missing++;
      }
    }
    return (available: available, missing: missing);
  }

  // Immutable render names include the attempt. Repeated menu / delivery
  // checks reuse only the digest of a file whose stat has not changed.
  static final _verified = <String, ({FileStat stat, String digest})>{};
  static bool _unchanged(FileStat a, FileStat b) =>
      a.size == b.size && a.modified == b.modified && a.changed == b.changed;

  static Future<String> _hashRecording(File file, {bool refresh = false}) async {
    final before = await file.stat();
    final prior = _verified[file.path];
    if (!refresh && prior != null && _unchanged(before, prior.stat)) {
      return prior.digest;
    }
    final digest = (await sha256.bind(file.openRead()).first).toString();
    final after = await file.stat();
    if (!_unchanged(before, after)) {
      throw FileSystemException('录音在校验期间已发生变化');
    }
    if (_verified.length >= 128) _verified.remove(_verified.keys.first);
    _verified[file.path] = (stat: after, digest: digest);
    return digest;
  }

  // Mirrors the native renderer's fixed canonical PCM16 WAV header. Check the
  // physical length, format and complete frames before publishing any artifact.
  static Future<int?> recordingDuration(File file, SingingJob job, {
    bool verifyDigest = true,
    bool refreshDigest = false,
  }) async {
    final int ms;
    try {
      if (await FileSystemEntity.isLink(file.path)) return null;
      final duration = await waveDuration(file);
      if (duration == null) return null;
      ms = duration;
      if (job.status == 'completed') {
        if (job.durationMs > 0 && (job.durationMs - ms).abs() > 1) return null;
        if (verifyDigest && job.outputSha256.isNotEmpty &&
            await _hashRecording(file, refresh: refreshDigest) != job.outputSha256) {
          return null;
        }
      }
    } on FileSystemException {
      return null;
    }
    if (job.segmentMode == 'full') return ms;
    final expected = job.segmentEndMs - job.segmentStartMs;
    return expected > 0 && (expected - ms).abs() <= 1 ? ms : null;
  }

  static Future<int?> waveDuration(File file) async {
    if (!await file.exists()) return null;
    final stream = await file.open();
    try {
      final header = await stream.read(44);
      final size = await stream.length();
      final end = SingingWave.pcmEnd(header);
      if (end < size) await stream.setPosition(end);
      final wave = SingingWave.parse(
        header,
        size,
        tail: end < size ? await stream.read(8) : null,
      );
      return wave?.durationMs;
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
    final fence = BrainWorkFence(identity: job.executionIdentity);
    final arg = {'jobId': job.attempt};
    final work = Directory('${_cache.path}/${job.attempt}');
    final out = _output(job);
    final part = _partial(job);
    Timer? poll;
    bool reading = false, rendering = false, nativeRequested = false;
    try {
      final claimed = await _serial(() async {
        if (!await _canRun(job, fence)) return false;
        await _drainWorker();
        final pending = File('${_workerMarker.path}.new');
        await pending.writeAsString(job.attempt, flush: true);
        await pending.rename(_workerMarker.path);
        if (!await _canRun(job, fence)) return false;
        nativeRequested = true;
        await _channel
            .invokeMethod<void>('begin', arg)
            .timeout(const Duration(seconds: 30));
        return true;
      });
      if (!claimed) return;
      if (!await _change(
        job,
        fence,
        (j) => j.update(status: 'running', stage: '正在找歌', progress: .02),
      )) {
        return;
      }
      poll = Timer.periodic(const Duration(seconds: 1), (_) async {
        if (reading || !_owned(job)) return;
        reading = true;
        try {
          if (await _stopIfRevoked(job)) return;
          if (!rendering) return;
          final result = await _channel
              .invokeMapMethod<String, dynamic>('status', arg)
              .timeout(const Duration(seconds: 3));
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
      await work.create(recursive: true);
      if (!await _canRun(job, fence)) return;
      var cached = await _serial(() async {
        if (!await _canRun(job, fence)) return null;
        await _cleanCheckpoints(protectRunning: true);
        return _checkpoints.read(job);
      });
      final resumed = cached != null;
      if (cached == null) {
        if (!await _canRun(job, fence)) return;
        final downloaded = await _source.downloadSelection(
          title: job.selectedTitle.isEmpty ? job.title : job.selectedTitle,
          artist: job.selectedTitle.isEmpty
              ? job.requestedArtist
              : job.selectedArtist,
          sourceLink: job.pageUrl.isNotEmpty
              ? job.pageUrl
              : job.selectedLink.isNotEmpty
              ? job.selectedLink
              : job.sourceLink,
          allowMuxed: job.allowMuxed,
          preferChorus: !job.isPitchEdit && job.segmentMode == 'chorus' &&
              job.pageUrl.isEmpty && job.selectedLink.isEmpty && job.sourceLink.isEmpty,
          directory: work,
          isCancelled: () => !_owned(job),
        );
        cached = await _serial(() async {
          if (!await _canRun(job, fence)) return null;
          return _checkpoints.publish(job, downloaded);
        });
      }
      if (cached == null || !await _canRun(job, fence)) return;
      final track = cached.track;
      if (!job.forceNew &&
          SongSource.isShortLink(job.sourceLink) &&
          track.pageUrl.isNotEmpty) {
        final reused = await _serial(() async {
          if (!await _canRun(job, fence)) return false;
          for (final song in jobs) {
            if (song.pageUrl != track.pageUrl ||
                song.isPreview ||
                song.modelIdentity != job.modelIdentity ||
                song.aCappella != job.aCappella ||
                song.pitchMode != job.pitchMode ||
                !song.matchesSegment(
                  job.segmentMode,
                  job.segmentStartMs,
                  job.segmentEndMs,
                ) ||
                !await _validRecording(song))
              continue;
            final waiting = byId(job.id)!;
            await _linkRecording(
              song,
              job.requestId,
              waiting: waiting,
              guard: (txn) async =>
                  await fence.matches(txn) &&
                  await SingingChatRecords.stillSame(txn, waiting),
            );
            return true;
          }
          return false;
        });
        if (reused) return;
      }
      if (!await _change(
        job,
        fence,
        (j) => j.update(
          sourceTitle: track.title,
          artist: job.isPitchEdit ? job.artist : track.artist,
          provider: track.provider,
          pageUrl: track.pageUrl,
          isPreview: track.isPreview,
          stage: resumed ? '从已下载的音源继续' : '正在准备音轨',
          progress: .14,
        ),
      )) {
        return;
      }
      if (!await _canRun(job, fence)) return;
      final installed = await _models.describe();
      if (!await _canRun(job, fence)) return;
      if (installed == null || installed.identity != job.modelIdentity) {
        throw const FormatException('本机歌声音色已更换，请用当前音色重试。');
      }
      var effective = byId(job.id)!;
      if (!effective.isPitchEdit && effective.segmentMode == 'chorus' &&
          (!resumed || effective.segmentEndMs == 0)) {
        final range = await _chorus.resolveChorus(
          track,
          isCancelled: () => !_owned(job),
        );
        if (!await _canRun(job, fence)) return;
        if (range == null ||
            range.startMs < 0 ||
            range.endMs <= range.startMs ||
            (track.durationMs != null && range.endMs > track.durationMs!)) {
          await _askSegment(job, fence, '这版录音没有可核对的副歌时间。');
          return;
        }
        if (!await _change(
          job,
          fence,
          (j) => j.update(
            segmentStartMs: range.startMs,
            segmentEndMs: range.endMs,
          ),
        )) {
          return;
        }
        effective = byId(job.id)!;
      }
      if (effective.segmentMode != 'full' &&
          (effective.segmentEndMs <= effective.segmentStartMs ||
              effective.segmentStartMs < 0 ||
              (track.durationMs != null &&
                  effective.segmentEndMs > track.durationMs!))) {
        await _askSegment(job, fence, '选择的时间超出了这版录音的范围。');
        return;
      }
      final nativeDir = await _serial(() async {
        if (!await _canRun(job, fence)) return null;
        await _cleanCheckpoints(protectRunning: true);
        return _checkpoints.nativeDirectory(effective, cached!.hash);
      });
      if (nativeDir == null || !await _canRun(job, fence)) return;
      rendering = true;
      final rendered = await _channel
          .invokeMapMethod<String, dynamic>('render', {
            ...arg,
            'modelDir': _models.current.path,
            'inputPath': track.file.path,
            'outputPath': part.path,
            'aCappella': job.aCappella,
            'recordId': job.id,
            'checkpointDir': nativeDir.path,
            'sourceIdentity': cached.hash,
            'segmentStartMs': effective.segmentStartMs,
            'segmentEndMs': effective.segmentEndMs,
            'pitchMode': effective.pitchMode,
          });
      poll.cancel();
      if (!await _canRun(job, fence)) return;
      final appliedPitch = rendered?['pitchSemitones'];
      if (appliedPitch != effective.semitones &&
          !(appliedPitch == null && effective.semitones == 0)) {
        await _discard(nativeDir);
        throw const FormatException('歌声引擎返回的音高与本次选择不一致。');
      }
      final duration = await recordingDuration(part, effective);
      if (rendered?['path'] != part.path || duration == null) {
        await _discard(nativeDir);
        throw const FormatException('生成未返回符合本次演唱范围的 WAV 文件');
      }
      final digest = (await sha256.bind(part.openRead()).first).toString();
      if (!await _canRun(job, fence)) return;
      await part.rename(out.path);
      final kept = await _change(
        job,
        fence,
        (j) => j.update(
          status: 'completed',
          stage: '已完成',
          progress: 1,
          outputPath: out.path,
          outputSha256: digest,
          durationMs: duration,
        ),
      );
      if (!kept) await _discard(out);
      if (kept) {
        library._schedule();
      }
    } catch (e) {
      try {
        if (e is PlatformException &&
            e.code == 'segment_range' &&
            job.segmentMode != 'full') {
          await _askSegment(job, fence, '解码后发现选定的时间超出了实际录音的范围。');
          return;
        }
        await _change(
          job,
          fence,
          (j) => e is SongSourceConfirmation
              ? j.update(
                  status: 'awaiting_confirmation',
                  stage: '等你确认',
                  error: e.message,
                  selectedTitle: e.title,
                  selectedArtist: e.artist,
                  selectedLink: e.sourceLink,
                  allowMuxed: e.allowMuxed,
                )
              : j.update(
                  status: 'failed',
                  stage: e is SongSourceException
                      ? SingingChatRecords.sourceFailureStage
                      : '生成失败',
                  error: _error(e),
                ),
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
        if (nativeRequested) {
          await _channel
              .invokeMethod<void>('end', arg)
              .timeout(const Duration(seconds: 3));
        }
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
          if (!_closed) await _cleanCheckpoints();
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
    library.dispose();
    _expireCache?.cancel();
    if (_restores != null) WidgetsBinding.instance.removeObserver(this);
    _restores?.cancel();
    final attempt = _running;
    if (attempt != null) unawaited(_hostStop(attempt));
    super.dispose();
  }
}
