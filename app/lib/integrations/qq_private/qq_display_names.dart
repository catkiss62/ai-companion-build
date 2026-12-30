import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import '../../core/qq/qq_mention_targets.dart';
import 'qq_store.dart';

/// Presentation metadata only: names never authorize an owner or enter policy.
class QqDisplayNames {
  QqDisplayNames({Map<String,String>? groups,Map<String,String>? members})
    :groups=groups??{},members=members??{};
  final Map<String,String> groups,members;
  // Keep the v1 members map as the account nickname, including on old saves.
  final _cards = <String,String>{};
  // Empty cards need a clock too. Missing fields carry no new information.
  final _updated = <String,({int nickname,int card})>{};
  // Short-lived index of actual platform mentions. Do not resolve arbitrary
  // user-typed IDs against the group's name cache.
  final _mentions = <String,Map<String,String>>{};
  static const diagnosticKey = 'qq_group_name_diagnostics_v1';
  static const _events = {'GROUP_MESSAGE_CREATE','GROUP_AT_MESSAGE_CREATE'};
  static String shortId(String value)=>value.length<=6?value:value.substring(value.length-6);
  static String key(String scope)=>'qq_display_names_v1:$scope';
  static String memberKey(String group,String member)=>QqStore.hash([group,member]);
  static String clean(String value,int limit)=>String.fromCharCodes(value.runes
    .where((r)=>r>=32 && r!=127 && !(r>=0x202a && r<=0x202e) && !(r>=0x2066 && r<=0x2069)).take(limit)).trim();
  String group(String target)=>groups[target]??'未命名群聊';
  String? member(String group,String member) {
    final id=memberKey(group,member);
    return _cards[id] ?? members[id];
  }

  Map<String,Object?> _label(String id) {
    final card=clean(_cards[id]??'',80), nick=clean(members[id]??'',80);
    return {
      if(card.isNotEmpty || nick.isNotEmpty) 'display_name':card.isEmpty?nick:card,
      if(card.isNotEmpty) 'display_name_source':'member_nickname',
      if(card.isNotEmpty && nick.isNotEmpty && nick!=card) 'qq_nickname':nick,
    };
  }

  Map<String,Object?> speakerLabel(String group,String sender)=>_label(memberKey(group,sender));

  List<Map<String,Object?>> mentionLabels(Iterable<Map<String,Object?>> rows) {
    final result=<Map<String,Object?>>[];
    final seen=<String>{};
    var budget=440;
    for(final row in rows) {
      final links=_mentions[row['id']];
      if(links==null || row['role']!='user') continue;
      for(final link in links.entries) {
        if(!seen.add(link.key)) continue;
        final label=_label(link.value);
        if(label.isEmpty) continue;
        final item=<String,Object?>{'speaker_key':link.key,...label};
        final cost=jsonEncode(item).length+1;
        if(cost>budget) continue;
        result.add(item);
        budget-=cost;
        if(result.length==8) return result;
      }
    }
    return result;
  }
  static Future<QqDisplayNames> read(DatabaseExecutor sql,String scope)async{
    final rows=await sql.query('settings',columns:['value'],where:'key=?',whereArgs:[key(scope)],limit:1);
    try {
      final v=rows.isEmpty?const <String,dynamic>{}:jsonDecode(rows.single['value'] as String) as Map;
      Map<String,String> strings(Object? raw)=>raw is Map?{
        for(final e in raw.entries) if(e.key is String && e.value is String)e.key as String:e.value as String}:{};
      final names=QqDisplayNames(groups:strings(v['groups']),members:strings(v['members']));
      names._cards.addAll(strings(v['cards']));
      final updated=v['updated'], fields=v['field_times'], mentions=v['mentions'];
      if(updated is Map) {
        for(final e in updated.entries) {
          final id=e.key, last=e.value;
          if(id is! String || last is! int) continue;
          // v1 saves only have one timestamp. Use it as a conservative floor
          // for both fields until we observe them separately.
          final pair=fields is Map?fields[id]:null;
          if(pair case [int nick,int card] when nick>=0 && card>=0 &&
              nick<=last && card<=last && (nick==last || card==last)) {
            names._updated[id]=(nickname:nick,card:card);
          } else {
            names._updated[id]=(nickname:last,card:last);
          }
        }
      }
      if(mentions is Map) {
        for(final e in mentions.entries) {
          if(e.key is String) names._mentions[e.key as String]=strings(e.value);
        }
      }
      return names;
    }catch(_){return QqDisplayNames();}
  }
  static Future<void> write(DatabaseExecutor sql,String scope,{String? group,String? name,String? member,String? nickname})async{
    final names=await read(sql,scope);
    if(group!=null && name!=null) {
      final value=clean(name,80);
      if(value.isEmpty) {names.groups.remove(group);} else {names.groups[group]=value;}
    }
    if(group!=null && member!=null && nickname!=null) {
      final value=clean(nickname,80);
      if(value.isNotEmpty) {
        final id=memberKey(group,member);names.members.remove(id);names.members[id]=value;
      }
    }
    await names._save(sql,scope);
  }

  Future<void> _save(DatabaseExecutor sql,String scope) async {
    while(groups.length>200) {groups.remove(groups.keys.first);}
    while(members.length>1000) {
      final oldest=members.keys.first;
      members.remove(oldest);
      _cards.remove(oldest);
      _updated.remove(oldest);
    }
    while(_updated.length>1000) {
      final oldest=_updated.keys.first;
      _updated.remove(oldest);
      _cards.remove(oldest);
      members.remove(oldest);
    }
    while(_mentions.length>64) {_mentions.remove(_mentions.keys.first);}
    await sql.insert('settings',{'key':key(scope),'value':jsonEncode({
      'groups':groups,'members':members,'cards':_cards,'mentions':_mentions,
      'updated':{for(final e in _updated.entries)
        e.key:e.value.nickname>e.value.card?e.value.nickname:e.value.card},
      'field_times':{for(final e in _updated.entries) if(e.value.nickname!=e.value.card)
        e.key:[e.value.nickname,e.value.card]},
    })},
      conflictAlgorithm:ConflictAlgorithm.replace);
  }

  static String _state(Object? raw)=>raw is! String?'missing':clean(raw,80).isEmpty?'empty':'present';

  // Store one batch after archive deduplication. No name affects routing.
  static Future<void> observe(DatabaseExecutor sql,String scope,{required String group,
      required String sender,required Map<String,dynamic> event,required int observedAt,
      required String outerText}) async {
    final type=event['_trusted_event_type'], author=event['author'];
    if(!_events.contains(type) || author is! Map || author['member_openid']!=sender) return;
    final names=await read(sql,scope);
    final audit=<Map<String,Object?>>[];
    var changed=false;
    void update(String member,Map fields,String source) {
      final id=memberKey(group,member);
      final account=fields['username'], card=fields['member_nickname'];
      final nick=account is String?clean(account,80):'';
      final prior=names._updated[id]??(nickname:0,card:0);
      final useNick=nick.isNotEmpty && observedAt>=prior.nickname;
      final newCard=card is String && observedAt>=prior.card?clean(card,80):null;
      final stale=(nick.isNotEmpty && !useNick) || (card is String && newCard==null);
      if(useNick || newCard!=null) {
        if(useNick) {
          names.members.remove(id);
          names.members[id]=nick;
        }
        // Only a supplied string can replace or clear a previously known card.
        if(newCard!=null) {
          if(newCard.isEmpty) {names._cards.remove(id);} else {names._cards[id]=newCard;}
        }
        names._updated.remove(id);
        names._updated[id]=(nickname:useNick?observedAt:prior.nickname,
          card:newCard!=null?observedAt:prior.card);
        changed=true;
      }
      final label=names._label(id);
      audit.add({'at':observedAt,'event':type,'source':source,
        'username':_state(account),'member_nickname':_state(card),'stale':stale,
        if(nick.isNotEmpty && card is String && clean(card,80).isNotEmpty)'same':nick==clean(card,80),
        'used':label.isEmpty?'none':!names._cards.containsKey(id)?'username':
          label.containsKey('qq_nickname')?'both':'card'});
    }
    update(sender,author,'author');
    final entries=event['mentions'];
    final links=<String,String>{};
    final innerOnly=outerText.trim().isEmpty && event['content'] is String &&
        (event['content'] as String).trim().isNotEmpty;
    if(entries is List && !innerOnly) {
      final cid=QqStore.conversationId(scope,'group',group);
      for(final entry in entries.whereType<Map>().take(64)) {
        if(!QqMentionTargets.individual(entry) || entry['bot']==true || entry['is_you']==true) continue;
        final id=QqMentionTargets.valid(entry['member_openid'])?entry['member_openid']:entry['id'];
        if(id is! String || !QqMentionTargets.valid(id) || id==sender) continue;
        final speaker=memberKey(cid,id).substring(0,12);
        if(links.containsKey(speaker)) continue;
        links[speaker]=memberKey(group,id);
        update(id,entry,'mention');
        if(links.length==8) break;
      }
    }
    if(links.isNotEmpty) {
      names._mentions[QqStore.hash([scope,'group',group,event['id']])]=links;
      changed=true;
    }
    if(changed) await names._save(sql,scope);
    final prior=await sql.query('settings',columns:['value'],where:'key=?',whereArgs:[diagnosticKey],limit:1);
    final items=diagnostics(prior.isEmpty?'':prior.single['value'] as String)..addAll(audit);
    await sql.insert('settings',{'key':diagnosticKey,'value':jsonEncode(
        items.length<=32?items:items.sublist(items.length-32))},conflictAlgorithm:ConflictAlgorithm.replace);
  }

  static List<Map<String,Object?>> diagnostics(String raw) {
    final rows=<Map<String,Object?>>[];
    const states={'missing','empty','present'};
    try {
      final data=jsonDecode(raw);
      if(data is List) {
        for(final item in data.reversed.take(32).whereType<Map>()) {
          if(item['at'] is! int || !_events.contains(item['event']) || item['stale'] is! bool ||
              !const {'author','mention'}.contains(item['source']) ||
              !states.contains(item['username']) || !states.contains(item['member_nickname']) ||
              !const {'none','username','card','both'}.contains(item['used'])) {
            continue;
          }
          rows.add({for(final k in ['at','event','source','username','member_nickname','stale','used'])k:item[k],
            if(item['same'] is bool)'same':item['same']});
        }
      }
    } on FormatException { /* Missing or damaged local diagnostics. */ }
    return rows.reversed.toList();
  }
}
