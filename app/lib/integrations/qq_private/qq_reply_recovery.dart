import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import '../../core/database/brain_work_fence.dart';
import 'qq_archive_reader.dart';
import 'qq_reply_tasks.dart';
import 'qq_store.dart';

/// Only unsent work can be retried without a fresh platform message.
/// Retain the original message's four-minute response deadline and identity.
class QqReplyRecovery {
  QqReplyRecovery(this.store);
  final QqStore store;
  static const windowMs = 240000;
  static const key = 'automatic_retry_v1';
  static Map<String,dynamic> decode(Object? raw) {
    try { return Map<String,dynamic>.from(jsonDecode(raw as String) as Map); }
    catch (_) { return {}; }
  }
  static bool unsent(Map<String,Object?> row) {
    if (!const {'failed','interrupted','checking','generating','generated'}.contains(row['stage'])) return false;
    final raw=row['draft'];
    if(raw is String && raw.isNotEmpty) {try {if(jsonDecode(raw) is! Map)return false;}catch(_){return false;}}
    final draft=decode(raw);
    for(final name in ['delivery','inherited_delivery']) {
      final delivery=draft[name];
      if(delivery == null)continue;
      if(delivery is! Map || delivery['unknown']==true)return false;
      final parts=delivery['confirmed'], count=delivery['failure_confirmed_count'];
      if(parts!=null && (parts is! List || parts.isNotEmpty) ||
          count!=null && (count is! int || count!=0))return false;
    }
    return true;
  }
  Future<bool> markFailedAndDefer(QqBatch b,int now) => store.write(b.fence,(sql) async {
    await store.markInTransaction(sql,b,'failed');
    return _schedule(sql,b,now);
  });
  // The inbox cursor has already passed this batch. A newly verified quote
  // has no separate attention event like a late @. Reuse the normal fenced
  // retry queue once, retaining the original deadline and no old addressee.
  Future<bool> recheckQuote(QqBatch b, int now) => store.write(b.fence, (sql) async {
    if (!b.group || !b.rows.any((r) => r['sender'] != b.rows.last['sender'])) return false;
    final row = (await sql.query('qq_reply_tasks', where:'id=? AND conversation_id=? AND valid=1',
        whereArgs:[b.id,b.cid])).firstOrNull;
    if (row == null || !const {'generating','generated'}.contains(row['stage']) ||
        !unsent(row) || now - (row['source_at'] as int) >= windowMs) return false;
    final draft = decode(row['draft']);
    if (draft.containsKey(key) || draft.containsKey(QqReplyTasks.triggersKey) ||
        draft.containsKey('inherited_delivery') || draft[QqReplyTasks.illustrationStartedKey] == true ||
        !await _eligible(sql,row,null)) return false;
    await store.markInTransaction(sql,b,'interrupted',text:'',sticker:'');
    await sql.update('qq_reply_tasks', {
      'addressed':0, 'draft':jsonEncode({key:{'attempts':0,'next_at':now}}),
    }, where:'id=?', whereArgs:[b.id]);
    return true;
  });
  Future<bool> defer(QqBatch b,int now) => store.write(b.fence,(sql) => _schedule(sql,b,now));
  Future<bool> _schedule(Transaction sql,QqBatch b,int now) async {
    final rows=await sql.query('qq_reply_tasks',where:'id=? AND valid=1',whereArgs:[b.id],limit:1);
    if(rows.isEmpty || !unsent(rows.single))return false;
    final row=rows.single,draft=decode(row['draft']);
    final attempts=(draft[key] is Map ? (draft[key] as Map)['attempts'] as num? : null)?.toInt() ?? 0;
    final delay=attempts==0?15000:attempts==1?30000:60000;
    if(now+delay >= (row['source_at'] as int)+windowMs)return false;
    draft[key]={'attempts':attempts,'next_at':now+delay};
    await sql.update('qq_reply_tasks',{'draft':jsonEncode(draft)},where:'id=?',whereArgs:[b.id]);
    return true;
  }

  // A late trusted mention creates another task, but does not create a
  // second passive reply slot. Keep both journals for follow-up questions.
  static Future<bool> _eligible(DatabaseExecutor sql,Map<String,Object?> row,String? policy) async {
    if (policy != null && row['policy'] != policy) return false;
    final cid = row['conversation_id'], through = row['through_seq'];
    final later = await sql.query('qq_archive',columns:['seq'],
      where:"conversation_id=? AND role='user' AND seq>?",whereArgs:[cid,through],limit:1);
    if (later.isNotEmpty) return false;
    if (await QqReplyTasks.superseded(sql,row)) return false;
    final stamps=(jsonDecode(row['source_stamp'] as String) as List).map((x)=>Map<String,Object?>.from(x as Map)).toList();
    return QqArchiveReader(sql).matches(stamps);
  }

  /// Reconcile only conversations that have no live owner in this engine.
  /// A send interrupted by backup/process death remains unknown, never queued.
  Future<Set<String>> due(BrainWorkFence fence,int now,Set<String> active,{String? policy}) => store.write(fence,(sql) async {
    final result=<String>{};
    final rows=await sql.query('qq_reply_tasks',where:"valid=1 AND source_at>? AND stage IN ('failed','interrupted','checking','generating','generated','sending','sent_archive_pending')",
      whereArgs:[now-windowMs],orderBy:'source_at DESC',limit:200);
    for(final row in rows) {
      final cid=row['conversation_id'] as String;
      if(active.contains(cid) || !QqStore.acceptsIngress(row['identity'] as String,fence))continue;
      final stage=row['stage'] as String;
      if(stage=='sending' || stage=='sent_archive_pending') {
        final state=stage=='sending'?'send_uncertain':'sent_archive_failed';
        await sql.update('qq_reply_tasks',{'stage':state,'updated_at':now},where:'id=?',whereArgs:[row['id']]);
        await sql.update('qq_deliveries',{'state':state,'updated_at':now},where:'id=?',whereArgs:[row['id']]);
        continue;
      }
      if(!unsent(row))continue;
      final draft=decode(row['draft']);
      if(stage!='failed' && draft[key] is! Map) {
        draft[key]={'attempts':0,'next_at':now};
        await sql.update('qq_reply_tasks',{'stage':'interrupted','draft':jsonEncode(draft),'updated_at':now},where:'id=?',whereArgs:[row['id']]);
      }
      final next = draft[key] is Map ? (draft[key] as Map)['next_at'] : null;
      if (next is! int || next<0 || next>now || stage=='failed' && next==0) continue;
      if (!await _eligible(sql,row,policy)) {
        // Disable the timer only. The original receipt remains queryable by
        // QqReplyTasks.pending on a fresh message from this conversation.
        draft[key]={...draft[key] as Map,'next_at':-1};
        await sql.update('qq_reply_tasks',{'draft':jsonEncode(draft)},where:'id=?',whereArgs:[row['id']]);
        continue;
      }
      result.add(cid);
    }
    return result;
  });

  Future<QqBatch?> claim(BrainWorkFence fence,String cid,int now,String policy) => store.write(fence,(sql) async {
    final rows=await sql.query('qq_reply_tasks',where:"conversation_id=? AND valid=1 AND stage IN ('failed','interrupted') AND source_at>?",
      whereArgs:[cid,now-windowMs],orderBy:'source_at DESC',limit:8);
    for(final row in rows) {
      if(row['policy']!=policy || !QqStore.acceptsIngress(row['identity'] as String,fence) || !unsent(row))continue;
      final draft=decode(row['draft']),retry=draft[key];
      if(retry is! Map)continue;
      final nextAt=retry['next_at'];
      if(nextAt is! int || nextAt<0 || nextAt>now || row['stage']=='failed' && nextAt==0)continue;
      if(!await _eligible(sql,row,policy))continue;
      final ids=(jsonDecode(row['sources'] as String) as List).cast<int>();
      if(ids.isEmpty || ids.length>80)continue;
      final original=await sql.query('qq_archive',where:"conversation_id=? AND role='user' AND seq IN (${List.filled(ids.length,'?').join(',')})",whereArgs:[cid,...ids],orderBy:'seq');
      if(original.length!=ids.length || now-QqBatch.eventTime(original.last)>=windowMs)continue;
      final conversation=(await sql.query('qq_conversations',where:'id=?',whereArgs:[cid],limit:1)).single;
      // Recheck context on recovery. Only paid illustration work can resume from its saved original.
      final target = draft[QqReplyTasks.targetKey];
      // Older sources still invalidate the task, but they are not new triggers.
      // In particular, never target an @ inherited from an earlier request.
      final triggers = draft[QqReplyTasks.triggersKey];
      final active = triggers is List ? original.where((r)=>triggers.contains(r['seq'])).toList() : original;
      if (active.isEmpty || triggers != null && (triggers is! List || active.length != triggers.length) ||
          target != null && (target is! int || !active.any((r)=>r['seq']==target))) continue;
      final next={if (target is int) QqReplyTasks.targetKey:target,
        if (triggers is List) QqReplyTasks.triggersKey:triggers,
        key:{'attempts':((retry['attempts'] as num?)?.toInt() ?? 0)+1,'next_at':0},
        if(draft[QqReplyTasks.illustrationStartedKey]==true) ...{
          QqReplyTasks.illustrationStartedKey:true,
          for (final field in ['raw','illustration_blob_id','illustration_description','illustration_reply_to'])
            if (draft[field] is String) field:draft[field],
        }};
      await sql.update('qq_reply_tasks',{'stage':'checking','draft':jsonEncode(next),'updated_at':now},where:'id=?',whereArgs:[row['id']]);
      await sql.update('qq_deliveries',{'state':'checking','updated_at':now},where:'id=?',whereArgs:[row['id']]);
      return QqBatch(row['id'] as String,conversation,active,fence,recoveryTarget:target as int?,
          inheritedStamp:[for(final r in original) if (triggers is List && !triggers.contains(r['seq']))
            {'table':'qq_archive','id':r['id'],'version':r['version']}]);
    }
    return null;
  });
}
