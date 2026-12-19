import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import '../ai/deepseek_client.dart';
import '../ai/generation_cancellation.dart';
import '../ai/model_profile.dart';
import '../database/app_database.dart';
import '../database/brain_work_fence.dart';
import '../illustration/illustration_client.dart';
import '../illustration/illustration_job.dart';
import '../models/immersive_room.dart';
import '../storage/media_blob_storage.dart';
import '../storage/message_attachment_storage.dart';
import '../storage/secure_config.dart';
import '../storage/shared_media_lock.dart';
import 'immersive_room_repository.dart';
import 'room_art_engine.dart';
import 'room_art_settings.dart';

/// One transient planning window per streaming response. It can spend a
/// planning call but cannot enqueue an image until the text has committed.
class _EarlyFrame {
  _EarlyFrame(this.paras, this.batch, this.token);
  final List<String> paras;
  final ArtMap batch;
  final GenerationCancellationToken token;
  late Future<void> done;
}

/// Each controller owns a room session. Only metadata is in settings. Images
/// use the content-addressed media store and never get a chat/album record.
class RoomArtService {
  RoomArtService({
    required this.roomId,
    required this.db,
    required this.secure,
    required this.llm,
    required this.repository,
    required this.messages,
    required this.notify,
    required this.isSmallForm,
    IllustrationClient? renderer,
  }) : renderer = renderer ?? IllustrationClient(requestTimeout: const Duration(minutes: 3));

  final String roomId;
  final AppDatabase db;
  final SecureConfig secure;
  final DeepSeekClient llm;
  final ImmersiveRoomRepository repository;
  final List<ImmersiveMessage> Function() messages;
  final bool Function() isSmallForm;
  final void Function() notify;
  final IllustrationClient renderer;
  static const configKey = 'immersive_art_config_v1';
  static const _cacheKey = 'immersive_art_tag_translations_v1';
  String get _prefix => ImmersiveRoomRepository.artPrefix(roomId);
  String _mediaKey(String id, int after) =>
      '${ImmersiveRoomRepository.mediaPrefix(roomId)}$id:$after';

  final _records = <String, ArtMap>{};
  final _running = <String, GenerationCancellationToken>{};
  final _tags = <String, String>{};
  String _settingsRaw = '';
  ArtMap settings = RoomArtSettings.defaults();
  _EarlyFrame? _early;
  bool _closed = false;
  Future<void> _planning = Future.value();
  Future<void> _translating = Future.value();
  Future<void> _writing = Future.value();

  // Leaving a room may wait for the local bookmark but never a network call.
  Future<void> flushWrites() => _writing;

  Future<void> settle() async {
    await _planning;
    await _drawing;
    await _writing;
  }
  static Future<void> _drawing = Future.value();

  static List<ArtMap> _maps(dynamic data) =>
      data is List ? data.whereType<ArtMap>().toList() : <ArtMap>[];
  List<ArtMap> batchesFor(String id) => _maps(_records[id]?['batches']);
  bool busy(String id, int after, {bool plan = false}) =>
      _running.containsKey('$id:$plan:$after');
  bool get _enabled => !_closed && settings['mode'] != 'off';
  bool get _canPlan => _enabled && !isSmallForm();
  String _hash(String text) => sha256.convert(utf8.encode(text)).toString();
  static ArtMap _decode(String? raw) {
    if (raw == null || raw.isEmpty) return {};
    try {
      final value = jsonDecode(raw);
      if (value is ArtMap) return value;
    } on FormatException {
      // A broken optional illustration must not prevent entering the room.
    }
    return {};
  }

  Future<void> load() async {
    _settingsRaw = await db.getSetting(configKey) ?? '';
    settings = RoomArtSettings.normalize(_decode(_settingsRaw));
    final sql = await db.database;
    final rows = await sql.query('settings', where: 'key >= ? AND key < ?',
        whereArgs: [_prefix, '$_prefix\uffff']);
    final known = {for (final m in messages()) if (m.isAssistant) m.id: m};
    for (final row in rows) {
      final record = _decode(row['value'] as String?);
      final id = record['id'];
      final msg = known[id];
      if (msg == null || row['key'] != '$_prefix$id:' ||
          record['digest'] != _hash(msg.content)) continue;
      _records[msg.id] = record;
    }
    if (_enabled) await _loadTags();
  }

  Future<void> _loadTags() async {
    final cached = _decode(await db.getSetting(_cacheKey));
    for (final entry in cached.entries) {
      if (entry.value is String) _tags[entry.key] = entry.value as String;
    }
  }

  Future<void> saveSettings(ArtMap cfg) async {
    final normalized = RoomArtSettings.normalize(cfg);
    final next = jsonEncode(normalized);
    if (next == _settingsRaw) return;
    final fence = repository.stateFence;
    if (_closed || fence == null ||
        !await db.setSettingsAtomically({configKey: next}, workFence: fence)) {
      throw const BrainWorkInvalidated();
    }
    _cancelAll();
    settings = normalized;
    _settingsRaw = next;
    notify();
  }

  void discardDraft() {
    _early?.token.cancel();
    _early = null;
  }

  void _cancelAll() {
    discardDraft();
    for (final token in _running.values) {
      token.cancel();
    }
    _running.clear();
  }

  void forget(String id) {
    _records.remove(id);
    for (final key in _running.keys.where((k) => k.startsWith('$id:')).toList()) {
      _running.remove(key)?.cancel();
    }
  }

  void dispose() {
    _closed = true;
    _cancelAll();
  }

  List<String> paragraphs(String text) => text
      .replaceAll(RegExp(r'<br\s*\/?>', caseSensitive: false), '\n\n')
      .replaceAll(RegExp(r'\r\n?'), '\n')
      .split(RegExp(r'\n+')).map((s) => s.trim()).where((s) => s.isNotEmpty).toList();

  static bool readyForPreview(List<String> complete) =>
      complete.length >= 3 && complete.join().length >= 160;
  static int finalLimit(List<String> paras, int start) =>
      start == 1 && paras.join().length >= 550 ? 2 : 1;

  static String _tail(String text, int limit) {
    if (text.length <= limit) return text;
    var i = text.length - limit;
    if ((text.codeUnitAt(i) & 0xfc00) == 0xdc00) i++;
    return text.substring(i);
  }

  Future<void> _check(GenerationCancellationToken token) async {
    token.throwIfCancelled();
    final fence = repository.stateFence;
    if (_closed || fence == null || !await db.brainWorkFenceCurrent(fence) ||
        (await db.getSetting(configKey) ?? '') != _settingsRaw) {
      throw const BrainWorkInvalidated();
    }
    token.throwIfCancelled();
  }

  Future<ArtMap> _json(String instruction, ArtMap input,
      GenerationCancellationToken token,
      {bool translation = false, bool editor = false}) async {
    final first = await secure.readFirstProfile();
    // The settings editor can translate tags explicitly. Implicit translations
    // and speculative streaming plans must obey the global illustration switch.
    if (!editor && !(await secure.readIllustration()).enabled) {
      throw const IllustrationFailure('disabled');
    }
    await _check(token);
    if (first.apiKey.trim().isEmpty) throw const FormatException('请先配置第一通道');
    final data = await llm.jsonCompletion(
      apiKey: first.apiKey, endpoint: first.endpoint, model: DeepSeekModelProfile.flash,
      thinking: false, maxTokens: translation ? 1600 : 4800,
      usageLane: translation ? 'room_art_tags' : 'room_art_planning',
      requestTimeout: Duration(seconds: translation ? 60 : 90),
      cancellationToken: token,
      messages: [
        {'role': 'system', 'content': instruction},
        {'role': 'user', 'content': jsonEncode(input)},
      ],
    );
    await _check(token);
    return data;
  }

  Future<String> translateTags(String text, String direction) {
    final token = GenerationCancellationToken();
    final key = 'translation:${identityHashCode(token)}';
    _running[key] = token;
    return _translate(text, direction, token, editor:true).whenComplete(() => _running.remove(key));
  }

  static final _tagPattern = RegExp(
      r'^((?:[({\[]|[+-]?\d+(?:\.\d+)?::)*)(.*?)(?::([\d.]+)(?=[)\]}]))?((?:::|[)\]}])*)$');
  static final _chinese = RegExp(r'[\u3400-\u9fff]');
  static List<String> _split(String s) => s.split(RegExp('[,，\\n]'))
      .map((s) => s.trim()).where((s) => s.isNotEmpty).toList();

  Future<String> _translate(String text, String dir, GenerationCancellationToken token,
      {bool editor = false}) async {
    token.throwIfCancelled();
    if (text.isEmpty || (dir == 'en' && !_chinese.hasMatch(text))) return text;
    final parts = _split(text).map((t) => _tagPattern.firstMatch(t)!).toList();
    final work = _translating.then((_) async {
      final missing = <String>{
        for (final m in parts)
          if (m[2]!.isNotEmpty && _chinese.hasMatch(m[2]!) == (dir == 'en') &&
              !_tags.containsKey('$dir:${m[2]}')) m[2]!,
      }.toList();
      for (var i = 0; i < missing.length; i += 20) {
        final group = missing.skip(i).take(20).toList();
        final reply = await _json('按顺序将每个独立绘图标签翻译成${dir == "en" ? "英文" : "简体中文"}。'
            '只返回 {"items":["译文"]}，数量不变，保留专名与权重。', {'items':group}, token,
            translation:true, editor:editor);
        final items = reply['items'];
        if (items is! List || items.length != group.length ||
            items.any((s) => s is! String || s.trim().isEmpty ||
                (dir == 'en' && _chinese.hasMatch(s)))) {
          throw const FormatException('标签翻译结果不完整');
        }
        for (var j = 0; j < group.length; j++) {
          _tags['$dir:${group[j]}'] = (items[j] as String).trim();
        }
        while (_tags.length > 2000) {
          _tags.remove(_tags.keys.first);
        }
        await db.setSettingsAtomically({_cacheKey:jsonEncode(_tags)}, workFence:repository.stateFence!);
      }
    });
    _translating = work.catchError((Object _) {});
    await work;
    return parts.map((m) => '${m[1]}${_tags["$dir:${m[2]}"] ?? m[2]}'
        '${m[3] == null ? "" : ":${m[3]}"}${m[4]}').join(', ');
  }

  String _error(Object e, {bool drawing = false}) {
    if (e is IllustrationFailure) return e.label;
    if (e is TimeoutException) return '插图请求超时，可点击重试';
    if (e is FormatException && const {'请先配置第一通道','插图仅支持成年角色的非写实画面',
        '该段没有合适的画面','标签翻译结果不完整'}.contains(e.message)) return e.message;
    if (e is FormatException) return '分镜、角色或标签格式无效，请检查设置后重试';
    if (e is BrainWorkInvalidated) return '来源或设置已变化，请重新进入房间';
    return drawing ? '生图未完成，原图已保留' : '分镜分析失败，可重新分析';
  }

  List<ImmersiveMessage> _history(String? before) {
    final all = messages();
    final end = before == null ? all.length : all.indexWhere((m) => m.id == before);
    if (end <= 0) return [];
    return all.sublist(math.max(0, end - 8), end);
  }

  Future<ArtMap> _plan(List<String> paras, ArtMap batch,
      List<ImmersiveMessage> history, List<ArtMap> earlier,
      GenerationCancellationToken token) async {
    final start = batch['start'] as int;
    final end = batch['end'] as int;
    final limit = batch['limit'] as int;
    ArtMap? last = earlier.reversed.where((b) => b['endingOutfits'] is List).firstOrNull;
    var text = '';
    if (last == null) {
      for (final m in history.reversed) {
        final batches = batchesFor(m.id);
        last = batches.reversed.where((b) => b['endingOutfits'] is List).firstOrNull;
        if (last == null || last != batches.last) {
          text = _tail('${_tail(m.content, 1200)}\n\n$text', 3600);
        }
        if (last != null || text.length >= 3600) break;
      }
    }
    final prior = {for (final o in _maps(last?['endingOutfits'])) o['id']: o};
    final roster = <ArtMap>[];
    for (final self in [true, false]) {
      final id = self ? 'whale' : '@player';
      final look = settings[self ? 'look' : 'playerLook'] as String;
      final raw = self ? settings['outfit'] as String : '';
      final defaults = _split(await _translate(raw, 'en', token));
      final revision = _hash(raw);
      final old = prior[id];
      final reset = old != null && old['revision'] != revision;
      roster.add({
        'id': id, 'name': self ? '小鲸鱼' : '玩家',
        'profile': self ? '成年鲸鱼娘' : '成年玩家',
        'appearance': await _translate(look, 'en', token),
        'revision': revision, 'outfitReset': reset,
        'defaultOutfit': defaults,
        'startingOutfit': reset ? defaults : (old?['clothes'] ?? defaults),
      });
    }
    final response = await _json(RoomArtEngine.planner, {
      'people': [for (final person in roster) {...person}..remove('revision')],
      'start': start, 'earlierText': text.trim(),
      'context': paras.sublist(math.max(0, start - 5), start - 1),
      'maxScenes': limit,
      'paragraphs': [
        for (var i=start; i<=end; i++) {'number':i, 'text':paras[i-1]},
      ],
    }, token);
    return RoomArtEngine.parse(response, roster, start, end, limit);
  }

  Future<void> _performPlan(List<String> paras, ArtMap batch,
      List<ImmersiveMessage> history, List<ArtMap> earlier,
      GenerationCancellationToken token) async {
    try {
      final result = await _plan(paras, batch, history, earlier, token);
      token.throwIfCancelled();
      batch.addAll(result);
      batch.remove('error');
    } catch (e) {
      if (!token.isCancelled) batch['error'] = _error(e);
    }
  }

  void preview(String text) {
    if (!_canPlan || _early != null || text.length < 160) return;
    final paras = paragraphs(text);
    if (paras.isEmpty) return;
    paras.removeLast();
    if (!readyForPreview(paras)) return;
    final frame = _EarlyFrame(paras, {'start':1,'end':paras.length,'limit':1},
        GenerationCancellationToken());
    _early = frame;
    final history = _history(null);
    frame.done = _planning = _planning.then((_) =>
        _performPlan(frame.paras, frame.batch, history, [], frame.token));
  }

  void committed(ImmersiveMessage message) {
    final draft = _early;
    _early = null;
    if (!_canPlan || !message.isAssistant || message.roomId != roomId ||
        message.formContext.form == 'q' || _records.containsKey(message.id)) {
      draft?.token.cancel();
      return;
    }
    final paragraphsNow = paragraphs(message.content);
    if (paragraphsNow.isEmpty) {
      draft?.token.cancel();
      return;
    }
    final id = message.id;
    final batches = <ArtMap>[];
    _records[id] = {'id':id, 'digest':_hash(message.content), 'batches':batches};
    var start = 1;
    if (draft != null && draft.paras.length <= paragraphsNow.length &&
        List.generate(draft.paras.length, (i) => draft.paras[i] == paragraphsNow[i]).every((v) => v)) {
      start = draft.paras.length+1;
      batches.add(draft.batch);
    } else {
      draft?.token.cancel();
    }
    if (start <= paragraphsNow.length) {
      final batch = <String,dynamic>{'start':start, 'end':paragraphsNow.length,
        'limit':finalLimit(paragraphsNow, start)};
      batches.add(batch);
    }
    // Save both paragraph windows before dispatching final analysis. A batch
    // without scenes already has a manual retry button. The initial write
    // survives page disposal, while the reply and room still have to match.
    final ready = _store(message, GenerationCancellationToken(), initial:true);
    for (final batch in batches) {
      _queueBatch(message, batch, ready:ready,
          early:identical(draft?.batch,batch) ? draft : null);
    }
    notify();
  }

  ImmersiveMessage? _find(String id) =>
      messages().where((m) => m.id == id && m.isAssistant && m.roomId == roomId).firstOrNull;

  Future<void> retry(String id, int start) async {
    final message = _find(id);
    final batch = batchesFor(id).where((b) => b['start'] == start).firstOrNull;
    if (message == null || batch == null || _maps(batch['scenes']).isNotEmpty) return;
    await _queueBatch(message, batch);
  }

  Future<void> _queueBatch(ImmersiveMessage message, ArtMap batch,
      {_EarlyFrame? early, Future<bool>? ready}) {
    final id = message.id;
    final key = '$id:true:${batch['start']}';
    if (!_canPlan || message.formContext.form == 'q' || _running.containsKey(key)) return Future.value();
    final token = _running[key] = early?.token ?? GenerationCancellationToken();
    final history = _history(id);
    // A manual "重新分析插图" after interruption authorizes planning alone.
    final auto = ready != null && settings['mode'] == 'auto';
    _planning = _planning.then((_) async {
      try {
        if (ready != null && !await ready) return;
        await _check(token);
        if (early == null) {
          final prior = batchesFor(id).takeWhile((b) => b != batch).toList();
          await _performPlan(paragraphs(message.content), batch, history, prior, token);
        } else {
          await early.done;
        }
        if (!await _store(message,token)) return;
        if (auto && settings['mode'] == 'auto') {
          for (final scene in _maps(batch['scenes'])) {
            unawaited(draw(id, scene['after'] as int));
          }
        }
      } catch (e) {
        if (!token.isCancelled) batch['error'] = _error(e);
      } finally {
        if (_running[key] == token) _running.remove(key);
        if (!_closed) notify();
      }
    });
    notify();
    return _planning;
  }


  Future<bool> _store(ImmersiveMessage m, GenerationCancellationToken token,
      {ArtMap? scene, ArtMap? replacement, String? blob, String? configRevision,
       bool initial = false}) {
    final result = _writing.then<bool>((_) async {
      if (initial && !(await secure.readIllustration()).enabled) {
        _records.remove(m.id);
        return false;
      }
      return _write(m,token,scene:scene, replacement:replacement,
          blob:blob,configRevision:configRevision);
    });
    _writing = result.then<void>((_) {}, onError:(Object _) {});
    return result;
  }

  Future<bool> _write(ImmersiveMessage m, GenerationCancellationToken token,
      {ArtMap? scene, ArtMap? replacement, String? blob, String? configRevision}) async {
    final fence = repository.stateFence;
    final record = _records[m.id];
    if (fence == null || record == null || token.isCancelled) return false;
    final sql = await db.database;
    final saved = await sql.transaction((txn) async {
      if (!await fence.matches(txn) ||
          await BrainWorkFence.value(txn, configKey) != _settingsRaw ||
          (configRevision != null &&
          await BrainWorkFence.value(txn, IllustrationJob.configRevisionKey) != configRevision)) {
        return false;
      }
      final source = await txn.rawQuery(
          "SELECT 1 FROM immersive_messages m JOIN immersive_rooms r ON r.id=m.room_id "
          "WHERE r.id=? AND r.status!='ended' AND m.id=? AND m.role='assistant' AND m.content=?",
          [roomId, m.id, m.content]);
      if (source.isEmpty || _records[m.id] != record || token.isCancelled) return false;
      final state = <String,dynamic>{...record, 'batches': [
        for (final b in batchesFor(m.id))
          {...b, if (b['scenes'] is List) 'scenes':[
            for (final s in _maps(b['scenes'])) if (s == scene && replacement != null) replacement else s,
          ]},
      ]};
      if (scene != null && blob != null) {
        await txn.insert('settings', {
          'key': _mediaKey(m.id, scene['after'] as int), 'value':blob,
        }, conflictAlgorithm:ConflictAlgorithm.replace);
      }
      await txn.insert('settings', {'key':'$_prefix${m.id}:', 'value':jsonEncode(state)},
          conflictAlgorithm:ConflictAlgorithm.replace);
      token.throwIfCancelled();
      return true;
    });
    if (saved && scene != null && replacement != null) {
      scene..clear()..addAll(replacement);
    }
    return saved;
  }

  Future<Uint8List?> image(String messageId, int after) async {
    if (!_records.containsKey(messageId)) return null;
    final id = await db.getSetting(_mediaKey(messageId, after));
    if (id == null || id.isEmpty) return null;
    final blob = await db.mediaBlobById(id);
    if (blob == null) return null;
    final file = await MediaBlobStorage(db: db).fileFor(blob.originalPath);
    return file.readAsBytes();
  }

  Future<void> draw(String messageId, int after,
      {List<ArtMap>? outfits, bool reframe = false}) {
    final key = '$messageId:false:$after';
    final message = _find(messageId);
    if (!_canPlan || message == null || message.formContext.form == 'q' ||
        _running.containsKey(key)) return Future.value();
    final batches = batchesFor(messageId);
    final scene = batches.expand((b) => _maps(b['scenes']))
        .where((s) => s['after'] == after).firstOrNull;
    if (scene == null) return Future.value();
    final token = _running[key] = GenerationCancellationToken();
    if (outfits != null) scene['outfitDraft'] = outfits;
    scene.remove('error');
    notify();
    _drawing = _drawing.then((_) async {
      try {
        await _check(token);
        final drawRevision = await db.getSetting(IllustrationJob.configRevisionKey) ?? '';
        final connection = await secure.readIllustration();
        if (!connection.enabled) throw const IllustrationFailure('disabled');
        if (!connection.configured) throw const IllustrationFailure('configuration');
        ArtMap target = {...scene};
        if (reframe) {
          final earlier = batches.where((b) => (b['end'] as int) < after).toList();
          final result = await _plan(paragraphs(message.content),
              {'start':after, 'end':after, 'limit':1}, _history(messageId), earlier, token);
          final updated = _maps(result['scenes']).firstOrNull;
          if (updated == null) throw const FormatException('该段没有合适的画面');
          target = updated;
        }
        final chars = _maps(target['chars']);
        // A saved frame owns the moment, not an obsolete style preset.
        // Re-pair the current look with its corresponding artists on redraw.
        for (var i = 0; i < chars.length; i++) {
          final id = chars[i]['id'];
          if (id != 'whale' && id != '@player') continue;
          final look = settings[id == 'whale' ? 'look' : 'playerLook'] as String;
          chars[i] = {...chars[i], 'look': await _translate(look,'en',token)};
        }
        if (outfits != null) {
          if (outfits.length != chars.length) throw const FormatException('角色数量变化');
          for (var i = 0; i < chars.length; i++) {
            final mode = outfits[i]['mode'] as String;
            final custom = mode == 'custom'
                ? await _translate(outfits[i]['text'] as String, 'en', token) : '';
            chars[i] = RoomArtEngine.applyOutfit(chars[i], mode, _split(custom));
          }
        }
        target['chars'] = chars;
        final record = _records[messageId]!;
        final level = RoomArtEngine.exposure(target, record['lastExposure'] as int?);
        target['exposureLevel'] = level;
        record['lastExposure'] = level;
        final cfg = <String,dynamic>{
          ...settings, 'model':connection.model,
          for (final k in ['artists','negative']) k:await _translate(settings[k] as String, 'en',token),
        };
        final body = RoomArtEngine.imageBody(cfg, target, IllustrationClient.newSeed());
        await _check(token);
        // Keep the last confirmed image until its replacement is durable.
        // If the page closes after dispatch, reopening must not resubmit.
        if (!await _store(message, token, scene:scene,
            replacement:{...scene,'unconfirmed':true}, configRevision:drawRevision)) {
          throw const BrainWorkInvalidated();
        }
        final current = await secure.readIllustration();
        if (!current.active || !current.sameTarget(connection) ||
            (await db.getSetting(IllustrationJob.configRevisionKey) ?? '') != drawRevision) {
          throw const IllustrationFailure('configuration_changed');
        }
        token.throwIfCancelled();
        final result = await renderer.generatePrepared(connection, body, cancel:token.whenCancelled);
        await _check(token);
        final storage = MessageAttachmentStorage(db:db);
        final draft = await storage.prepareImageBytes(bytes:result.bytes,
          source:'immersive_art', mimeType:result.mimeType, previewFromOriginal:true);
        try {
          await SharedMediaLock.run(() async {
            await _check(token);
            final media = await storage.commitDraft(draft, messageId: messageId);
            target.remove('outfitDraft');
            target.remove('unconfirmed');
            target.addAll({'saved':true, 'lastRequest':body,
              'revision':((scene['revision'] as int?) ?? 0)+1});
            if (!await _store(message, token, scene:scene, replacement:target,
                blob:media.blobId, configRevision:drawRevision)) {
              throw const BrainWorkInvalidated();
            }
          }, db:db);
        } finally {
          await storage.discardDraft(draft);
        }
      } catch (e) {
        if (!token.isCancelled) {
          scene['error'] = _error(e, drawing:true);
          if (scene['unconfirmed'] == true && e is IllustrationFailure &&
              (e.requestRejected || const {'quota','authorization','configuration_changed'}.contains(e.code))) {
            scene.remove('unconfirmed');
            // The renderer explicitly rejected this request. Keep this
            // diagnosis instead of warning about an uncertain charge.
            await _store(message, token).catchError((Object _) => false);
          }
        }
      } finally {
        if (_running[key] == token) _running.remove(key);
        if (!_closed) notify();
      }
    });
    return _drawing;
  }
}
