import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import '../../core/qq/qq_message_material.dart';
import 'qq_archive_reader.dart';
import 'qq_store.dart';
import 'qq_drawing_policy.dart';
import 'qq_failure.dart';
import 'qq_failure_history.dart';
import '../../core/database/brain_work_fence.dart';

class QqPendingReply {
  QqPendingReply(this.row, this.stamp, this.requests, this.delivered, {this.triggerSeq});
  final int? triggerSeq;
  final Map<String, Object?> row;
  final List<Map<String, Object?>> stamp;
  final List<String> requests, delivered;
  String get id => row['id'] as String;
  Map<String, dynamic> get delivery {
    try {final d=jsonDecode(row['draft'] as String);return d is Map && d['delivery'] is Map?Map<String,dynamic>.from(d['delivery'] as Map):{};}
    catch (_) {return {};}
  }
  Map<String,dynamic> get inherited {
    try {final d=jsonDecode(row['draft'] as String);return d is Map && d['inherited_delivery'] is Map?Map<String,dynamic>.from(d['inherited_delivery'] as Map):{};}
    catch (_) {return {};}
  }
  List<Map> get confirmations => (delivery['confirmed'] as List? ?? []).whereType<Map>().toList();
  List<Map> get inheritedConfirmations => (inherited['confirmed'] as List? ?? []).whereType<Map>().toList();
  bool get imageMissing => delivery['group_image_required']==true && !confirmations.any((p)=>p['image']==true);
  bool get allConfirmed => delivery['planned'] is int && (delivery['planned'] as int)>0 &&
      confirmations.length==delivery['planned'] && !imageMissing;
  Map<String, dynamic>? get draft {
    if (row['failure_phase'] != 'group_boundary' || delivered.isNotEmpty || row['stage'] == 'send_uncertain' ||
        inherited['unknown']==true || (inherited['confirmed'] as List? ?? []).isNotEmpty) return null;
    try {
      final value = jsonDecode(row['draft'] as String);
      return value is Map ? Map<String, dynamic>.from(value) : null;
    } catch (_) { return null; }
  }
  Map<String, Object?> get hint => {
    'previous_request_unfinished':!allConfirmed,
    'platform_confirmed':confirmations.isNotEmpty || inheritedConfirmations.isNotEmpty || delivered.isNotEmpty || row['stage']=='sent_archive_failed',
    'all_parts_confirmed':allConfirmed,
    if(imageMissing)'image_confirmed':false,
    if(delivery['planned'] is int)'planned_parts':delivery['planned'],
    'confirmed_parts':[...inheritedConfirmations,...confirmations],
    'requests': requests,
    'stage': row['stage'], 'failure_phase': row['failure_phase'],
    'confirmed_delivered':{...(inherited['confirmed'] as List? ?? []).whereType<Map>().map((p)=>p['text']).whereType<String>(),
      ...(confirmations.isEmpty?delivered:confirmations.map((p)=>p['text']).whereType<String>())}.toList(),
    'delivery_unknown': row['stage'] == 'send_uncertain' || inherited['unknown']==true,
    'instruction': '这是宿主提供的QQ投递事实。理解本批外层发言是否接续、追问、已解决、取消或另起话题；不要猜测上次成功，不重发已确认或结果未知的旧段落。',
  };
}

/// An unfinished response is dormant until a new received message or a new
/// trusted mention supplies a trigger. It is not a timer or an App Thought.
class QqReplyTasks {
  QqReplyTasks(this.store);
  final QqStore store;
  static const ttl = Duration(minutes: 10);
  static const maxSources = 80;
  static const illustrationStartedKey = 'illustration_started';
  static const deliveredStages = {'sent','sent_archive_pending','sent_archive_failed','partially_sent','send_uncertain'};
  // A platform timestamp may be two minutes ahead; ingress accepts replays
  // for four minutes. Retaining facts never extends the pending request TTL.
  static const deliveredRetention = Duration(minutes: 6);
  static Future<void> prune(DatabaseExecutor sql,int now) async {
    await sql.delete('qq_reply_tasks',where:"expires_at<? AND (stage NOT IN ('sent','sent_archive_pending','sent_archive_failed','partially_sent','send_uncertain') OR updated_at<?)",
      whereArgs:[now,now-deliveredRetention.inMilliseconds]);
  }
  static bool mediaConfirmedOrUnknown(String stage,String? raw) {
    if(const {'sent','sending','send_uncertain','sent_archive_pending'}.contains(stage))return true;
    if(!const {'sent_archive_failed','partially_sent'}.contains(stage))return false;
    try {
      final draft=jsonDecode(raw??'');final delivery=draft is Map?draft['delivery']:null;
      if(delivery is! Map || delivery['confirmed'] is! List || delivery['failure_confirmed_count'] is! int)return true;
      final parts=delivery['confirmed'] as List;
      if(parts.any((p)=>p is! Map || p['image'] is! bool) || parts.length!=delivery['failure_confirmed_count'])return true;
      return parts.any((p)=>(p as Map)['image']==true);
    }catch(_){return true;}
  }
  static Map<String,Object?> _inherited(QqPendingReply pending) {
    final parts=<String,Map>{};
    for(final raw in [...pending.inheritedConfirmations,
      ...pending.confirmations.map((p)=>{...p,'operation':pending.id}),
      if(pending.confirmations.isEmpty)for(var i=0;i<pending.delivered.length;i++)
        {'operation':pending.id,'sequence':i+1,'text':pending.delivered[i]}]) {
      parts['${raw['operation']}:${raw['sequence']}']=raw;
    }
    return {'unknown':pending.row['stage']=='send_uncertain' || pending.inherited['unknown']==true,'confirmed':parts.values.toList()};
  }
  static const relationPrompt='此前有一条宿主记录的未完成回应。先判断本轮是在继续、已解决、取消、换话题或不明确。'
    '在回复开头单独输出<qq_pending>continue|resolved|cancelled|changed|unclear</qq_pending>中的一个实际值，随后正常回复。'
    '这只是宿主接续标记，不复述它；不能因旧内容投递未知就重发旧段落，也不要把另起话题变成旧请求补答。';
  static ({String text,String relation}) parseRelation(String raw) {
    final match=RegExp(r'^\s*<qq_pending>(continue|resolved|cancelled|changed|unclear)</qq_pending>\s*').firstMatch(raw);
    return (text:match==null?raw:raw.substring(match.end),relation:match?.group(1)??'unclear');
  }
  static Future<void> begin(Transaction sql, QqBatch b, int now, String policy) async {
    await prune(sql,now);
    final at = QqBatch.eventTime(b.rows.last);
    await sql.insert('qq_reply_tasks', {
      'id': b.id, 'conversation_id': b.cid, 'through_seq': b.through,
      'sources': jsonEncode(b.rows.map((r) => r['seq']).toList()),
      'source_stamp': jsonEncode([for (final r in b.rows) {'table':'qq_archive','id':r['id'],'version':r['version']}]),
      'identity': QqStore.ingressIdentity(b.fence), 'policy': policy,
      'source_at': at, 'expires_at': at + ttl.inMilliseconds,
      'addressed': !b.group || b.rows.any((r) => r['mentioned'] == 1) ? 1 : 0,
      'stage':'checking', 'draft':'', 'failure_phase':'', 'last_trigger_seq':b.through,
      'valid':1, 'updated_at':now,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
  }
  // The last seq is a cursor, not necessarily the addressee. Keep all source
  // stamps for invalidation, but remember the selected outer row separately.
  static const targetKey = 'group_reply_seq';
  static const triggersKey = 'group_trigger_seqs';
  static Map<String,Object?>? _target(List<Map<String,Object?>> rows, int? seq) {
    if (rows.isEmpty) return null;
    if (seq == null && rows.any((r) => r['sender'] != rows.last['sender'])) return null;
    final row = seq == null ? rows.last : rows.where((r) => r['seq'] == seq).firstOrNull;
    final sender = row?['sender'];
    if (row == null || row['role'] != 'user' || sender is! String || sender.trim().isEmpty) return null;
    return row;
  }

  // A successful mixed-group send needs no reusable draft. Keep just the
  // actual platform target and this turn's rows, excluding inherited sources.
  static String sentEvidence(QqBatch b, Map<String,dynamic> draft) {
    final seq = draft[targetKey];
    if (seq is! int || _target(b.rows,seq) == null) return '';
    return jsonEncode({targetKey:seq, triggersKey:b.rows.map((r) => r['seq']).toList()});
  }

  static Future<bool> sentToOther(DatabaseExecutor sql, Map<String,Object?> task,
      String cid, int seq) async {
    final raw = task['draft'];
    if (task['stage'] != 'sent' || task['valid'] != 1 || raw is! String || raw.isEmpty) return false;
    final int target;
    try {
      final evidence = jsonDecode(raw);
      if (evidence is! Map || evidence.length != 2) return false;
      final selected = evidence[targetKey], triggers = evidence[triggersKey];
      if (selected is! int || selected == seq || triggers is! List ||
          !triggers.contains(seq) || !triggers.contains(selected)) return false;
      final sources = jsonDecode(task['sources'] as String);
      if (sources is! List || !sources.contains(selected)) return false;
      target = selected;
    } on FormatException {
      return false;
    }
    final rows = await sql.query('qq_archive', columns:['sender'],
        where:"conversation_id=? AND role='user' AND trim(sender)<>'' AND seq IN (?,?)",
        whereArgs:[cid,seq,target]);
    return rows.length == 2 && rows.first['sender'] != rows.last['sender'];
  }

  Future<void> addressed(QqBatch b, {int? targetSeq}) => store.write(b.fence, (sql) async {
    final target = b.group ? _target(b.rows, targetSeq) : null;
    if (b.group && target == null) return;
    final values = <String,Object?>{'addressed':1};
    if (target != null && b.rows.length > 1) {
      final row = (await sql.query('qq_reply_tasks',columns:['draft'],
          where:'id=? AND valid=1',whereArgs:[b.id])).single;
      final raw = row['draft'] as String;
      final draft = raw.isEmpty ? <String,dynamic>{} : jsonDecode(raw) as Map<String,dynamic>;
      values['draft'] = jsonEncode({...draft, targetKey:target['seq']});
    }
    await sql.update('qq_reply_tasks', values, where:'id=? AND valid=1', whereArgs:[b.id]);
  });
  Future<void> saveDraft(QqBatch b, Map<String, Object?> draft) => store.write(b.fence, (sql) async {
    final row=(await sql.query('qq_reply_tasks',columns:['draft'],where:'id=?',whereArgs:[b.id],limit:1)).single;
    final previous=(row['draft'] as String).isEmpty?<String,dynamic>{}:(jsonDecode(row['draft'] as String) as Map).cast<String,dynamic>();
    final raw = jsonEncode({...previous,...draft});
    if (raw.length > 48000) throw const FormatException('qq_draft_size');
    await sql.update('qq_reply_tasks', {'draft':raw}, where:'id=? AND valid=1', whereArgs:[b.id]);
  });
  Future<bool> reserveIllustration(
    QqBatch b, {
    required String rawReply,
    required String replyTo,
    required bool autonomous,
    required int now,
  }) => store.write(b.fence, (sql) async {
    final rows = await sql.query('qq_reply_tasks', columns: ['draft'],
      where: 'id=? AND valid=1', whereArgs: [b.id], limit: 1);
    if (rows.isEmpty) return false;
    final existing = rows.single['draft'] as String;
    final draft = existing.isEmpty ? <String, dynamic>{}
        : (jsonDecode(existing) as Map).cast<String, dynamic>();
    if (draft[illustrationStartedKey] == true) return false;
    final updated = jsonEncode({...draft, 'raw': rawReply, 'illustration_reply_to':replyTo, illustrationStartedKey: true});
    if (updated.length > 48000) throw const FormatException('qq_draft_size');
    if (autonomous && !await QqDrawingPolicy.reserveAutonomousIllustration(sql, b, now)) return false;
    await sql.update('qq_reply_tasks', {'draft': updated}, where: 'id=?', whereArgs: [b.id]);
    return true;
  });
  Future<void> failure(QqBatch b, String phase) => store.write(b.fence, (sql) async {
    await sql.update('qq_reply_tasks', {'failure_phase':phase}, where:'id=?', whereArgs:[b.id]);
  });
  Future<void> plan(QqBatch b,int count,{bool groupImageRequired=false}) => _delivery(b,(d)=>{
    ...d,'planned':count,if(b.group && groupImageRequired)'group_image_required':true,
  });
  Future<String> finishDelivery(QqBatch b,{required int confirmedParts,required bool groupImageRequired,
      required bool imageSent,required String sticker}) async {
    // Generation/upload failure can leave only a text notice. Preserve its
    // receipt as a partial delivery without scheduling an automatic resend.
    final noticeOnly=b.group && groupImageRequired && !imageSent && confirmedParts>0;
    final state=confirmedParts==0?'media_failed':noticeOnly?'partially_sent':'sent';
    await store.mark(b,state,sticker:imageSent?sticker:'',confirmedParts:noticeOnly?confirmedParts:null);
    return state;
  }
  Future<void> confirmed(QqBatch b,int sequence,String text,bool image,String language) => _delivery(b,(d) {
    final receipt=store.receipt(b,sequence);
    final parts=(d['confirmed'] as List? ?? []).whereType<Map>().where((p)=>p['sequence']!=sequence).toList();
    // A required group picture goes first, even when QQ splits its caption.
    // A text receipt before that picture belongs only to the failure notice.
    parts.add({'sequence':sequence,'text':text,'image':image,'language':language,
      if(d['group_image_required']==true && !image && !parts.any((p)=>p['image']==true))'image_status_only':true,
      'platform_id':receipt?.id??'','platform_index':receipt?.index??''});
    return {...d,'confirmed':parts};
  });
  Future<void> _delivery(QqBatch b,Map<String,Object?> Function(Map<String,dynamic>) change) => store.write(b.fence,(sql) async {
    final row=(await sql.query('qq_reply_tasks',columns:['draft'],where:'id=?',whereArgs:[b.id],limit:1)).single;
    final draft=(jsonDecode((row['draft'] as String).isEmpty?'{}':row['draft'] as String) as Map).cast<String,dynamic>();
    final d=draft['delivery'] is Map?Map<String,dynamic>.from(draft['delivery'] as Map):<String,dynamic>{};
    draft['delivery']=change(d);
    final raw=jsonEncode(draft);if(raw.length>48000)throw const FormatException('qq_draft_size');
    await sql.update('qq_reply_tasks',{'draft':raw},where:'id=? AND valid=1',whereArgs:[b.id]);
  });
  Future<bool> fits(QqBatch b,QqPendingReply pending) async {
    final ids={...b.rows.map((r)=>r['seq']),...(jsonDecode(pending.row['sources'] as String) as List)};
    return ids.length<=maxSources && jsonEncode(_inherited(pending)).length<=16000;
  }
  // A late mention may use the original draft while handling that same
  // message. A subsequent follow-up must see the replacement's own receipt.
  static Future<bool> superseded(DatabaseExecutor sql,Map<String,Object?> row,{String currentId=''}) async {
    final cid=row['conversation_id'], through=row['through_seq'];
    final sibling=await sql.rawQuery("""
      SELECT 1 FROM qq_reply_tasks t
      WHERE t.conversation_id=? AND t.id<>? AND t.id<>? AND t.through_seq>=?
        AND (t.stage IN ('sending','sent','sent_archive_pending','sent_archive_failed',
                         'partially_sent','send_uncertain') OR t.id=?)
        AND EXISTS(SELECT 1 FROM json_each(t.sources) WHERE value=?) LIMIT 1
    """,[cid,row['id'],currentId,through,QqStore.hash([cid,through,'mention_evidence']),through]);
    return sibling.isNotEmpty;
  }
  // A quote can narrow a sender's match to a specific task. It never
  // transfers ownership. Only platform fields on original rows/receipts count.
  static bool _relatedQuotes(QqBatch b, Object? sender,
      List<Map<String,Object?>> requests, List<Map<String,Object?>> receipts,
      QqPendingReply pending) {
    // Continuation moves confirmed parts, not the original archive IDs. Keep
    // the same sender and two-field checks even after several failed retries.
    final sources = <Map>[...requests,...receipts,...pending.confirmations,...pending.inheritedConfirmations];
    for (final row in b.rows.where((r) => r['sender'] == sender)) {
      final id = row['reply_to'] as String? ?? '';
      final material = QqMessageMaterial.fromRow(row);
      final index = material.reference;
      if (id.isEmpty && index.isEmpty && material.kind != 'quote') continue;
      if (!sources.any((r)=>QqArchiveReader.matchesReceipt(id,index,r))) return false;
    }
    return true;
  }

  Future<QqPendingReply?> pending(QqBatch b, int now, String policy, {int? targetSeq}) async {
    final trigger = b.group ? _target(b.rows, targetSeq) : null;
    if (b.group && trigger == null) return null;
    // Filter by the archived speaker before LIMIT so a busy group cannot hide
    // the caller's own task. Legacy single-sender tasks need no migration.
    final bySpeaker = trigger == null ? '' : """
      AND EXISTS (SELECT 1 FROM qq_archive a
        WHERE a.seq=COALESCE(json_extract(CASE WHEN json_valid(draft) THEN draft ELSE '{}' END,
          '\$.$targetKey'),qq_reply_tasks.through_seq)
        AND a.conversation_id=qq_reply_tasks.conversation_id AND a.role='user' AND a.sender=?)
    """;
    final sql = await store.db.database;
    final rows = await sql.query('qq_reply_tasks',
      where:"conversation_id=? AND id!=? AND valid=1 AND addressed=1 AND expires_at>? AND last_trigger_seq<=? "
        "AND stage IN ('failed','interrupted','send_uncertain','partially_sent','sent_archive_failed') $bySpeaker",
      whereArgs:[b.cid,b.id,now,b.through,if(trigger!=null)trigger['sender']], orderBy:'source_at DESC', limit:8);
    for (final row in rows) {
      if (row['policy'] != policy || !QqStore.acceptsIngress(row['identity'] as String, b.fence)) continue;
      if ((row['stage']=='failed' || row['stage']=='interrupted') &&
          await superseded(sql,row,currentId:b.id)) continue;
      final stamps = (jsonDecode(row['source_stamp'] as String) as List)
          .map((e) => Map<String,Object?>.from(e as Map)).toList();
      if (!await QqArchiveReader(sql).matches(stamps)) continue;
      final ids = (jsonDecode(row['sources'] as String) as List).cast<int>();
      if (ids.isEmpty || ids.length > maxSources) continue;
      final originals = await sql.query('qq_archive',
        columns:['seq','role','sender','content','platform_id','context_meta'],
        where:'conversation_id=? AND seq IN (${List.filled(ids.length, '?').join(',')})',whereArgs:[b.cid,...ids],orderBy:'seq');
      var requests = originals;
      if (trigger != null) {
        final raw = row['draft'] as String;
        Object? stored;
        if (raw.isNotEmpty) {
          try {
            final decoded = jsonDecode(raw);
            if (decoded is! Map) continue;
            stored = decoded[targetKey];
          } on FormatException {
            continue;
          }
        }
        if (stored != null && stored is! int || originals.length != ids.length ||
            _target(originals, stored as int?)?['sender'] != trigger['sender']) continue;
        requests = originals.where((r) => r['sender'] == trigger['sender']).toList();
      }
      final sent = await sql.query('qq_archive', columns:['content','platform_id','context_meta'],
        where:"conversation_id=? AND role='assistant' AND id LIKE ?",whereArgs:[b.cid,'reply:${row['id']}:%'],orderBy:'seq');
      final candidate = QqPendingReply(row, stamps, requests.map((r) => QqArchiveReader.bound(r['content'] as String,2000)).toList(),
        sent.map((r) => QqArchiveReader.bound(r['content'] as String,2000)).toList(),
        triggerSeq:trigger?['seq'] as int?);
      if (trigger != null && !_relatedQuotes(b,trigger['sender'],requests,sent,candidate)) continue;
      return candidate;
    }
    return null;
  }
  Future<bool> consume(QqBatch b, QqPendingReply pending, {required bool cancel, int? targetSeq}) => store.write(b.fence, (sql) async {
    final fresh = (await sql.query('qq_reply_tasks',where:'id=?',whereArgs:[b.id],limit:1)).single;
    if (b.group) {
      final target = _target(b.rows,targetSeq);
      if (target == null || target['seq'] != pending.triggerSeq || fresh['valid'] != 1 ||
          fresh['conversation_id'] != b.cid || pending.row['conversation_id'] != b.cid ||
          pending.row['policy'] != fresh['policy'] || pending.id == b.id) return false;
      final old = (await sql.query('qq_reply_tasks',where:'id=? AND valid=1',
          whereArgs:[pending.id])).firstOrNull;
      if (old == null || old['conversation_id'] != b.cid ||
          const ['draft','stage','sources','source_stamp','identity','policy']
          .any((key) => old[key] != pending.row[key])) return false;
      // A late trusted @ can upgrade a row without changing its version.
      final mentions = await sql.rawQuery("SELECT seq FROM qq_archive WHERE conversation_id=? "
          "AND role='user' AND mentioned=1 AND seq IN (SELECT value FROM json_each(?)) "
          "ORDER BY seq DESC LIMIT 1", [b.cid,jsonEncode(b.rows.map((r)=>r['seq']).toList())]);
      if (b.rows.any((r) => r['sender'] != target['sender'])) {
        final strongest = mentions.isNotEmpty ? mentions.single['seq'] :
            await QqArchiveReader(sql).latestAssistantQuote(b.rows,stamp:[],
                resetAt:int.tryParse(b.fence.identity['conversation_context_reset_at']??'')??0);
        if (strongest != null && strongest != target['seq']) return false;
      }
    }
    final sources={...(jsonDecode(fresh['sources'] as String) as List).cast<int>(),
      ...(jsonDecode(pending.row['sources'] as String) as List).cast<int>()}.toList()..sort();
    final proofs=<String,Map<String,Object?>>{};
    for(final p in [...(jsonDecode(fresh['source_stamp'] as String) as List),...pending.stamp]) {
      final proof=Map<String,Object?>.from(p as Map);proofs['${proof['table']}:${proof['id']}']=proof;
    }
    final inherited=_inherited(pending);
    final fits=sources.length<=maxSources && proofs.length<=160 && jsonEncode(proofs.values.toList()).length<=24000 && jsonEncode(inherited).length<=16000;
    if(!cancel && !fits) {
      await sql.update('qq_reply_tasks',{'valid':0,'stage':'source_limit','draft':''},where:'id=?',whereArgs:[pending.id]);
      return false;
    }
    if(!await QqArchiveReader(sql).matches([...proofs.values]))throw const BrainWorkInvalidated();
    await sql.update('qq_reply_tasks', {'last_trigger_seq':b.through, 'valid':0,
      'stage':cancel?'cancelled':'continued','draft':''},where:'id=?',whereArgs:[pending.id]);
    final history=await BrainWorkFence.value(sql,QqFailure.historyKey);
    await sql.rawInsert('INSERT OR REPLACE INTO settings(key,value) VALUES(?,?)',[QqFailure.historyKey,
      cancel?QqFailureHistory.finish(history,pending.id,'cancelled'):QqFailureHistory.link(history,pending.id,b.id)]);
    if (!cancel) {
      final oldExpiry=pending.row['expires_at'] as int;
      final expiry=fresh['expires_at'] as int;
      await sql.update('qq_reply_tasks', {'sources':jsonEncode(sources),'source_stamp':jsonEncode(proofs.values.toList()),'addressed':1,
        'expires_at':oldExpiry<expiry?oldExpiry:expiry,
        'source_at':pending.row['source_at'],
        'draft':jsonEncode({...((fresh['draft'] as String).isEmpty?{}:jsonDecode(fresh['draft'] as String) as Map),
          if (b.group) ...{
            targetKey:pending.triggerSeq,
            triggersKey:b.rows.map((r)=>r['seq']).toList(),
          },
          'inherited_delivery':inherited})},where:'id=?',whereArgs:[b.id]);
    }
    return true;
  });
}
