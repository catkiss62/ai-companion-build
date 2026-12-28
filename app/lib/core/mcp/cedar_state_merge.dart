/// Three-way merge for an activity snapshot. Independent edits survive; a
/// conflicting edit is rejected rather than authorizing an old remote action.
abstract final class CedarStateMerge {
  static final Object _missing=Object();
  static Map<String,Object?>? merge(Map<String,Object?> base,Map<String,Object?> desired,Map<String,Object?> current) {
    try {return Map<String,Object?>.from(_merge(base,desired,current,'') as Map);}
    on _StateConflict {return null;}
  }
  static bool _same(Object? a,Object? b) {
    if(identical(a,b))return true;
    if(a is Map && b is Map)return a.length==b.length && a.keys.every((k)=>b.containsKey(k) && _same(a[k],b[k]));
    if(a is List && b is List)return a.length==b.length && List.generate(a.length,(i)=>i).every((i)=>_same(a[i],b[i]));
    return a==b;
  }
  static Object? _merge(Object? base,Object? desired,Object? current,String field) {
    if(_same(base,desired))return current;
    if(_same(base,current) || _same(desired,current))return desired;
    // Deleting the last receipt omits the map entirely. An already dispatched
    // move must still commit its event without reviving a deleted slot.
    if (field == 'receipt_notes' && base is Map && desired is Map &&
        identical(current, _missing)) {
      current = const <String, Object?>{};
    }
    if(base is Map && desired is Map && current is Map) {
      if(field=='session' && base['id']!=current['id'])throw const _StateConflict();
      final result=<String,Object?>{};
      for(final key in {...base.keys,...current.keys,...desired.keys}) {
        if (field == 'receipt_notes' && base.containsKey(key) &&
            !current.containsKey(key)) continue;
        final value=_merge(base.containsKey(key)?base[key]:_missing,
          desired.containsKey(key)?desired[key]:_missing,current.containsKey(key)?current[key]:_missing,key.toString());
        if(!identical(value,_missing))result[key.toString()]=value;
      }
      return field == 'receipt_notes' && result.isEmpty ? _missing : result;
    }
    if(field=='updated_at' && desired is int && current is int)return desired>current?desired:current;
    if(base is List && desired is List && current is List &&
        const {'sessions','queued_switches','notices','events'}.contains(field)) {
      final key=field=='sessions'?'game_id':'id';
      Map<String,Object?> index(List rows) {
        final indexed=<String,Object?>{};
        for(final row in rows) {
          if(row is! Map || row[key] is! String || (row[key] as String).isEmpty || indexed.containsKey(row[key]))throw const _StateConflict();
          indexed[row[key] as String]=row;
        }
        return indexed;
      }
      final old=index(base),next=index(desired),live=index(current),result=<Object?>[];
      for(final id in {...live.keys,...next.keys,...old.keys}) {
        final value=_merge(old.containsKey(id)?old[id]:_missing,
          next.containsKey(id)?next[id]:_missing,live.containsKey(id)?live[id]:_missing,field=='sessions'?'session':'entry');
        if(!identical(value,_missing))result.add(value);
      }
      // Only the store can check unresolved writes and pending delivery
      // before evicting a session. Do not silently truncate concurrent saves.
      if(field=='sessions') return result;
      final limit=field=='queued_switches'?8:24;
      return result.length<=limit?result:result.sublist(result.length-limit);
    }
    throw const _StateConflict();
  }
}
class _StateConflict implements Exception {const _StateConflict();}
