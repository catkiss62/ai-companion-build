import '../../core/database/qq_singing_cleanup.dart';
import '../../core/database/qq_archive_schema.dart';
import '../../core/ai/qq_vision_observation.dart';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';
import '../../core/database/app_database.dart';
import '../../core/database/brain_work_fence.dart';
import '../../core/database/automatic_memory_permit.dart';
import '../../core/qq/qq_message_material.dart';
import 'qq_archive_reader.dart';
import 'qq_work_queue.dart';
import 'qq_failure.dart';
import 'qq_failure_history.dart';
import 'qq_voice_usage.dart';
import 'qq_illustration_audit.dart';
import 'qq_reply_tasks.dart';
import 'qq_singing_intent.dart';

class QqBatch {
  QqBatch(this.id,this.conversation,this.rows,this.fence,{this.recoveryTarget,this.inheritedStamp=const []});
  final int? recoveryTarget;
  final List<Map<String,Object?>> inheritedStamp;
  final String id;
  final Map<String,Object?> conversation;
  final List<Map<String,Object?>> rows;
  final BrainWorkFence fence;
  String get cid=>conversation['id'] as String;
  String get target=>conversation['target'] as String;
  bool get group=>conversation['kind']=='group';
  static int eventTime(Map<String,Object?> row) {
    final received = row['received_at'] as int;
    final observed = row['observed_at'] as int?;
    return observed != null && observed > 0 && observed < received ? observed : received;
  }
  int get through=>rows.last['seq'] as int;
}

/// The host owns all writes. Protocol code never receives this database handle.
/// No main-message rows, memory-extractor, Desire or learning calls occur here.
class QqStore {
  QqStore(this.db);
  final AppDatabase db;
  final _platformReceipts=<String,({String id,String index})>{};
  ({String id,String index})? receipt(QqBatch b,int part)=>_platformReceipts['${b.id}:$part'];
  void received(QqBatch b,int part,{required String platformId,String platformIndex=''}) {
    _platformReceipts['${b.id}:$part']=(id:platformId,index:platformIndex);
    if(_platformReceipts.length>64)_platformReceipts.remove(_platformReceipts.keys.first);
  }

  Future<void> recordFailure(BrainWorkFence fence,String phase,Object error,{int attempt=1,int elapsedMs=0,String operation='',String conversation=''}) async {
    try {await write(fence,(txn) async {
      final raw=await BrainWorkFence.value(txn,QqFailure.historyKey);
      final at=DateTime.now().millisecondsSinceEpoch;
      final value=QqFailureHistory.record(raw,operation:operation.isEmpty?hash([at,phase]):operation,
        at:at,phase:error is QqSketchFailure?error.stage:phase,code:QqFailure.code(error),
        attempt:error is QqSketchFailure?error.attempt:attempt,
        elapsedMs:error is QqSketchFailure?error.elapsedMs:elapsedMs,conversation:conversation,
        details:error is QqSketchFailure?error.details:const {});
      await txn.rawInsert('INSERT OR REPLACE INTO settings(key,value) VALUES(?,?)',[QqFailure.historyKey,value]);
    });} catch(_) { /* Diagnostics cannot replace the original failure. */ }
  }
  static Future<bool> _responded(DatabaseExecutor sql,String cid,int seq) async {
    final rows=await sql.rawQuery("SELECT stage,valid,sources,CASE WHEN stage='sent' THEN draft END AS draft "
      'FROM qq_reply_tasks WHERE conversation_id=? AND through_seq>=? '
      'AND EXISTS(SELECT 1 FROM json_each(qq_reply_tasks.sources) WHERE value=?)',[cid,seq,seq]);
    for (final row in rows) {
      if (QqReplyTasks.deliveredStages.contains(row['stage']) &&
          !await QqReplyTasks.sentToOther(sql,row,cid,seq)) return true;
    }
    if(rows.isNotEmpty)return false;
    // Pre-upgrade sent rows have no task record. Keep their existing receipts.
    final legacy=await sql.query('qq_deliveries',columns:['state'],where:'conversation_id=? AND through_seq>=?',
      whereArgs:[cid,seq],orderBy:'through_seq',limit:1);
    return legacy.isNotEmpty && QqReplyTasks.deliveredStages.contains(legacy.single['state']);
  }
  Future<bool> mentioned(QqBatch b) async =>
      (await directMentionSeqs(b, consume: true)).isNotEmpty;
  static const groupWakeCooldown = Duration(minutes: 30);
  static String groupWakeKey(String cid) => 'qq_group_wake_at_v1:$cid';

  // Read the actual senders' rows and consume their late upgrades atomically.
  Future<Set<int>> directMentionSeqs(QqBatch b, {bool consume = false, int? expectedTarget}) => write(b.fence, (sql) async {
    final ids = b.rows.map((r) => r['seq']).toList();
    final slots = List.filled(ids.length, '?').join(',');
    final rows = await sql.query('qq_archive', columns: ['seq'],
      where: "conversation_id=? AND seq IN ($slots) AND role='user' AND mentioned=1",
      whereArgs: [b.cid, ...ids],orderBy:'seq DESC');
    if (consume && rows.isNotEmpty && (expectedTarget == null || rows.first['seq'] == expectedTarget)) {
      await sql.update('qq_attention_events', {'consumed':1},
          where:'conversation_id=? AND consumed=0 AND archive_seq IN ($slots)', whereArgs:[b.cid,...ids]);
    }
    return rows.map((row) => row['seq'] as int).toSet();
  });

  Future<bool> reserveGroupWake(QqBatch b, int seq, int now) => write(b.fence, (sql) async {
    final key = groupWakeKey(b.cid);
    final previous = int.tryParse(await BrainWorkFence.value(sql, key));
    if (previous != null && now - previous < groupWakeCooldown.inMilliseconds) return false;
    final rows = await sql.query('qq_archive', columns: ['seq'],
      where: "conversation_id=? AND seq=? AND role='user' AND mentioned=1", whereArgs: [b.cid, seq]);
    if (rows.isEmpty) return false;
    // Reserve through the existing, fenced reply task. Failed / cancelled /
    // restored tasks leave these stages automatically. No new portable lease.
    final active = await sql.query('qq_reply_tasks', columns:['id','draft'],
      where:"conversation_id=? AND valid=1 AND stage IN ('checking','generating','generated','sending') AND source_at>?",
      whereArgs:[b.cid, now - const Duration(minutes:4).inMilliseconds]);
    Map<String, dynamic>? mine;
    for (final task in active) {
      final raw = task['draft'] as String;
      final draft = raw.isEmpty ? <String,dynamic>{} : jsonDecode(raw) as Map<String,dynamic>;
      if (draft['night_wake'] == true) return false;
      if (task['id'] == b.id) mine = draft;
    }
    if (mine == null) return false;
    await sql.update('qq_reply_tasks', {'draft':jsonEncode({...mine,'night_wake':true})},
      where:'id=?',whereArgs:[b.id]);
    return true;
  });

  /// The first positive platform receipt starts the cooldown. A later local
  /// archive failure must not make a confirmed reply eligible for resending.
  Future<void> confirmGroupWake(QqBatch b, int at) => write(b.fence, (sql) async {
    await markInTransaction(sql, b, 'sent_archive_pending');
    await sql.rawInsert('INSERT OR REPLACE INTO settings(key,value) VALUES(?,?)',
        [groupWakeKey(b.cid), '$at']);
  });

  static String hash(Object? o)=>sha256.convert(utf8.encode(jsonEncode(o))).toString();
  static String conversationId(String scope,String kind,String target)=>hash([scope,kind,target]);
  static const identityKeys=['state_lineage_id','state_generation','runtime_state_epoch_v1',
    'conversation_context_reset_at','conversation_context_reset_count','qq_context_policy_version_v1'];
  /// Ingress ownership is stable across ordinary note edits. Output work still
  /// captures the conversation epoch and is invalidated by derived-data edits.
  static String ingressIdentity(BrainWorkFence fence)=>jsonEncode({for(final key in identityKeys)key:fence.identity[key]??''});
  static bool acceptsIngress(String raw,BrainWorkFence fence) {
    try {final value=jsonDecode(raw);return value is Map && identityKeys.every((key)=>(value[key]??'')==(fence.identity[key]??''));}
    catch(_){return false;}
  }
  Future<BrainWorkFence> capture({String? conversationId}) async =>(await db.database).transaction((txn) async=>BrainWorkFence(identity:{
    for(final key in [...identityKeys,if(conversationId!=null)'qq_archive_epoch_v1:$conversationId'])key:await BrainWorkFence.value(txn,key)}));
  Future<bool> current(BrainWorkFence fence) async=>fence.matches(await db.database);
  Future<T> write<T>(BrainWorkFence fence,Future<T> Function(Transaction) body) async=>
    (await db.database).transaction((txn) async {if(!await fence.matches(txn)) throw const BrainWorkInvalidated(); return body(txn);});
  Future<void> discover(BrainWorkFence fence,String scope,String kind,String target) =>write(fence,(txn) async {
    await txn.insert('qq_conversations',{'id':conversationId(scope,kind,target),'scope':scope,'kind':kind,'target':target},conflictAlgorithm:ConflictAlgorithm.ignore);
  });
  static Future<void> initializeGroupLearning(DatabaseExecutor txn, String cid) async {
    final key = 'qq_style_enabled_v1:$cid';
    if ((await BrainWorkFence.value(txn,key)).isNotEmpty) return;
    final through = Sqflite.firstIntValue(await txn.rawQuery(
      'SELECT MAX(seq) FROM qq_archive WHERE conversation_id=?',[cid])) ?? 0;
    await txn.rawInsert('INSERT OR REPLACE INTO settings(key,value) VALUES(?,?)',['qq_style_cursor_v1:$cid','$through']);
    await txn.rawInsert('INSERT OR REPLACE INTO settings(key,value) VALUES(?,?)',[key,'1']);
  }

  Future<int?> append({required BrainWorkFence fence,required String scope,required String kind,
    required String target,required String platformId,required String sender,required String text,
    required int observedAt,required int receivedAt,bool owner=false,bool mentioned=false,String replyTo='',int images=0,
    String role='user',String policy='',String contextMeta=''})=>write(fence,(txn) async {
      QqMessageMaterial.decode(contextMeta);
      final cid=conversationId(scope,kind,target); final id=hash([scope,kind,target,platformId]);
      final existing=await txn.query('qq_archive',columns:['seq','mentioned'],where:'id = ?',whereArgs:[id],limit:1);
      if(existing.isNotEmpty) {
        if(mentioned && existing.single['mentioned']==0) {
          await txn.update('qq_archive',{'mentioned':1},where:'id=?',whereArgs:[id]);
          final oldSeq=existing.single['seq'] as int;
          final checked=(await txn.query('qq_conversations',columns:['checked_seq'],where:'id=?',whereArgs:[cid],limit:1)).single['checked_seq'] as int;
          if(oldSeq>checked)return oldSeq;
          final answered=await _responded(txn,cid,oldSeq);
          await txn.insert('qq_attention_events',{'id':id,'conversation_id':cid,'archive_seq':oldSeq,
            'consumed':answered?1:0,'created_at':receivedAt},conflictAlgorithm:ConflictAlgorithm.ignore);
          if(!answered)return oldSeq;
        }
        return null;
      }
      if(role=='user') {
        await txn.delete('qq_ingress',where:'expires_at<?',whereArgs:[receivedAt]);
        if((await txn.query('qq_ingress',columns:['id'],where:'id=?',whereArgs:[id],limit:1)).isNotEmpty)return null;
        await txn.insert('qq_ingress',{'id':id,'expires_at':receivedAt+const Duration(days:1).inMilliseconds});
      }
      if((Sqflite.firstIntValue(await txn.rawQuery('SELECT COUNT(*) FROM qq_archive'))??0)>=QqArchiveSchema.ingressArchiveThreshold) throw StateError('archive_full');
      await txn.insert('qq_conversations',{'id':cid,'scope':scope,'kind':kind,'target':target},conflictAlgorithm:ConflictAlgorithm.ignore);
      await txn.rawInsert('INSERT OR IGNORE INTO settings(key,value) VALUES(?,?)',['qq_style_cursor_v1:$cid','0']);
      if(kind=='group') await initializeGroupLearning(txn,cid);
      final seq=await txn.insert('qq_archive',{'id':id,'conversation_id':cid,'platform_id':platformId,'sender':sender,
        'owner':owner?1:0,'role':role,'content':QqArchiveReader.bound(text,16000),'context_meta':contextMeta,'observed_at':observedAt,'received_at':receivedAt,
        'mentioned':mentioned?1:0,'reply_to':replyTo,'accepted_identity':ingressIdentity(fence),'accepted_policy':policy});
      for(var i=0;i<images.clamp(0,QqArchiveSchema.imagesPerMessage);i++) { await txn.insert('qq_images',{'id':'$id:$i','archive_seq':seq,'ordinal':i}); }
      return seq;
    });
  // Merge the two indexed sequences before reading message bodies. Late mention
  // upgrades can point behind the cursor or overlap the ordinary unread range.
  static const _pendingRowsSql = """
    SELECT a.* FROM qq_archive a WHERE a.seq IN (
      SELECT n.seq AS seq FROM qq_archive n
        WHERE n.conversation_id=?1 AND n.role='user'
          AND n.seq>(SELECT checked_seq FROM qq_conversations WHERE id=?1) AND n.seq<=?2
      UNION
      SELECT e.archive_seq AS seq FROM qq_attention_events e
        CROSS JOIN qq_archive m ON m.seq=e.archive_seq
        WHERE e.conversation_id=?1 AND e.consumed=0 AND e.archive_seq<=?2
          AND m.conversation_id=?1 AND m.role='user'
      ORDER BY seq LIMIT 40
    ) ORDER BY a.seq
  """;
  Future<List<Map<String,Object?>>> pending(String cid) async =>
      (await db.database).rawQuery(_pendingRowsSql, [cid, 0x7fffffffffffffff]);

  // Preselect only. Keep the same scope and 200-conversation window as
  // conversations(), including late @ events behind the checked cursor.
  // Scheduling and claiming still read the current policy and exact rows.
  Future<List<String>> pendingConversationIds(String scope) async {
    final rows = await (await db.database).rawQuery("""
      SELECT c.id FROM (
        SELECT id, checked_seq, rowid AS recency FROM qq_conversations
        WHERE scope=? ORDER BY rowid DESC LIMIT 200
      ) AS c
      WHERE EXISTS (
        SELECT 1 FROM qq_archive n
        WHERE n.conversation_id=c.id AND n.seq>c.checked_seq AND n.role='user'
      ) OR EXISTS (
        SELECT 1 FROM qq_attention_events e
        CROSS JOIN qq_archive m ON m.seq=e.archive_seq
        WHERE e.conversation_id=c.id AND e.consumed=0
          AND m.conversation_id=c.id AND m.role='user'
      ) ORDER BY c.recency DESC
    """, [scope]);
    return [for (final row in rows) row['id'] as String];
  }
  Future<List<Map<String,Object?>>> conversations(String scope) async=>(await db.database).query('qq_conversations',where:'scope = ?',whereArgs:[scope],orderBy:'rowid DESC',limit:200);
  Future<List<Map<String,Object?>>> images(int seq) async=>(await db.database).query('qq_images',where:'archive_seq = ?',whereArgs:[seq],orderBy:'ordinal');
  Future<QqBatch?> claim(BrainWorkFence fence,String cid,int through,int now,{String policy='',String authorityKey='',String authority=''})=>write(fence,(txn) async {
    if(authorityKey.isNotEmpty) {final stored=await BrainWorkFence.value(txn,authorityKey);if(stored.isNotEmpty && stored!=authority)return null;}
    final c=(await txn.query('qq_conversations',where:'id = ?',whereArgs:[cid],limit:1)).single;
    final checked=c['checked_seq'] as int;
    var rows=await txn.rawQuery(_pendingRowsSql,[cid,through]);
    if (c['kind'] == 'group') {
      final length = QqSingingIntent.groupBatchLength(rows);
      if (length < rows.length) {
        rows = rows.take(length).toList();
        through = rows.last['seq'] as int;
      }
    }
    // A late @ may arrive between pending() and claim(). Keep an unread row
    // displaced by the batch limit eligible for the next poll.
    if (rows.length == 40) through = rows.last['seq'] as int;
    final admitted=<Map<String,Object?>>[];
    for(final r in rows) {
      await txn.update('qq_attention_events',{'consumed':1},where:'conversation_id=? AND consumed=0 AND archive_seq=?',whereArgs:[cid,r['seq']]);
      final window=c['kind']=='group' && QqSingingIntent.fromRow(r)!=null ? QqSingingIntent.replyWindowMs : 240000;
      if(now-QqBatch.eventTime(r)<window && acceptsIngress(r['accepted_identity'] as String,fence) && r['accepted_policy']==policy &&
        ((r['seq'] as int)>checked || !await _responded(txn,cid,r['seq'] as int)))admitted.add(r);
    }
    if(admitted.isEmpty) { await txn.update('qq_conversations',{'checked_seq':through>checked?through:checked},where:'id=?',whereArgs:[cid]); return null; }
    final id=hash([cid,through,if(through<=checked)'mention_evidence']);
    await txn.update('qq_conversations',{'checked_seq':through>checked?through:checked},where:'id = ?',whereArgs:[cid]);
    await txn.insert('qq_deliveries',{'id':id,'conversation_id':cid,'through_seq':through,'state':'checking','updated_at':now});
    final batch=QqBatch(id,c,admitted,fence);
    await QqReplyTasks.begin(txn,batch,now,policy);
    return batch;
  });
  Future<void> mark(QqBatch b,String state,{String? text,String? sticker,int? confirmedParts})=>write(b.fence,(txn) =>
      markInTransaction(txn,b,state,text:text,sticker:sticker,confirmedParts:confirmedParts));
  Future<void> markInTransaction(Transaction txn,QqBatch b,String state,{String? text,String? sticker,int? confirmedParts}) async {
    String? journal = state == 'sent' ? '' : null;
    final mixedSent = state == 'sent' && b.group && b.rows.any((r) => r['sender'] != b.rows.last['sender']);
    if(mixedSent || state != 'sent' && confirmedParts!=null) {
      try {
        final rows=await txn.query('qq_reply_tasks',columns:['draft'],where:'id=?',whereArgs:[b.id],limit:1);
        final raw=rows.firstOrNull?['draft'] as String? ?? '';
        final draft=(jsonDecode(raw.isEmpty?'{}':raw) as Map).cast<String,dynamic>();
        if (mixedSent) {
          journal = QqReplyTasks.sentEvidence(b,draft);
        } else {
          final delivery=draft['delivery'] is Map?Map<String,dynamic>.from(draft['delivery'] as Map):<String,dynamic>{};
          draft['delivery']={...delivery,'failure_confirmed_count':confirmedParts};
          final encoded=jsonEncode(draft);if(encoded.length<=48000)journal=encoded;
        }
      }catch(_){/* Missing facts remain conservative; status still persists. */}
    }
    await txn.update('qq_deliveries',{'state':state,'updated_at':DateTime.now().millisecondsSinceEpoch,
      if(text!=null)'content':text,if(sticker!=null)'sticker_key':sticker},where:'id = ?',whereArgs:[b.id]);
    await txn.update('qq_reply_tasks',{'stage':state,'updated_at':DateTime.now().millisecondsSinceEpoch,
      if(journal!=null)'draft':journal,
      if(const {'watching','context_invalidated','address_rejected'}.contains(state))'draft':''},where:'id=?',whereArgs:[b.id]);
    final raw=await BrainWorkFence.value(txn,QqFailure.historyKey);
    await txn.rawInsert('INSERT OR REPLACE INTO settings(key,value) VALUES(?,?)',[QqFailure.historyKey,QqFailureHistory.finish(raw,b.id,state)]);
  }
  /// The local share id deduplicates archive retries. Only QQ's own receipt
  /// can be used to resolve a quote, and only in the owner's private chat.
  static Future<void> archiveOwnerShare(Transaction txn,{required String scope,required String owner,
      required String shareId,required String text,required int at,required String platformId,required String platformIndex}) async {
    final cid=conversationId(scope,'private',owner);
    await txn.rawInsert('INSERT OR IGNORE INTO qq_conversations(id,scope,kind,target) VALUES(?,?,?,?)',[cid,scope,'private',owner]);
    await txn.insert('qq_archive',{'id':'share:$shareId','conversation_id':cid,'platform_id':platformId,
      'context_meta':platformIndex.isEmpty?'':QqMessageMaterial(kind:'message',index:platformIndex).encode(),
      'sender':'assistant','role':'assistant','content':text,'observed_at':at,'received_at':at},conflictAlgorithm:ConflictAlgorithm.ignore);
  }
  Future<void> sentPart(QqBatch b,int part,String text,String sticker,int now,{String sketchSvg='',String voiceLanguage='',String voiceProfile=''})=>write(b.fence,(txn) async {
    if(!await QqArchiveReader(txn).matches([for(final r in b.rows){'table':'qq_archive','id':r['id'],'version':r['version']}])) throw const BrainWorkInvalidated();
    await txn.insert('qq_archive',{'id':'reply:${b.id}:$part','conversation_id':b.cid,'platform_id':_platformReceipts['${b.id}:$part']?.id??'',
      'context_meta':(_platformReceipts['${b.id}:$part']?.index??'').isEmpty?'':QqMessageMaterial(kind:'message',index:_platformReceipts['${b.id}:$part']!.index).encode(),
      'sender':'assistant','role':'assistant','content':text,'observed_at':now,'received_at':now},conflictAlgorithm:ConflictAlgorithm.ignore);
    if(sticker.isNotEmpty) {
      final row=(await txn.query('qq_archive',columns:['seq'],where:'id = ?',whereArgs:['reply:${b.id}:$part'],limit:1)).single;
      await txn.insert('qq_images',{'id':'reply:${b.id}:$part:image','archive_seq':row['seq'],'ordinal':0,'state':'viewed',
        'description':sticker,'fingerprint':''},conflictAlgorithm:ConflictAlgorithm.ignore);
    }
    if(sketchSvg.isNotEmpty) {
      final row=(await txn.query('qq_archive',columns:['seq'],where:'id=?',whereArgs:['reply:${b.id}:$part'],limit:1)).single;
      await txn.insert('qq_sketches',{'id':'sketch:${b.id}:$part','archive_seq':row['seq'],'svg':sketchSvg,'description':sticker,'created_at':now},conflictAlgorithm:ConflictAlgorithm.ignore);
    }
    if(voiceLanguage.isNotEmpty) {
      if(!const {'zh','ja','en'}.contains(voiceLanguage) || text.trim().isEmpty || sticker.isNotEmpty || sketchSvg.isNotEmpty)throw const FormatException('voice_archive');
      final row=(await txn.query('qq_archive',columns:['seq'],where:'id=?',whereArgs:['reply:${b.id}:$part'],limit:1)).single;
      await txn.insert('qq_voices',{'id':'voice:${b.id}:$part','archive_seq':row['seq'],'language':voiceLanguage,'created_at':now},conflictAlgorithm:ConflictAlgorithm.ignore);
      if(QqVoiceUsage.voices.contains(voiceProfile)) {
        final raw=await BrainWorkFence.value(txn,QqVoiceUsage.key);
        await txn.rawInsert('INSERT OR REPLACE INTO settings(key,value) VALUES(?,?)',[QqVoiceUsage.key,
          QqVoiceUsage.record(raw,seq:row['seq'] as int,at:now,voice:voiceProfile,language:voiceLanguage)]);
      }
    }
    await txn.update('qq_conversations',{'last_reply_at':now},where:'id = ?',whereArgs:[b.cid]);
  });
  Future<void> illustrationAudit(QqBatch batch,String stage,int at,Map<String,bool> values) async {
    try {
      await write(batch.fence,(txn) async {
        final raw=await BrainWorkFence.value(txn,QqIllustrationAudit.key)??'[]';
        await txn.rawInsert('INSERT OR REPLACE INTO settings(key,value) VALUES(?,?)',
          [QqIllustrationAudit.key,QqIllustrationAudit.record(raw,batch.id,stage,at,values)]);
      });
    } catch (_) { /* Optional telemetry must never change sending behavior. */ }
  }
  Future<void> observation(BrainWorkFence fence,String id,String state,String text,String fingerprint)=>write(fence,(txn) async {
    await txn.rawUpdate('UPDATE qq_images SET state=?,description=?,fingerprint=?,version=version+1 WHERE id=?',[state,(QqVisionObservationData.decode(text)!=null && text.length<=QqVisionObservationData.maxStored ? text : QqArchiveReader.bound(text,2200)),fingerprint,id]);
  });
  Future<String?> cachedImage(String cid,String fingerprint) async {
    final rows=await (await db.database).rawQuery('SELECT i.description FROM qq_images i JOIN qq_archive a ON a.seq=i.archive_seq '
      "WHERE a.conversation_id=? AND i.fingerprint=? AND i.state='viewed' ORDER BY a.seq DESC LIMIT 1",[cid,fingerprint]);
    return rows.isEmpty?null:rows.single['description'] as String;
  }
  Future<int> groupRepliesSince(int since) async=>Sqflite.firstIntValue(await (await db.database).rawQuery(
    "SELECT COUNT(*) FROM qq_deliveries d JOIN qq_conversations c ON c.id=d.conversation_id WHERE c.kind='group' AND d.state IN ('sent','sending','send_uncertain','sent_archive_pending','sent_archive_failed','partially_sent') AND d.updated_at>?",[since]))??0;
  Future<void> recover(BrainWorkFence fence)=>write(fence,(txn) async {
    await QqReplyTasks.prune(txn,DateTime.now().millisecondsSinceEpoch);
    await txn.execute("UPDATE qq_deliveries SET state=CASE WHEN state='sending' THEN 'send_uncertain' ELSE 'interrupted' END WHERE state IN ('checking','generating','generated','sending')");
    await txn.execute("UPDATE qq_deliveries SET state='sent_archive_failed' WHERE state='sent_archive_pending'");
    await txn.execute("UPDATE qq_reply_tasks SET stage=CASE WHEN stage='sending' THEN 'send_uncertain' WHEN stage='sent_archive_pending' THEN 'sent_archive_failed' ELSE 'interrupted' END WHERE stage IN ('checking','generating','generated','sending','sent_archive_pending')");
    // The App may still be writing its message while the QQ service restarts.
    await txn.execute("""
      UPDATE qq_shares SET state = CASE state
        WHEN 'claimed' THEN 'interrupted'
        WHEN 'sending' THEN 'send_uncertain'
        WHEN 'sent_archive_pending' THEN 'sent_archive_failed'
      END
      WHERE destination = 'qq' AND state IN ('claimed','sending','sent_archive_pending')
    """);
    final now=DateTime.now().millisecondsSinceEpoch;
    await txn.rawUpdate("UPDATE qq_work_items SET state=CASE WHEN attempts>=3 THEN 'failed' ELSE 'pending' END,run_token='',next_at=MAX(next_at,?+120000),updated_at=? WHERE state='running'",[now,now]);
  });
  Future<void> forget(BrainWorkFence fence,String cid)=>write(fence,(txn) async {
    await forgetQqSongRequests(txn,cid);
    await txn.rawDelete('DELETE FROM qq_shares WHERE note_id IN (SELECT id FROM qq_notes WHERE conversation_id=?)',[cid]);
    await txn.delete('qq_notes',where:'conversation_id=?',whereArgs:[cid]);
    await txn.delete('qq_reply_tasks',where:'conversation_id=?',whereArgs:[cid]);
    await txn.delete('qq_attention_events',where:'conversation_id=?',whereArgs:[cid]);
    await txn.delete('qq_deliveries',where:'conversation_id=?',whereArgs:[cid]);
    await txn.rawDelete('DELETE FROM qq_images WHERE archive_seq IN (SELECT seq FROM qq_archive WHERE conversation_id=?)',[cid]);
    await txn.delete('qq_work_items',where:'conversation_id=?',whereArgs:[cid]);
    await txn.delete('qq_styles',where:'conversation_id=?',whereArgs:[cid]);
    await txn.rawDelete('DELETE FROM qq_sketches WHERE archive_seq IN (SELECT seq FROM qq_archive WHERE conversation_id=?)',[cid]);
    await txn.rawDelete('DELETE FROM qq_voices WHERE archive_seq IN (SELECT seq FROM qq_archive WHERE conversation_id=?)',[cid]);
    await txn.delete('qq_archive',where:'conversation_id=?',whereArgs:[cid]);
    await txn.rawUpdate('UPDATE qq_conversations SET checked_seq=0,summary_seq=0,summary_checked_seq=0,version=version+1 WHERE id=?',[cid]);
    final epoch='qq_archive_epoch_v1:$cid';
    await txn.rawInsert('INSERT OR REPLACE INTO settings(key,value) VALUES(?,?)',[epoch,'${(int.tryParse(await BrainWorkFence.value(txn,epoch))??0)+1}']);
  });
  Future<({List<Map<String,Object?>> rows,AutomaticMemoryPermit permit,String input,List<Map<String,Object?>> stamp,String repairId,int repairRevision,int conversationVersion,String workId,String runToken})?> claimSummary(BrainWorkFence fence,String cid,{required bool idle,int? at})=>write(fence,(txn) async {
    final now=at??DateTime.now().millisecondsSinceEpoch;
    final active=await AutomaticMemoryPermit.capture(txn,'auto_memory');
    if(!active.enabled) return null;
    final c=(await txn.query('qq_conversations',where:'id=?',whereArgs:[cid],limit:1)).single;
    final reset=int.tryParse(await BrainWorkFence.value(txn,'conversation_context_reset_at'))??0;
    var job=await QqWorkQueue.due(txn,cid,'summary',now);
    Map<String,Object?>? repair;
    List<Map<String,Object?>> rows;
    AutomaticMemoryPermit permit=active;
    if(job!=null) {
      final meta=jsonDecode(job['permit'] as String) as Map;
      final saved=AutomaticMemoryPermit.decode(meta['memory']);
      if(saved==null || !await saved.matches(txn) || !acceptsIngress(job['identity'] as String,fence)) {
        await QqWorkQueue.cancel(txn,job['id'] as String,now);return null;
      }
      permit=saved;
      final repairId=meta['repairId'] as String? ?? '';
      if(repairId.isNotEmpty) {
        repair=(await txn.query('qq_notes',where:'id=? AND conversation_id=? AND valid=0 AND revision=?',whereArgs:[repairId,cid,meta['repairRevision']],limit:1)).firstOrNull;
        if(repair==null) {await QqWorkQueue.cancel(txn,job['id'] as String,now);return null;}
      }
      final ids=(jsonDecode(job['sources'] as String) as List).cast<int>();
      rows=await txn.query('qq_archive',where:'conversation_id=? AND observed_at>=? AND seq IN (${List.filled(ids.length,'?').join(',')})',whereArgs:[cid,reset,...ids],orderBy:'seq');
      if(rows.length!=ids.length) {await QqWorkQueue.cancel(txn,job['id'] as String,now);return null;}
    } else {
      repair=(await txn.query('qq_notes',where:'conversation_id=? AND valid=0 AND range_start>=?',whereArgs:[cid,reset],orderBy:'created_at,id',limit:1)).firstOrNull;
      final ids=repair==null?<int>[]:(jsonDecode(repair['sources'] as String) as List).cast<int>();
      rows=await txn.query('qq_archive',where:repair==null?'conversation_id=? AND observed_at>=? AND seq>?':'conversation_id=? AND observed_at>=? AND seq IN (${List.filled(ids.length,'?').join(',')})',whereArgs:repair==null?[cid,reset,c['summary_checked_seq']]:[cid,reset,...ids],orderBy:'seq',limit:20);
      if(rows.isEmpty || repair==null && !idle && rows.length<20) return null;
      final first=DateTime.fromMillisecondsSinceEpoch(rows.first['observed_at'] as int);
      rows=rows.takeWhile((r) {final d=DateTime.fromMillisecondsSinceEpoch(r['observed_at'] as int);return d.year==first.year && d.month==first.month;}).toList();
    }
    // Include whole messages. A partial display page is not proof that its
    // hidden tail was summarized; one unusually long source remains intact.
    final stamp=<Map<String,Object?>>[],included=<Map<String,Object?>>[],blocks=<String>[];
    var length=0;
    for(final row in rows) {
      final proof=<Map<String,Object?>>[];
      final block=await QqArchiveReader(txn).render(row,stamp:proof,resetAt:reset);
      if(job==null && included.isNotEmpty && length+block.length>27500) break;
      included.add(row);blocks.add(block);stamp.addAll(proof);length+=block.length;
    }
    if(included.isEmpty)return null;
    final repairId=repair?['id'] as String? ?? '',revision=repair?['revision'] as int? ?? 0;
    final id=job?['id'] as String? ?? await QqWorkQueue.register(txn,kind:'summary',cid:cid,sources:[for(final r in included)r['seq'] as int],identity:ingressIdentity(fence),permit:{'memory':permit.toJson(),'repairId':repairId,'repairRevision':revision},repair:'$repairId:$revision',now:now);
    final token=await QqWorkQueue.begin(txn,id,now);if(token==null)return null;
    if(job==null && repair==null)await txn.update('qq_conversations',{'summary_checked_seq':included.last['seq']},where:'id=?',whereArgs:[cid]);
    return (rows:included,permit:permit,input:blocks.join('\n'),stamp:stamp,repairId:repairId,repairRevision:revision,conversationVersion:c['version'] as int,workId:id,runToken:token);
  });
  Future<bool> saveNote(BrainWorkFence fence,String cid,List<Map<String,Object?>> rows,List<Map<String,Object?>> stamp,
    AutomaticMemoryPermit permit,String content,String share,int now,{String repairId='',int repairRevision=0,int? conversationVersion,String workId='',String runToken=''})=>write(fence,(txn) async {
    if(workId.isNotEmpty && !await QqWorkQueue.current(txn,workId,runToken))return false;
    final reset=int.tryParse(await BrainWorkFence.value(txn,'conversation_context_reset_at'))??0;
    if(!await permit.matches(txn) || !await QqArchiveReader(txn).matches(stamp,resetAt:reset,conversation:cid)) return false;
    final c=(await txn.query('qq_conversations',where:'id=?',whereArgs:[cid],limit:1)).firstOrNull;
    if(c==null || conversationVersion!=null && c['version']!=conversationVersion) return false;
    final through=rows.last['seq'] as int; final id=hash(['note',cid,through]);
    if(repairId.isNotEmpty) {
      final repairs=await txn.query('qq_notes',where:'id=? AND conversation_id=? AND valid=0 AND revision=?',
        whereArgs:[repairId,cid,repairRevision],limit:1);
      if(repairs.isEmpty) return false;
      final covered=rows.map((r)=>r['seq']).toSet();
      final left=(jsonDecode(repairs.single['sources'] as String) as List).cast<int>().where((id)=>!covered.contains(id)).toList();
      if(left.isEmpty) {await txn.delete('qq_notes',where:'id=?',whereArgs:[repairId]);}
      else {
        final range=(await txn.rawQuery('SELECT MIN(observed_at) AS first,MAX(observed_at) AS last FROM qq_archive WHERE conversation_id=? AND seq IN (${List.filled(left.length,'?').join(',')})',[cid,...left])).single;
        await txn.update('qq_notes',{'sources':jsonEncode(left),'range_start':range['first'],'range_end':range['last'],
          'through_seq':left.reduce((a,b)=>a>b?a:b),'revision':repairRevision+1},where:'id=?',whereArgs:[repairId]);
      }
    }
    if(content.trim().isNotEmpty) {
      final times=rows.map((r)=>r['observed_at'] as int).toList()..sort();
      await txn.insert('qq_notes',{'id':id,'conversation_id':cid,'content':QqArchiveReader.bound(content,6000),
        'sources':jsonEncode(rows.map((r)=>r['seq']).toList()),'source_stamp':jsonEncode(stamp),'through_seq':through,'created_at':now,
        'range_start':times.first,'range_end':times.last,'revision':repairId==id?repairRevision+1:1},conflictAlgorithm:ConflictAlgorithm.ignore);
      if(repairId.isEmpty && share.trim().isNotEmpty) await txn.insert('qq_shares',{'id':id,'note_id':id,'state':'pending',
        'content':QqArchiveReader.bound(share,1400),'updated_at':now},conflictAlgorithm:ConflictAlgorithm.ignore);
    }
    if(repairId.isEmpty) await txn.rawUpdate('UPDATE qq_conversations SET summary_seq=MAX(summary_seq,?) WHERE id=?',[through,cid]);
    if(workId.isNotEmpty)await QqWorkQueue.complete(txn,workId,runToken,now);
    return true;
  });
}
