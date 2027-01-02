import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../database/app_database.dart';
import '../database/brain_work_fence.dart';

typedef FishingRow = Map<String, Object?>;
typedef FishingQuery = Future<FishingRow?> Function();
typedef ValleyFactsQuery = Future<FishingRow?> Function(String topic);

String _hash(List<Object?> fields) =>
    sha256.convert(utf8.encode(jsonEncode(fields))).toString();
String _two(int value) => value.toString().padLeft(2, '0');
String _date(int millis) {
  final d = DateTime.fromMillisecondsSinceEpoch(millis);
  return '${d.year}-${_two(d.month)}-${_two(d.day)} ${_two(d.hour)}:${_two(d.minute)}';
}

/// The binding pins identity across saves. Revision pins the particular
/// observation when two different categories are requested in the same turn.
class _SaveStamp {
  const _SaveStamp(this.identity, this.revision, this.savedAt, this.day, this.time);
  final String identity;
  final String revision;
  final int savedAt;
  final int day;
  final int time;
}

class _SavedRecord {
  const _SavedRecord(this._stamp);
  final _SaveStamp _stamp;
  String get identity => _stamp.identity;
  String get revision => _stamp.revision;
  int get savedAt => _stamp.savedAt;
  int get day => _stamp.day;
  String get label => identity.substring(0, 8).toUpperCase();
  String get saved => _date(savedAt);
}

class _RecordReader {
  _RecordReader(this.row);
  final FishingRow row;
  static final _uuid = RegExp(r'^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$');
  Never bad() => throw const FishingFailure('invalid');
  int number(String key, {int min = 1, int max = 9007199254740991}) {
    final v = row[key];
    if (v is! int || v < min || v > max) bad();
    return v;
  }
  String text(String key, {bool uuid = false}) {
    final v = row[key];
    if (v is! String || v.trim().isEmpty || v.length > 128 ||
        RegExp(r'[\x00-\x1f\x7f-\x9f\u2028\u2029]').hasMatch(v) ||
        (uuid && !_uuid.hasMatch(v))) bad();
    return v;
  }

  _SaveStamp stamp(int version) {
    if (row['version'] != version || row['version'] is! int) {
      throw const FishingFailure('unsupported_version');
    }
    final status = text('status');
    if (status == 'unsupported') throw const FishingFailure('unsupported_version');
    if (const {'disabled','updating','stale'}.contains(status)) {
      if (version == 2 && status == 'disabled') throw const FishingFailure('facts_disabled');
      throw FishingFailure(status);
    }
    if (status != 'ok' && status != 'empty') bad();
    text('gameVersion');
    final revision = text('revision', uuid: true);
    final id = _hash([text('saveId', uuid: true), text('branch', uuid: true),
      text('residentId')]);
    final saved = number('savedAt', max: 253402300799999);
    final day = number('day', max: 1000000);
    final clock = number('time', min: 0, max: 1440000359);
    return _SaveStamp(id, revision, saved, day, clock);
  }
}

class FishingSnapshot extends _SavedRecord {
  const FishingSnapshot._(_SaveStamp stamp,
      this.eventSavedAt, this.at, this.result, this.eventKey,
      [this.species, this.caught = false, this.origin, this.occurredAt]) : super(stamp);
  final int? eventSavedAt;
  final int? at;
  final String? result;
  final String? eventKey;
  final String? species;
  final bool caught;
  final String? origin;
  final int? occurredAt;
  String get attribution {
    final source = switch (origin) {
      'manual' => '用户手动推进',
      'auto' => '你自主推进',
      'takeover' => '用户接管后推进',
      _ => null,
    };
    if (source == null) return '这段由谁推进、现实发生时间均未知';
    return '$source · 现实发生时间 ${_date(occurredAt!)}（手机本地时间）';
  }
  String get gameTime {
    final t = at!;
    final d = t < 360 ? 1 : (t - 360) ~/ 1440 + 1;
    return '第$d天 ' + _two(t ~/ 60 % 24) + ':' + _two(t % 60);
  }

  String get summary {
    if (result == null) return '授权后还没有随档保存的钓鱼记录。';
    return '$result\n游戏时间 $gameTime · $attribution · 首次保存 ' + _date(eventSavedAt!);
  }

  static FishingSnapshot parse(FishingRow row) {
    final reader = _RecordReader(row);
    final stamp = reader.stamp(1);
    final bad = reader.bad, text = reader.text, number = reader.number;
    final status = row['status'];
    if (status == 'empty') {
      if (const ['seq','eventSavedAt','at','outcome','landed','itemId','itemName','sizeCm','origin','occurredAt']
          .any((key) => row[key] != null)) bad();
      return FishingSnapshot._(stamp, null, null, null, null);
    }
    final seq = number('seq');
    final first = number('eventSavedAt', max: stamp.savedAt);
    final origin = row['origin'];
    if (origin != null && !const {'manual', 'auto', 'takeover'}.contains(origin)) bad();
    if ((origin == null) != (row['occurredAt'] == null)) bad();
    final occurred = origin == null ? null : number('occurredAt', max: first);
    final at = number('at', min: 0, max: stamp.time);
    final outcome = text('outcome');
    final kept = number('landed', min: 0, max: 1) == 1;
    if (outcome != 'caught' && (kept || row['itemId'] != null || row['sizeCm'] != null)) bad();
    String fishName() {
      final fish = text('itemName');
      if (!RegExp(r'^[\u3400-\u9fffA-Za-z0-9·（）() -]{1,36}$').hasMatch(fish)) bad();
      return fish;
    }
    if (outcome == 'caught') text('itemId');
    if (outcome != 'caught' && outcome != 'escaped' && row['itemName'] != null) bad();
    final species = outcome == 'caught' || outcome == 'escaped' ? fishName() : null;
    final result = switch (outcome) {
      'caught' => '钓到「' + species! + '」' + number('sizeCm').toString() +
          ' 厘米，' + (kept ? '当时已放入背包。' : '当时没有放入背包。'),
      'escaped' => '「' + species! + '」跑掉了。',
      'empty' => '这一竿没有鱼咬钩。',
      'interrupted' => '这一竿中断了。',
      _ => bad(),
    };
    return FishingSnapshot._(stamp, first, at, result, _hash([stamp.identity, seq]),
        species, outcome == 'caught', origin as String?, occurred);
  }
}

/// A short-lived view. Neither the row nor its text is stored as a binding.
class ValleyFactsSnapshot extends _SavedRecord {
  const ValleyFactsSnapshot._(_SaveStamp stamp, this.topic, this.facts, this.resultTimes) : super(stamp);
  static const labels = <String, String>{
    'schedule':'日程', 'commitments':'约定', 'chat':'聊天', 'diary':'日记', 'results':'日常结果',
  };
  static const topics = <String>{'schedule', 'commitments', 'chat', 'diary', 'results'};
  final String topic;
  final List<String> facts;
  // Absent on older providers. Zero means unknown or not a personal result.
  final List<int>? resultTimes;
  String get gameTime => '第$day天 ' + _two(_stamp.time ~/ 60 % 24) + ':' + _two(_stamp.time % 60);

  static ValleyFactsSnapshot parse(FishingRow row, String topic) {
    final reader = _RecordReader(row);
    final stamp = reader.stamp(2);
    if (!topics.contains(topic) || row['topic'] != topic) reader.bad();
    final raw = row['facts'];
    if (raw is! String || raw.length > 6144) reader.bad();
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      reader.bad();
    }
    if (decoded is! List || decoded.length > 5 ||
        decoded.isEmpty != (row['status'] == 'empty')) reader.bad();
    final facts = <String>[];
    for (final line in decoded) {
      if (line is! String || line.trim().isEmpty || line.length > 180 ||
          RegExp(r'[\x00-\x1f\x7f-\x9f\u2028\u2029]').hasMatch(line) ||
          line.runes.any((c) => c >= 0xd800 && c <= 0xdfff)) reader.bad();
      facts.add(line);
    }
    List<int>? times;
    if (row.containsKey('resultTimes')) {
      final values = row['resultTimes'];
      if (topic != 'results' || values is! List || values.length != facts.length ||
          values.any((at) => at is! int || at < 0 || at > stamp.savedAt)) reader.bad();
      times = List<int>.unmodifiable(values);
    }
    return ValleyFactsSnapshot._(stamp, topic, List.unmodifiable(facts), times);
  }
}

class FishingFailure implements Exception {
  const FishingFailure(this.code);
  final String code;

  String get message => switch (code) {
    'unsupported_android' => '山谷联动需要 Android 12 或更高版本。',
    'not_installed' => '这台手机上没有找到小鲸鱼山谷。',
    'unsupported_version' => '山谷版本不兼容，请检查两个应用的版本。',
    'untrusted_provider' => '无法确认山谷应用的身份，已停止读取。',
    'permission_denied' => '没有读取权限，请检查是否安装了配套版本。',
    'facts_disabled' => '山谷未开启生活记录读取。请在山谷「小鲸鱼联动」确认读取范围，重新授权后再绑定。',
    'disabled' => '山谷尚未授权。请在山谷「小鲸鱼联动」中选择居民并授权。',
    'updating' => '存档正在更新或上次保存中断。请稍后重试，持续出现时在山谷重新授权。',
    'stale' || 'invalid' => '这份记录暂时无法核实，请在山谷重新保存并检查授权。',
    'timeout' => '山谷读取超时，请稍后重试。',
    'stopping' => '已关闭自主游玩，暂未核实停止结果。请打开山谷确认暂停，再解除绑定。',
    'busy' => '上一次查询还在结束，请稍后重试。',
    'changed' => '存档、居民或授权发生变化，请重新核对并确认绑定。',
    'unbound' => '请先在小鲸鱼的「更多 → 能力 → 小鲸鱼山谷」确认绑定。',
    'interrupted' => '当前会话已变化，本次核对已取消。',
    _ => '暂时无法读取山谷记录，请稍后重试。',
  };
}

/// One independently confirmed save, branch and resident per device.
/// A restore starts a new scope, even when a backup contains the same chat.
class ValleyFishingLink {
  ValleyFishingLink({required this.query, this.queryFacts, required this.scope,
      required this.readToken, required Future<void> Function(String?) writeToken})
      : _write = ((value, valid) async {
          if (valid == null || await valid()) await writeToken(value);
        });
  ValleyFishingLink._local({required this.query, required this.queryFacts,
      required this.scope, required this.readToken,
      required Future<void> Function(String?, Future<bool> Function()?) write})
      : _write = write;
  final FishingQuery query;
  final ValleyFactsQuery? queryFacts;
  final Future<String> Function() scope;
  final Future<String?> Function() readToken;
  final Future<void> Function(String?, Future<bool> Function()?) _write;

  static const _channel = MethodChannel('cn.littlewhale.companion/valley');

  factory ValleyFishingLink.local(AppDatabase db) {
    Future<File> file() async => File((await getApplicationSupportDirectory()).path +
        '/valley-link-v1');
    return ValleyFishingLink._local(
      query: () => _channel.invokeMapMethod<String, Object?>('latestFishing'),
      queryFacts: (topic) => _channel.invokeMapMethod<String, Object?>('savedFacts', topic),
      scope: () async {
        if (db.isSimulation) throw const FishingFailure('interrupted');
        final sql = await db.database;
        return sql.transaction((txn) async {
          if (!await BrainWorkFence.workAllowed(txn)) throw const FishingFailure('interrupted');
          final id = await BrainWorkFence.value(txn, 'state_lineage_id');
          if (id.isEmpty) throw const FishingFailure('interrupted');
          return _hash([id, await BrainWorkFence.value(txn, 'runtime_state_epoch_v1'),
            await BrainWorkFence.value(txn, AppDatabase.videoRestoreScopeKey)]);
        });
      },
      readToken: () async {
        final f = await file();
        if (!await f.exists() || await f.length() > 256) return null;
        return f.readAsString();
      },
      write: (value, valid) async {
        final f = await file();
        if (value == null) {
          if (await f.exists() && (valid == null || await valid())) await f.delete();
          return;
        }
        final temp = File(f.path + '.' + const Uuid().v4());
        try {
          await temp.writeAsString(value, flush: true);
          if (valid != null && !await valid()) throw const FishingFailure('interrupted');
          await temp.rename(f.path);
        } finally {
          if (await temp.exists()) await temp.delete();
        }
      },
    );
  }

  static String? _identity(String? token, String owner) {
    if (token == null) return null;
    final parts = token.split('.');
    if (parts.length != 3 || parts.first != owner ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(parts[1]) ||
        !_RecordReader._uuid.hasMatch(parts.last)) return null;
    return parts[1];
  }

  Future<String?> binding() async {
    final token = await readToken();
    return token == null ? null : _identity(token, await scope());
  }

  // Local nonce only. Never attach this to a tool result or persist it in chat.
  Future<String?> bindingEpoch() async {
    try {
      final owner = await scope();
      final token = await readToken();
      if (token == null || _identity(token, owner) == null) return null;
      return token.split('.').last;
    } on FishingFailure {
      rethrow;
    } catch (_) {
      throw const FishingFailure('interrupted');
    }
  }

  Future<bool> linked() async {
    try { return await binding() != null; } catch (_) { return false; }
  }

  Future<void> disconnect() => _write(null, null);

  /// Re-read exactly the projections used for this prompt. During a chat
  /// transaction the caller already holds the DB work fence, so only consult
  /// the device binding file and the external provider (no nested DB calls).
  Future<bool> matchesRead({
    required String epoch,
    required bool inTransaction,
    FishingSnapshot? fishing,
    List<ValleyFactsSnapshot> facts = const [],
  }) async {
    try {
      if (fishing == null && facts.isEmpty) return false;
      final token = await readToken();
      if (token == null || token.split('.').last != epoch) return false;
      final bound = _identity(token, inTransaction ? token.split('.').first : await scope());
      if (bound == null) return false;
      // The two allowed projections share one provider timeout. A timed-out
      // first call must not start the next read after the transaction exits.
      final elapsed = Stopwatch()..start();
      Future<T> verify<T>(FishingQuery fetch, T Function(FishingRow) parse) {
        final left = const Duration(seconds: 3) - elapsed.elapsed;
        if (left <= Duration.zero) throw const FishingFailure('timeout');
        return _read(fetch, parse).timeout(left);
      }
      bool same(_SavedRecord a, _SavedRecord b) =>
          a.identity == bound && b.identity == bound && a.revision == b.revision &&
          a.savedAt == b.savedAt && a.day == b.day && a._stamp.time == b._stamp.time;
      for (final before in facts) {
        final fetch = queryFacts;
        if (fetch == null || await readToken() != token) return false;
        final after = await verify(() => fetch(before.topic),
            (row) => ValleyFactsSnapshot.parse(row, before.topic));
        if (!same(before, after) || jsonEncode(before.facts) != jsonEncode(after.facts) ||
            jsonEncode(before.resultTimes) != jsonEncode(after.resultTimes)) {
          return false;
        }
      }
      if (fishing != null) {
        if (await readToken() != token) return false;
        final after = await verify(query, FishingSnapshot.parse);
        if (!same(fishing, after) || fishing.eventKey != after.eventKey ||
            fishing.origin != after.origin || fishing.occurredAt != after.occurredAt ||
            fishing.at != after.at || fishing.eventSavedAt != after.eventSavedAt ||
            fishing.result != after.result) return false;
      }
      return (inTransaction || await bindingEpoch() == epoch) && await readToken() == token;
    } catch (_) {
      return false;
    }
  }

  Future<T> _read<T>(FishingQuery fetch, T Function(FishingRow) parse) async {
    try {
      final row = await fetch().timeout(const Duration(seconds: 3));
      if (row == null) throw const FishingFailure('unavailable');
      return parse(row);
    } on TimeoutException {
      throw const FishingFailure('timeout');
    } on PlatformException catch (e) {
      throw FishingFailure(e.code);
    } on MissingPluginException {
      throw const FishingFailure('unsupported_version');
    }
  }

  /// The UI asks for confirmation using the public short fingerprint, then
  /// checks the actual provider and local scope again before committing.
  Future<FishingSnapshot> inspect({
    Future<bool> Function(String label, int day)? confirm,
    Future<bool> Function()? currentTurn,
  }) => _inspect(() => _read(query, FishingSnapshot.parse), confirm: confirm, currentTurn: currentTurn);

  Future<ValleyFactsSnapshot> inspectFacts(String topic, {required Future<bool> Function() currentTurn}) async {
    if (!ValleyFactsSnapshot.topics.contains(topic)) throw const FishingFailure('invalid');
    final fetch = queryFacts;
    if (fetch == null) throw const FishingFailure('unsupported_version');
    return _inspect(() => _read(() => fetch(topic),
        (row) => ValleyFactsSnapshot.parse(row, topic)), currentTurn: currentTurn);
  }

  // Reuse the binding fence without persisting raw IDs in the main app.
  // This proof is only for the separate, signed local play service.
  Future<Map<String,String>> playIdentity(Future<bool> Function() current) async {
    late Map<String,String> identity;
    await _inspect(() => _read(query, (row) {
      final snap = FishingSnapshot.parse(row);
      identity = {for (final key in ['saveId','branch','residentId']) key:row[key]! as String};
      return snap;
    }), currentTurn:current);
    return identity;
  }

  Future<T> _inspect<T extends _SavedRecord>(Future<T> Function() read, {
    Future<bool> Function(String label, int day)? confirm,
    Future<bool> Function()? currentTurn,
  }) async {
    try {
      final owner = await scope();
      final previous = await readToken();
      final bound = _identity(previous, owner);
      if (bound == null && confirm == null) throw const FishingFailure('unbound');
      Future<void> check(String? expected) async {
        if ((currentTurn != null && !await currentTurn()) ||
            owner != await scope() || expected != await readToken()) {
          throw const FishingFailure('interrupted');
        }
      }
      await check(previous);
      final snapshot = await read();
      await check(previous);
      if (bound == snapshot.identity) return snapshot;
      if (confirm == null) throw const FishingFailure('changed');
      if (!await confirm(snapshot.label, snapshot.day)) {
        throw const FishingFailure('cancelled');
      }
      await check(previous);
      final fresh = await read();
      await check(previous);
      if (fresh.identity != snapshot.identity) throw const FishingFailure('changed');
      final token = [owner, fresh.identity, const Uuid().v4()].join('.');
      try {
        await _write(token, () async {
          await check(previous);
          return currentTurn == null || await currentTurn();
        });
        await check(token);
        if (currentTurn != null && !await currentTurn()) {
          throw const FishingFailure('interrupted');
        }
      } catch (_) {
        // An interrupted write can already have published its binding. Do
        // not leave it active, or revoke a subsequent confirmation.
        await _write(null, () async => await readToken() == token);
        rethrow;
      }
      return fresh;
    } on FishingFailure {
      rethrow;
    } catch (_) {
      throw const FishingFailure('unavailable');
    }
  }
}
