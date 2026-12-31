part of 'valley_vision.dart';

const _noReplay = FishingFailure('replay_off');
const _missingReplay = FishingFailure('missing_replay');
const _kinds = {
  'duel':'与黑曜海龙交战，画面不证明胜负', 'watch':'远观黑曜海龙，没有交战', 'battle':'矿区交战，画面不证明胜负',
  'sign':'矿区发现异常，尚未辨认，无图', 'farm':'公共农田地块变化，不能据此认定耕种者或收成',
  'home':'室内固定陈设示意，不能证明归属或私人改装',
};
const _phases = {'start':'开场', 'middle':'中段', 'end':'后段',
  'before':'上次保存', 'after':'变化后', 'room':'室内布局'};
int get _now => DateTime.now().millisecondsSinceEpoch;
String _gameTime(int day, int minute) =>
    '第 $day 天 ${minute ~/ 60 % 24}:${(minute%60).toString().padLeft(2,'0')}';

/// Optional second permission for historical images. A fresh image grant
/// invalidates it even when the player, resident and save have the same names.
extension ReplayConsent on ValleyVision {
  Future<bool> hasReplayConsent() async =>
      (await (await _database).query('replay_consent',limit:1)).isNotEmpty;

  Future<void> disableReplay() async {
    await (await _database).delete('replay_consent');
  }
}

extension SavedReplays on ValleyVisionSession {
  Future<FishingRow> _fetchReplay(String method,[String? key]) async {
    final row = await _host._read(method,key);
    if (row['version'] != 5 || row['status'] == 'disabled') throw _noReplay;
    if (row['status'] == 'empty') throw _missingReplay;
    if (ValleyViewScope.parse({...row,'version':4}).stamp != scope.stamp) throw _changed;
    final grant = row['replayGrant'];
    if (grant is! String || !_uuid.hasMatch(grant)) throw _invalid;
    return row;
  }

  Future<String?> _epoch(String grant) async {
    final rows = await (await _host._database).query('replay_consent',
        where:'owner=?',whereArgs:[decisionHash([marker,grant])]);
    return rows.firstOrNull?['epoch'] as String?;
  }

  // Called only from the owner's foreground confirmation. No model or PNG.
  Future<void> enableReplay() async {
    if (!await current()) throw _changed;
    final row = await _fetchReplay('replayList');
    final grant = row['replayGrant'] as String;
    if (!await current()) throw _changed;
    final sql = await _host._database;
    final epoch = const Uuid().v4();
    await sql.transaction((tx) async {
      if ((await tx.query('permission',where:'nonce=?',whereArgs:[_nonce])).isEmpty) throw _changed;
      await tx.insert('replay_consent', {'id':1,'owner':decisionHash([marker,grant]),'epoch':epoch},
          conflictAlgorithm:ConflictAlgorithm.replace);
    });
    try {
      if (await current() && (await _fetchReplay('replayList'))['replayGrant']==grant &&
          await _epoch(grant)==epoch && await current()) return;
    } catch (_) {}
    await sql.delete('replay_consent',where:'epoch=?',whereArgs:[epoch]);
    throw _changed;
  }

  Future<ValleyReplayBook> replays() async {
    if (!await _host.hasReplayConsent()) throw _noReplay;
    if (!await current()) throw _changed;
    if (_book != null) return _book!;
    final row = await _fetchReplay('replayList');
    final grant = row['replayGrant'] as String;
    final epoch = await _epoch(grant);
    if (epoch == null) throw _noReplay;
    final book = ValleyReplayBook._(this,grant,epoch,_parseCatalogue(row,scope));
    _book = book;
    if (!await current()) throw _changed;
    return book;
  }
}

int _integer(Object? v,int low,int high) {
  if (v is! int || v<low || v>high) throw _invalid;
  return v;
}

String _field(Map m,String key,RegExp pattern) {
  final value=m[key];
  if (value is! String || !pattern.hasMatch(value)) throw _invalid;
  return value;
}

class _Moment {
  _Moment(Map m)
      : source=_field(m,'source',_uuid),
        day=_integer(m['day'],1,1000000), minute=_integer(m['time'],0,1440000359),
        savedAt=_integer(m['savedAt'],1,253402300799999);
  final int day, minute, savedAt;
  final String source;
  String get label => _gameTime(day,minute);
  List<Object> get values => [source,day,minute,savedAt];
}

class _FrameMoment extends _Moment {
  _FrameMoment(Map m) : phase=_field(m,'phase',RegExp(r'^(start|middle|end|room|before|after)$')),
      digest=_field(m,'digest',_digest),
      generated=_integer(m['generatedAt'],1,253402300799999),super(m);
  final String phase,digest;
  final int generated;
  @override
  List<Object> get values => [...super.values,phase,digest,generated];
}

class ValleyEpisode extends _Moment {
  ValleyEpisode._(Map m) : event=_field(m,'event',_uuid),
      kind=_field(m,'kind',RegExp(r'^(watch|duel|battle|sign|farm|home)$')),
      location=_field(m,'location',RegExp(r'^[^\x00-\x1f\x7f-\x9f\u2028\u2029]{1,64}$')),
      expiresAt=_integer(m['expiresAt'],_now+1,253402300799999),
      _frames=List.unmodifiable((m['frames'] as List).map((v)=>_FrameMoment(v as Map))),super(m) {
    if (expiresAt<=savedAt || expiresAt-savedAt>const Duration(hours:72).inMilliseconds ||
        _frames.length>3 || location.trim().isEmpty) throw _invalid;
    final list = _frames.map((v)=>v.phase).join(',');
    final valid = switch(kind) {
      'sign' => list.isEmpty,
      'home' => list=='room',
      'farm' => list=='before,after',
      _ => const {'start','middle','end','start,middle','start,end','middle,end','start,middle,end'}.contains(list),
    };
    if (!valid) throw _invalid;
    for (final f in _frames) {
      if (f.phase=='before') {
        if (f.savedAt>savedAt || f.minute>minute || f.day>day || f.source==source) throw _invalid;
      } else if (f.source!=source || f.minute!=minute || f.day!=day || f.savedAt!=savedAt) {
        throw _invalid;
      }
    }
  }
  final String event, kind, location;
  final int expiresAt;
  final List<_FrameMoment> _frames;
  int get count => _frames.length;
  String get stamp => decisionHash([event,kind,location,expiresAt,values,
      for(final f in _frames) f.values]);
  String get labelWithPlace => '$label · $location · ${_kinds[kind]}';
  String get summary => '$labelWithPlace ${[
    for (final (i,f) in _frames.indexed) '${i+1}=${_phases[f.phase]}(${f.label})',
  ].join('，')}';
}

List<ValleyEpisode> _parseCatalogue(FishingRow row, ValleyViewScope scope) {
  try {
    final text=row['entries'];
    if (text is! String || text.length>65536) throw _invalid;
    final items=jsonDecode(text) as List;
    if (items.length>12) throw _invalid;
    final events=<String>{};
    return List.unmodifiable(items.map((item) {
      final e=ValleyEpisode._(item as Map);
      if (!events.add(e.event) || e.savedAt>scope.savedAt || e.minute>scope.minute ||
          e.day>scope.day) throw _invalid;
      return e;
    }));
  } catch (_) { throw _invalid; }
}

/// Model-visible numbers are local to one catalogue. The provider accepts
/// only immutable event/ordinal pairs, never a model-provided path.
class ValleyReplayBook {
  ValleyReplayBook._(this._session,this._grant,this._epoch,this.episodes);
  final ValleyVisionSession _session;
  final String _grant,_epoch;
  final List<ValleyEpisode> episodes;
  final _taken=<String,String>{};
  String reference(ValleyEpisode e) => decisionHash([_epoch,e.stamp]);
  String get stamp => decisionHash([_epoch,for(final e in episodes)e.stamp]);

  Future<bool> _current() async {
    if (await _session._epoch(_grant)!=_epoch) return false;
    final row=await _session._fetchReplay('replayList');
    if (row['replayGrant']!=_grant) return false;
    final fresh=_parseCatalogue(row,_session.scope);
    if (decisionHash([_epoch,for(final e in fresh)e.stamp])!=stamp) return false;
    for (final item in _taken.entries) {
      final data=await _session._fetchReplay('replayStamp',item.key);
      if (data['replayGrant']!=_grant || _proof(data,item.key)!=item.value) return false;
    }
    return await _session._epoch(_grant)==_epoch;
  }

  String _proof(FishingRow row,String key) {
    final raw=row['entry'];
    if (raw is! String || raw.length>4608) throw _invalid;
    final e=ValleyEpisode._(jsonDecode(raw) as Map);
    final index=_integer(row['index'],0,e.count-1);
    final f=e._frames[index];
    final w=_integer(row['width'],1,1536), h=_integer(row['height'],1,1536);
    if (w*h>1572864 || key!='${e.event}/$index' || f.digest!=row['digest'] ||
        !episodes.any((a)=>a.stamp==e.stamp)) throw _invalid;
    return decisionHash([stamp,e.stamp,index,w,h,f.digest]);
  }

  Future<String> look(ValleyEpisode episode, int number, {required String requestId, required String focus}) async {
    if (!episodes.contains(episode) || number<1 || number>episode.count) throw _missingReplay;
    if (!await _session.current()) throw _changed;
    final key='${episode.event}/${number-1}';
    final row=await _session._fetchReplay('replayView',key);
    if (row['replayGrant']!=_grant) throw _changed;
    final proof=_proof(row,key);
    final f=episode._frames[number-1];
    final frame=ValleyViewFrame._('replay','replay',episode.kind,episode.location,
        f.digest,proof,_session.scope,row['width'] as int,row['height'] as int);
    final png=await frame.decode(row['png']);
    _taken[key]=proof;
    if (!await _session.current()) throw _changed;
    final evidence='山谷历史回看，${episode.labelWithPlace}。第 $number 帧，${_phases[f.phase]}，${f.label}。'
        '根据对应游戏记录重绘，非当前画面或当时原始截图。只描述确实可见的细节。';
    return _session._describeFrame(frame,png,requestId,focus,evidence,replay:reference(episode));
  }
}
