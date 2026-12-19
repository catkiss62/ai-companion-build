import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import '../database/app_database.dart';
import '../database/brain_work_fence.dart';
import '../database/qq_context_evidence.dart';
import '../database/conversation_source_store.dart';
import '../history/conversation_history_reader.dart';
import '../models/chat_message.dart';
import 'conversation_recall_policy.dart';
import 'local_semantic_index.dart';
import 'original_policy.dart';
import 'spoken_scope.dart';
import 'recall_provider.dart';
import 'turn_recall_trace.dart';

typedef _Material = ConversationSourceMaterial;
typedef _Rows = Map<_Doc,List<_Material>>;

class OriginalRequest {
  const OriginalRequest.live({this.check}) : exam=null,cachePath=null,show=null;
  const OriginalRequest.exam({required bool qwen, required this.cachePath,
    required this.check,required this.show}) : exam=qwen;
  final bool? exam;
  final String? cachePath;
  final void Function()? check;
  final void Function(String)? show;
}

class _Doc {
  _Doc(this.rows): key=sha256.convert(utf8.encode(jsonEncode(
      [for(final row in rows) [row['id'],row['created_at'],row['role'],
        row['source_revision'],row['source_ingest_seq']]]))).toString();
  final List<Map<String,Object?>> rows;
  final String key;
  Iterable<String> get ids=>rows.map((r)=>r['id'] as String);
  int get time=>rows.first['created_at'] as int;
  Uint8List? terms;
  // This document belongs to a single query. Preserve only query frequencies
  // and total length after unpacking, so a partial refresh can rescore all
  // surviving documents without keeping their entire postings in memory.
  Map<int,int>? _matches;
  int _length=0;
  String kind='',stamp='';
  int due=0;
  bool stop=false, hasVector=false, dueNow=false, userOnly=false;
  double lexical=0,semantic=-1,score=0;
  double? rerank;
  List<Map<String,Object?>> get sources=>[for(final r in userOnly ? rows.take(1) : rows)
    {'speaker':r['role'],'message_id':r['id'],'said_at_ms':r['created_at'],
      'revision':r['source_revision']}];

  // Two 32-bit words per posting. No original text in the disposable cache.
  void index(List<_Material> items){
    final tf=OriginalTerms.of(items.map((m)=>m.message.content).join('\n'));
    final pairs=Uint32List(tf.length*2);
    var n=0;
    tf.forEach((k,v){pairs[n++]=k;pairs[n++]=v;});
    _matches=null;
    terms=pairs.buffer.asUint8List();
    stamp=signature(items);
    final user=items.first.message;
    if(!user.isUser) return;
    kind=MentionDate.kind(user.content);
    stop=MentionDate.closesPrior(user.content);
    final date=MentionDate.due(user.content,user.createdAt);
    if(date!=null){
      due=MentionDate.key(date);
      stop=false;
    }
  }
  static String signature(List<_Material> m)=>sha256.convert(utf8.encode(jsonEncode([
    for(final row in m) [row.source.stamp.contentHash,row.source.eligibilityToken,
      if(row.personalExcerpt) row.message.content],
  ]))).toString();
  bool get temporary=>ids.any((i)=>i.startsWith('tail-') || i.startsWith('live-'));
  Map<String,Object?> record()=>{'k':key,'terms':terms,'stamp':stamp,'kind':kind,
    'due':due,'stop':stop?1:0};
  void restore(Map<String,Object?> r){
    terms=r['terms'] as Uint8List;
    if(terms!.length%8!=0) throw const FormatException();
    stamp=r['stamp'] as String;
    kind=r['kind'] as String;
    due=r['due'] as int;
    stop=r['stop']==1;
    hasVector=r['encoded']==1;
  }
  Map<int,int> frequencies(Set<int> query,List<int> sizes){
    final cached=_matches;
    if(cached!=null){
      sizes.add(_length);
      return cached;
    }
    final bytes=ByteData.sublistView(terms!);
    final matches=<int,int>{};
    var length=0;
    for(int i=0;i<bytes.lengthInBytes;i+=8){
      final term=bytes.getUint32(i,Endian.host);
      final n=bytes.getUint32(i+4,Endian.host);
      length+=n;
      if(query.contains(term)) matches[term]=n;
    }
    _length=length;
    _matches=matches;
    sizes.add(length);
    terms=null;
    return matches;
  }
}

class _AuthorizationChanged extends RecallFailure {
  const _AuthorizationChanged() : super('检索设置或连接已变更');
}

class OriginalRecall {
  OriginalRecall(this.db,this.request,this.trace,
      {this.connect=RecallSettings.connect,this.cacheDirectory=getApplicationCacheDirectory});
  final Future<QwenRecallClient> Function() connect;
  final Future<Directory> Function() cacheDirectory;
  final AppDatabase db;
  final OriginalRequest request;
  final TurnRecallTrace trace;
  late final BrainWorkFence _fence;
  late final RecallSettings _settings;
  final _hiddenKeys=<String>{};
  final _clock=Stopwatch();
  final _stats=<String,Object?>{};
  QwenRecallClient? _api;
  late Database _cache;
  late String _path;
  bool get _exam=>request.exam!=null;

  Future<String> search({required String query,required DateTime now,
      required List<ChatMessage> recent,required Set<String> excluded,
      required Set<String> factSources, required Set<String> alreadyQuoted}) async {
    if(_exam!=db.isSimulation || query.trim().isEmpty) return '';
    _clock.start();
    try{
      _settings=_exam ? RecallSettings(enabled:true,cloud:request.exam!) : await RecallSettings.read();
      if(!_settings.enabled) return '';
      final fence=await db.captureBrainWorkFence(settingKeys:['conversation_context_reset_at']);
      if(fence==null) throw const RecallFailure('资料已切换');
      _fence=fence;
      final scope=sha256.convert(utf8.encode(jsonEncode([_fence.identity,
          _fence.expectedSettings,LocalSemanticIndex.modelIdentity,QwenRecallClient.embedding,
          QwenRecallClient.dimensions]))).toString();
      _path=request.cachePath??'${(await cacheDirectory()).path}/ordinary-$scope.sqlite';
      _cache=await openDatabase(_path,singleInstance:false,version:1,onCreate:(tx,_) async{
        await tx.execute('CREATE TABLE postings(k TEXT PRIMARY KEY,terms BLOB,stamp TEXT,kind TEXT,'
            'due INTEGER,stop INTEGER,bge BLOB,qwen BLOB)');
      });
      try{
        return await _retrieve(query,now,recent,excluded,factSources,alreadyQuoted);
      }finally{
        await _cache.close();
      }
    } catch(error){
      request.check?.call();
      _stats['error']=error is RecallFailure?error.message:'检索不可用';
      if(error is DatabaseException || error is FormatException){
        try{await deleteDatabase(_path);}catch(_){}
      }
      if(_exam) {
        if(error is RecallFailure) rethrow;
        throw const RecallFailure('原话索引不可用，请重试。');
      }
      return '';
    }finally{
      if(_stats.isNotEmpty) trace.originalStatus={..._stats,
        'elapsed_ms':_clock.elapsedMilliseconds,
        if(_api!=null) ...{'qwen_calls':_api!.calls,'qwen_tokens':_api!.tokens,
          'unknown_usage':_api!.missing}};
    }
  }

  Future<T> _read<T extends Object>(Future<T> Function(DatabaseExecutor) read) async{
    final result=await db.readSourceSnapshot(workFence:_fence,read:read);
    if(result==null) throw const RecallFailure('资料已切换');
    return result;
  }

  // Revalidate both sides together. A stale index can never authorize reading,
  // sending or quoting deleted, edited, unpaired, roleplay or QQ material.
  Future<_Rows> _load(Iterable<_Doc> docs, {bool indexing=false,bool refresh=false}) async {
    if(docs.isEmpty) return {};
    return _read((tx) async{
      final rows=await ConversationSourceStore.materialsById(tx,docs.expand((d)=>d.ids));
      final quotes = await QqContextEvidence.externalQuotes(tx, rows);
      final byId={for(final r in rows) r.message.id:QqContextEvidence.projected(r)};
      final result=<_Doc,List<_Material>>{};
      for(final doc in docs){
        final items=<_Material>[];
        bool userOnly = false;
        for(final row in doc.rows){
          final m=byId[row['id']];
          if(m==null || quotes.contains(m.message.id) || m.message.role!=row['role'] ||
              m.source.stamp.revision!=row['source_revision'] ||
              m.source.stamp.ingestSeq!=row['source_ingest_seq'] ||
              m.message.createdAt.millisecondsSinceEpoch!=row['created_at']) break;
          if(doc.rows.length==2 && (m.source.userMessageId!=doc.ids.first ||
              m.source.assistantMessageId!=doc.ids.last)) break;
          if (!m.source.mayGrow || m.message.content.trim().isEmpty) {
            // Revalidate BOTH sides. A valid personal statement survives
            // external material on the assistant side, never the reverse.
            if (items.length == 1 && doc.rows.length == 2 &&
                items.first.message.isUser && m.message.isAssistant &&
                (m.source.reason == 'qq_reference_assistant' || m.source.mayGrow) &&
                QqContextEvidence.independentOriginal(items.first.message.content)) {
              userOnly = true;
            }
            break;
          }
          items.add(m);
        }
        if(items.length!=doc.rows.length && !userOnly) {
          if (indexing) {
            // Only local counts. Never record chat text or contact identifiers.
            final reason = byId[doc.rows[items.length]['id']]?.source.reason;
            final category = reason==null ? 'missing' : reason.contains('roleplay')
                ? 'roleplay' : reason=='qq_reference_assistant' ? 'external' : 'other';
            final key='skipped_$category';
            _stats[key]=(_stats[key] as int? ?? 0)+1;
          }
          continue;
        }
        if(!refresh && doc.stamp.isNotEmpty && _Doc.signature(items)!=doc.stamp) continue;
        doc.userOnly=userOnly;
        result[doc]=items;
      }
      return result;
    });
  }

  Future<List<_Doc>> _catalog(DateTime now,SpokenWindow? window,Set<String> excluded) async{
    final reset=int.tryParse(_fence.expectedSettings['conversation_context_reset_at']??'')??0;
    final start=math.max(reset,window?.from.millisecondsSinceEpoch??0);
    final end=math.min(now.millisecondsSinceEpoch,window?.until.millisecondsSinceEpoch??now.millisecondsSinceEpoch);
    final rows=await _read((tx)=>tx.query('messages',
      columns:['id','role','created_at','source_revision','source_ingest_seq'],
      where:"role IN ('user','assistant') AND is_proactive=0 AND created_at>=? AND created_at<?",
      whereArgs:[start,end],orderBy:'created_at ASC,id ASC'));
    final docs=<_Doc>[];
    for(int i=0;i<rows.length;i++){
      final parts=[rows[i]];
      if(rows[i]['role']=='user' && i+1<rows.length && rows[i+1]['role']=='assistant'){
        parts.add(rows[++i]);
      }
      final doc=_Doc(parts);
      if(parts.any((r)=>excluded.contains(r['id']))){
        _hiddenKeys.add(doc.key);
        continue;
      }
      docs.add(doc);
    }
    return docs;
  }

  Future<List<_Doc>> _prepare(List<_Doc> docs,bool dated) async{
    final vector=_settings.cloud?'qwen':'bge';
    final byKey={for(final doc in docs) doc.key:doc};
    final stale=<String>[];
    // Small pages avoid Android CursorWindow limits.
    int after=0;
    while(true){
      request.check?.call();
      final page=await _cache.rawQuery('SELECT rowid,k,terms,stamp,kind,due,stop,'
        '$vector IS NOT NULL AS encoded FROM postings WHERE rowid>? ORDER BY rowid LIMIT 192',[after]);
      if(page.isEmpty) break;
      for(final r in page){
        after=r['rowid'] as int;
        final k=r['k'] as String;
        final doc=byKey[k];
        if(doc!=null){doc.restore(r);}else if(!dated && !_exam && !_hiddenKeys.contains(k)){stale.add(k);}
      }
      if(page.length<192) break;
    }
    if(stale.isNotEmpty){
      final batch=_cache.batch();
      for(final k in stale){batch.delete('postings',where:'k=?',whereArgs:[k]);}
      await batch.commit(noResult:true);
    }
    // Persistent progress is keyed by both revisions and ingest sequences.
    // A long run of excluded pairs must not consume the same scan every turn.
    final incremental = !dated && !_exam;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final deferred = <String>{};
    if (incremental) {
      await _cache.execute('CREATE TABLE IF NOT EXISTS deferred(k TEXT PRIMARY KEY,retry INTEGER NOT NULL)');
      await _cache.delete('deferred',where:'retry<=? OR retry>?',whereArgs:[
        nowMs,nowMs+const Duration(hours:12).inMilliseconds]);
      for (final row in await _cache.query('deferred',columns:['k'])) {
        deferred.add(row['k'] as String);
      }
    }
    final missing=docs.reversed.where((d)=>d.terms==null && !deferred.contains(d.key)).toList();
    var admitted=0, checked=0, single=0;
    final started = _clock.elapsedMilliseconds;
    for(int n=0;n<missing.length;n+=48){
      request.check?.call();
      if(incremental && (checked>=144 || (n>0 && _clock.elapsedMilliseconds-started>400))) break;
      final batch=_cache.batch();
      final page=missing.skip(n).take(48).toList();
      final live=await _load(page,indexing:true);
      checked+=page.length;
      if(incremental) {
        for(final doc in page) {
          if(!live.containsKey(doc)) {
            batch.insert('deferred',{'k':doc.key,'retry':nowMs+const Duration(hours:12).inMilliseconds},
                conflictAlgorithm:ConflictAlgorithm.replace);
          }
        }
      }
      for(final entry in live.entries){
        final d=entry.key;
        d.index(entry.value);
        admitted++;
        if(d.userOnly) single++;
        if(!(_exam && d.temporary)){
          batch.insert('postings',d.record(),conflictAlgorithm:ConflictAlgorithm.replace);
        }
      }
      await batch.commit(noResult:true);
    }
    _stats.addAll({'scanned':checked,'new_indexed':admitted,
      'new_user_only':single,'rejected':checked-admitted,
      'deferred':docs.where((d)=>deferred.contains(d.key)).length,
      'pending_scan':missing.length-checked});
    return docs.where((d)=>d.terms!=null).toList();
  }

  // A membership change can keep the document key intact. Only a newly
  // qualified complete pair (or its explicitly allowed user side) can replace
  // a posting. REPLACE drops both old embeddings in the same cache write.
  Future<bool> _refresh(Iterable<_Doc> selected,List<_Doc> docs) async {
    final check=selected.toList();
    if(check.isEmpty) return false;
    final live=await _load(check,refresh:true);
    final batch=_cache.batch();
    var changed=0;
    for(final d in check){
      final rows=live[d];
      if(rows!=null && _Doc.signature(rows)==d.stamp) continue;
      changed++;
      d.hasVector=false;
      d.semantic=-1;
      d.rerank=null;
      d.dueNow=false;
      if(rows==null){
        docs.remove(d);
        batch.delete('postings',where:'k=? AND stamp=?',whereArgs:[d.key,d.stamp]);
        d.stamp='';
        d.terms=null;
      }else{
        d.kind='';d.due=0;d.stop=false;
        d.index(rows);
        if(!(_exam && d.temporary)){
          batch.insert('postings',d.record(),conflictAlgorithm:ConflictAlgorithm.replace);
        }
      }
    }
    if(changed==0) return false;
    await batch.commit(noResult:true);
    _stats['refreshed']=(_stats['refreshed'] as int? ?? 0)+changed;
    return true;
  }

  String _text(List<_Material> rows,{String subject=''})=>rows.map((m)=>
      '${m.message.isUser?"用户":"助手"}：${OriginalTerms.clip(m.message.content,480,query:subject)}').join('\n');

  void _checkCloud() {
    request.check?.call();
    if(!_exam && _clock.elapsedMilliseconds>=3200) throw const RecallFailure('千问检索超时');
  }
  Duration get _budget=>Duration(milliseconds:_exam?16000:math.max(1,3200-_clock.elapsedMilliseconds));

  Future<void> _authorize({bool dispatch=true}) async {
    if(dispatch) _checkCloud();
    request.check?.call();
    if(!_exam){
      final live=await RecallSettings.read();
      if(!live.enabled || !live.cloud || live.dense!=_settings.dense ||
          live.rerank!=_settings.rerank || live.events!=_settings.events){
        throw const _AuthorizationChanged();
      }
    }
    await _read((_) async=>true);
    final active=_api;
    if(active!=null){
      // Read the live connection again, including switches that leave the
      // feature flags unchanged. No credential or digest is persisted.
      try {
        if(!active.sameConnection(await connect())) throw const _AuthorizationChanged();
      } catch (_) {
        throw const _AuthorizationChanged();
      }
    }
    request.check?.call();
    if(dispatch) _checkCloud();
  }

  Future<void> _dense(List<_Doc> docs,String query,bool cloud) async {
    final model=cloud?'qwen':'bge';
    final width=cloud?QwenRecallClient.dimensions:512;
    if(!cloud && !db.semanticMemoryIndex.enabled) throw const RecallFailure('本地向量模型未启用');
    final watch=Stopwatch()..start();
    Future<List<Float32List>> encode(List<String> texts) async {
      request.check?.call();
      if(cloud){
        await _authorize();
        final encoded=await _api!.embed(texts,_budget);
        await _authorize(dispatch:false);
        return encoded;
      }
      final budget=Duration(milliseconds:_exam?15000:math.max(1,700-watch.elapsedMilliseconds));
      return db.semanticMemoryIndex.encodeBatch(texts,budget);
    }
    final missing=docs.where((d)=>!d.hasVector).toList()
      ..sort((a,b)=>b.lexical.compareTo(a.lexical)!=0?b.lexical.compareTo(a.lexical):b.time.compareTo(a.time));
    final byKey={for(final d in docs) d.key:d};
    final batchSize=cloud?20:4;
    late Float32List q;
    if (cloud) {
      await _authorize();
      q=await _api!.embedQuery(query,_budget);
      await _authorize(dispatch:false);
      _stats['query_ms']=watch.elapsedMilliseconds;
    }
    for(int n=0;n<math.max(missing.length,1);n+=batchSize){
      request.check?.call();
      if(_exam && missing.length>batchSize) request.show?.call(
          '${cloud?"千问":"本地"}原话向量 · ${math.min(n+batchSize,missing.length)} / ${missing.length}');
      final live=await _load(missing.skip(n).take(batchSize));
      if(live.isEmpty && n>0) continue;
      if (cloud && live.isEmpty) break;
      final vectors=await encode([if(n==0 && !cloud) query,...live.values.map(_text)]);
      int i=0;
      if(n==0 && !cloud) q=vectors[i++];
      final batch=_cache.batch();
      for(final doc in live.keys){
        final v=vectors[i++];
        if(v.length!=width || v.any((x)=>!x.isFinite)) throw const RecallFailure('向量异常');
        doc.semantic=OriginalTerms.cosine(q,v);
        if(!(_exam && doc.temporary)){
          batch.update('postings',{model:Uint8List.sublistView(v)},where:'k=? AND stamp=?',whereArgs:[doc.key,doc.stamp]);
        }
      }
      await batch.commit(noResult:true);
      if(!_exam) break;
    }
    int after=0;
    while(true){
      request.check?.call();
      final page=await _cache.rawQuery('SELECT rowid,k,stamp,$model FROM postings WHERE rowid>? AND $model IS NOT NULL ORDER BY rowid LIMIT 96',[after]);
      if(page.isEmpty) break;
      for(final row in page){
        after=row['rowid'] as int;
        final doc=byKey[row['k']];
        if(doc==null || row['stamp']!=doc.stamp) continue;
        final bytes=row[model] as Uint8List;
        if(bytes.length!=width*4) throw const FormatException();
        final v=Uint8List.fromList(bytes).buffer.asFloat32List();
        doc.semantic=OriginalTerms.cosine(q,v);
      }
      if(page.length<96) break;
    }
    _stats['dense_ms']=watch.elapsedMilliseconds;
    _stats['semantic_docs']=docs.where((d)=>d.semantic>=-0.99).length;
    _stats['encoder']=cloud?QwenRecallClient.embedding:LocalSemanticIndex.modelIdentity;
  }

  List<_Doc> _rank(List<_Doc> docs,Set<String> facts, bool dated){
    final lexical=docs.where((d)=>d.lexical>0).toList()..sort((a,b)=>b.lexical.compareTo(a.lexical));
    final semantic=docs.where((d)=>d.semantic>-1).toList()..sort((a,b)=>b.semantic.compareTo(a.semantic));
    for(final d in docs){
      d.score=(d.dueNow?1.0:0.0)+(d.ids.any(facts.contains)?0.024:0.0);
    }
    for(int n=0;n<math.min(80,lexical.length);n++){
      lexical[n].score+=1/(12+n);
    }
    for(int n=0;n<math.min(80,semantic.length);n++){
      if(semantic[n].semantic>0) semantic[n].score+=1/(12+n);
    }
    final ranked=docs.where((d)=>d.score>0 || dated).toList()..sort(_compare);
    return ranked.take(40).toList();
  }
  static int _compare(_Doc a,_Doc b){
    final cmp=b.score.compareTo(a.score);
    return cmp==0?b.time.compareTo(a.time):cmp;
  }

  Future<bool> _consecutive(_Doc left,_Doc right) async {
    final a=left.rows.last,b=right.rows.first;
    final end=a['source_ingest_seq'] as int,start=b['source_ingest_seq'] as int;
    if(end<=0 || start<=end) return false;
    if(start==end+1) return true;
    // Committing a legacy answer can requeue the earlier user record.
    // The resulting ingestion numbers are not a transcript order. In this
    // case require two complete live pairs, adjacent physical inserts AND
    // adjacent chronological rows, with no hidden or proactive row between.
    if(left.rows.length!=2 || right.rows.length!=2 || left.userOnly || right.userOnly ||
        [...left.rows,...right.rows].any((r)=>r['source_revision']!=0) ||
        (left.rows.first['source_ingest_seq'] as int)>=start ||
        (right.rows.last['source_ingest_seq'] as int)<=end) return false;
    return _read((tx) async => (await tx.rawQuery(
        'SELECT 1 FROM messages a JOIN messages b ON b.rowid=a.rowid+1 '
        'WHERE a.id=? AND b.id=? AND a.created_at<b.created_at '
        'AND NOT EXISTS(SELECT 1 FROM messages x WHERE x.created_at>=a.created_at '
        'AND x.created_at<=b.created_at AND x.id NOT IN (a.id,b.id)) LIMIT 1',
        [a['id'],b['id']])).isNotEmpty);
  }

  Future<String> _retrieve(String query,DateTime now,List<ChatMessage> recent,
      Set<String> excluded,Set<String> facts,Set<String> quoted) async{
    final scope=SpokenScope.resolve(query,now);
    if(!scope.admit){
      _stats['route']=scope.kind.name;
      return '';
    }
    final window=scope.window;
    final dated=window!=null;

    final near={for(final m in recent)m.id};
    final catalog=await _catalog(now,window,{...excluded,...quoted,...near});
    _stats['catalog_ms']=_clock.elapsedMilliseconds;
    final docs=await _prepare(catalog,dated);
    _stats['index_ms']=_clock.elapsedMilliseconds-(_stats['catalog_ms'] as int);
    _stats.addAll({'route':_settings.cloud?'qwen':'local','dated':dated,
      'visible':catalog.length,'indexed':docs.length,'recent_excluded':near.length});
    if(docs.isEmpty) return '';
    final clean=OriginalTerms.clip(query.trim(),320);
    final subject=window?.topic??clean;
    final broad=dated && OriginalTerms.of(subject).isEmpty;
    final follow=!dated && ConversationRecallPolicy.isFollowup(clean);
    final prior=recent.reversed.where((m)=>m.isUser && m.content!=query).firstOrNull;
    Future<void> scoreTerms() async {
      if(broad || docs.isEmpty) return;
      final context=follow && prior!=null &&
          now.difference(prior.createdAt).abs()<=const Duration(hours:6)
          ? OriginalTerms.clip(prior.content,96):'';
      final wanted={...OriginalTerms.of(subject).keys,...OriginalTerms.of(context).keys};
      final sizes=<int>[];
      final tf=<Map<int,int>>[];
      for(int n=0;n<docs.length;n++){
        if(n%192==0){
          request.check?.call();
          await Future<void>.delayed(Duration.zero);
        }
        tf.add(docs[n].frequencies(wanted,sizes));
      }
      final scores=OriginalTerms.bm25(tf,subject,fullSizes:sizes);
      final secondary=context.isEmpty?null:OriginalTerms.bm25(tf,context,fullSizes:sizes);
      for(int i=0;i<docs.length;i++){
        docs[i].lexical=scores[i]+(secondary?[i]??0)*0.25;
      }
    }
    await scoreTerms();
    // Check the actual lexical leaders before sending any document. Repeat
    // only for changed evidence. Semantic-only hits are checked below.
    final leaders=broad ? docs.take(40) : _rank(docs,facts,dated);
    if(await _refresh(leaders,docs)) await scoreTerms();
    if(docs.isEmpty) return '';
    _stats['lexical_count']=docs.where((d)=>d.lexical>0).length;
    _stats['lexical_ms']=_clock.elapsedMilliseconds-(_stats['catalog_ms'] as int)-(_stats['index_ms'] as int);
    if(!dated && _settings.events && MentionDate.eligible(clean)){
      // A +602 cache may hold a stale due/stop flag. Recompute only for
      // qualified event-bearing turns; reuse the existing vectors unchanged.
      final eventDocs=docs.where((d)=>(d.kind.isNotEmpty || d.stop) &&
        d.time>=now.subtract(const Duration(days:122)).millisecondsSinceEpoch).toList();
      final eventRows=<_Doc,List<_Material>>{};
      for(int n=0;n<eventDocs.length;n+=48){
        request.check?.call();
        eventRows.addAll(await _load(eventDocs.skip(n).take(48)));
      }
      final owners=eventRows.keys.toList();
      final records=<({String text,DateTime at})>[
        for(final row in eventRows.values) (text:row.first.message.content,at:row.first.message.createdAt),
        for(final m in recent) if(m.isUser) (text:m.content,at:m.createdAt),
      ];
      final open=MentionDate.openToday(records,now.toLocal());
      for(final i in open.where((i)=>i<owners.length).toList().reversed.take(2)){
        owners[i].dueNow=true;
      }
      _stats['event_candidates']=open.length;
    }
    final multi = dated || RegExp(r'分别|对比|哪几|几次|有哪些|先后|改成|更正|改过|第一次|上一次|后来又|前后|哪些|变化').hasMatch(clean);
    final complex = multi || follow || facts.length>1;
    _stats['prepare_ms']=_clock.elapsedMilliseconds;
    List<_Doc> ranked=[];
    List<_Doc>? beforeRerank;
    var cloud=_settings.cloud && _settings.dense;
    if(!broad && cloud){
      try{
        _api=await connect();
        if(_settings.dense) await _dense(docs,clean,true);
        await _authorize(dispatch:false);
        ranked=_rank(docs,facts,dated);
        if(await _refresh(ranked,docs)){
          await scoreTerms();
          ranked=_rank(docs,facts,dated);
        }
        if(_settings.rerank && ranked.isNotEmpty){
          final top=await _load(ranked.take(complex || _exam ? 40 : 20));
          _stats['rerank_count']=top.length;
          if(top.isNotEmpty){
            final start=_clock.elapsedMilliseconds;
            try {
              await _authorize();
              final scores=await _api!.rank(clean,
                  top.values.map((m)=>_text(m,subject:subject)).toList(),_budget);
              await _authorize(dispatch:false);
              if(scores.length!=top.length || scores.any((v)=>!v.isFinite)){
                throw const RecallFailure('重排结果异常');
              }
              int i=0;
              for(final d in top.keys){
                d.rerank=scores[i++];
                d.score=(d.dueNow?1.0:0.0)+d.rerank!+0.08*d.score;
              }
              beforeRerank=ranked;
              ranked=top.keys.toList()..sort(_compare);
              _stats['reranker']=QwenRecallClient.reranker;
            }catch(e){
              request.check?.call();
              if(_exam || e is _AuthorizationChanged) rethrow;
              // A timeout ends cloud dispatch, not the already valid fusion.
              await _authorize(dispatch:false);
              _stats['rerank_fallback']=e is RecallFailure?e.message:'重排不可用';
              _stats['route']='qwen_fusion';
            }finally{
              _stats['rerank_ms']=_clock.elapsedMilliseconds-start;
            }
          }
        }
      } catch(e) {
        request.check?.call();
        if(_exam || e is _AuthorizationChanged) rethrow;
        await _authorize(dispatch:false);
        _stats['fallback']=e is RecallFailure?e.message:'千问不可用';
        _stats['route']='local';
        _stats.remove('encoder');
        _stats.remove('semantic_docs');
        cloud=false;
        for(final d in docs){
          d.semantic=-1;d.rerank=null;
          // The vector columns have different dimensions. Only read BGE here.
          d.hasVector=false;
        }
      }
    }
    if(!cloud && !broad){
      if(_settings.dense){
        try{
          await _dense(docs,clean,false);
        }catch(e){
          request.check?.call();
          if(_exam && db.semanticMemoryIndex.enabled) throw const RecallFailure('本地向量暂不可用，请重试。');
          _stats['fallback_local']='本地向量不可用';
          _stats['route']='lexical';
        }
      }
      ranked=_rank(docs,facts,dated);
    }
    if(broad){
      _stats['route']='calendar';
      final count=math.min(3,docs.length);
      ranked=[for(int n=0;n<count;n++) docs[count==1?0:(n*(docs.length-1)/(count-1)).round()]];
    }
    // Keep adjacent turns only when the later user explicitly refers to the
    // earlier one and shares a specific term. Never cross into another speaker,
    // a hidden range, a skipped roleplay or an unrelated exchange.
    final adjacent=<_Doc,_Doc>{};
    if(!dated){
      final shortlist=ranked.take(4).toList();
      final neighbors=<_Doc>{...shortlist};
      for(final d in shortlist){
        final i=catalog.indexOf(d);
        if(i>0) neighbors.add(catalog[i-1]);
        if(i>=0 && i+1<catalog.length) neighbors.add(catalog[i+1]);
      }
      final valid=await _load(neighbors.where((d)=>d.stamp.isNotEmpty));
      for(final d in shortlist){
        final i=catalog.indexOf(d);
        if(i<0 || !valid.containsKey(d)) continue;
        for(final pos in [i+1,i-1]){
          if(pos<0 || pos>=catalog.length) continue;
          final other=catalog[pos];
          if(!valid.containsKey(other) || (other.time-d.time).abs()>15*60*1000) continue;
          final first=valid[pos<i?other:d]!.first.message;
          final next=valid[pos<i?d:other]!.first.message;
          if(!first.isUser || !next.isUser) continue;
          if(OriginalTerms.isCorrection(next.content) &&
              OriginalTerms.specificOverlap(first.content,next.content) ||
              RegExp(r'^(他|她|它|这个|那个|那件|还有|对了)').hasMatch(next.content) &&
              OriginalTerms.specificOverlap(first.content,next.content) &&
              RegExp(r'[0-9零一二三四五六七八九十百千两半]|之前|之后|月底|截止|到期').hasMatch(first.content)){
            if(!await _consecutive(pos<i?other:d,pos<i?d:other)) continue;
            adjacent[d]=other;
            break;
          }
        }
      }
    }
    final initial=beforeRerank??ranked;
    // Neighbours never consume the 40 primary verification slots.
    final pool={...ranked.take(40),...initial.take(40),...adjacent.values};
    _stats['neighbor_extras']=pool.length-initial.length;
    _stats['fusion_count']=initial.length;
    final candidates=await _load(pool);
    if(cloud && !broad) await _authorize(dispatch:false);
    final live=<_Doc,List<_Material>>{};
    for(final d in ranked){
      final m=candidates[d];
      if(m==null) continue;
      live[d]=m;
      final neighbor=adjacent[d];
      if(neighbor!=null && candidates[neighbor]!=null){
        live[neighbor]=candidates[neighbor]!;
      }
    }
    _stats['stale']=pool.length-candidates.length;
    if (!_exam && candidates.length < pool.length) {
      // The revision can remain the same when an external source is revoked.
      final repair = _cache.batch();
      for (final d in pool.where((d) => !candidates.containsKey(d))) {
        repair.delete('postings',where:'k=? AND stamp=?',whereArgs:[d.key,d.stamp]);
      }
      await repair.commit(noResult:true);
    }
    var rank=0;
    for(final d in candidates.keys){
      trace.originalCandidates.add({'rank':++rank,'source_turn':d.sources,
        'lexical':d.lexical,'semantic':d.semantic>=-0.99?d.semantic:null,
        'rerank':d.rerank,'due':d.dueNow,
        'fusion_rank':initial.contains(d)?initial.indexOf(d)+1:null,
        'final_rank':ranked.contains(d)?ranked.indexOf(d)+1:null});
    }
    final excerpts=<String>[];
    final used=<String>{};
    final expanded = multi && !broad;
    final maxExcerpts = expanded ? 5 : 3;
    int remaining = expanded ? 1600 : 1050;
    // Same-day soft cues are not instructions to act or a claim of completion.
    final generic=RegExp(r'^(嗯+|好[的啊吧]?|哈哈+|晚安|早安|在吗|下班了?|到家了?|回来了?|忙完了?)[啦呀哎哦！。!？?~～ ]*$').hasMatch(clean);
    final ordered=live.entries.toList();
    final order=live.keys.toList();
    // Surface explicit corrections of the requested subject first. Keep the
    // historical value available with its own timestamp for retrospective asks.
    if(!dated){
      bool corrected(MapEntry<_Doc,List<_Material>> entry){
        final user=entry.value.first.message;
        return user.isUser && OriginalTerms.isCorrection(user.content) &&
          OriginalTerms.specificOverlap(clean,user.content);
      }
      // For ambiguous references use both a shared subject and the action.
      // A name on its own cannot distinguish a loan from an invitation.
      int alignment(MapEntry<_Doc,List<_Material>> e){
        final m=e.value.first.message;
        if(!m.isUser || !OriginalTerms.specificOverlap(clean,m.content)) return 0;
        return OriginalTerms.actionAlignment(clean,m.content);
      }
      final affinity={for(final entry in ordered)entry.key:alignment(entry)};
      ordered.sort((a,b){
        if(a.key.dueNow!=b.key.dueNow) return a.key.dueNow?-1:1;
        final cmp=affinity[b.key]!.compareTo(affinity[a.key]!);
        if(cmp!=0) return cmp;
        final ac=corrected(a),bc=corrected(b);
        if(ac && bc) return b.key.time.compareTo(a.key.time);
        if(ac!=bc) return ac?-1:1;
        return order.indexOf(a.key).compareTo(order.indexOf(b.key));
      });
    }
    bool standalone(MapEntry<_Doc,List<_Material>> entry){
      final d=entry.key;
      if(dated && !broad && !d.ids.any(facts.contains) &&
          !OriginalTerms.specificOverlap(subject,entry.value.map((m)=>m.message.content).join(' ')) &&
          (d.rerank != null ? d.rerank! < 0.50 : d.semantic < 0.68) &&
          (d.lexical==0 || subject.runes.length>1)) return false;
      if(!dated && !d.dueNow){
        if(generic) return false;
        // A tiny partial index must not turn generic greetings or unrelated
        // near-neighbours into evidence simply because they are in the top 3.
        if (!follow && !d.ids.any(facts.contains) &&
            !OriginalTerms.specificOverlap(clean,entry.value.map((m)=>m.message.content).join(' ')) &&
            (d.rerank != null ? d.rerank! < 0.50 : d.semantic < 0.68)) return false;
        if(d.rerank!=null && d.rerank!<0.06 && !d.ids.any(facts.contains)) return false;
        if(d.rerank==null && d.lexical<1.5 && d.semantic<0.58 && !d.ids.any(facts.contains)) return false;
      }
      return true;
    }

    final emitted=<_Doc>{};
    bool append(_Doc d,List<_Material> items,{bool companion=false}){
      if(emitted.contains(d) || excerpts.length>=maxExcerpts || remaining<100) return false;
      final lines=<String>[];
      final sources=<Map<String,Object?>>[];
      var truncated=false;
      for(final item in items){
        final m=item.message;
        if(remaining<80 || used.contains(m.content.trim())) continue;
        final role=m.isUser?'REAL_USER_HISTORY':'ASSISTANT_HISTORY';
        final label=m.createdAt.toLocal().toIso8601String().substring(0,16).replaceAll('T',' ');
        final text=OriginalTerms.clip(m.content,math.min(remaining-52,m.isUser?210:105),query:subject);
        final line='[$role $label] ${jsonEncode(text)}';
        if(line.length>remaining) continue;
        used.add(m.content.trim());
        remaining-=line.length;
        lines.add(line);
        truncated=truncated || text!=m.content;
        sources.add(d.sources.firstWhere((s)=>s['message_id']==m.id));
      }
      if(lines.isEmpty) return false;
      emitted.add(d);
      final block=[if(d.dueNow)'当时预计今天，未确认是否完成，不主动催促。',...lines].join('\n');
      excerpts.add(block);
      trace.section(dated?'spoken_date':d.dueNow?'event_date':'original_turn',block,
          {'source_turn':sources,'truncated':truncated,'rank':candidates.keys.toList().indexOf(d)+1,'adjacent':companion});
      return sources.any((s)=>s['speaker']=='user');
    }
    for(final entry in ordered){
      if(excerpts.length>=maxExcerpts || remaining<100) break;
      if(!standalone(entry) || !append(entry.key,entry.value)) continue;
      // A dependent correction must follow the *actual* user statement.
      // Two weak neighbours cannot admit one another, and a stale, duplicate
      // or over-budget parent cannot lend its place to an unrelated turn.
      final other=adjacent[entry.key];
      final companion=live[other];
      if(other!=null && companion!=null) append(other,companion,companion:true);
    }
    _stats['selected']=excerpts.length;
    _stats['user_only_candidates']=live.keys.where((d)=>d.userOnly).length;
    _stats['candidate_count']=candidates.length;
    _stats['shortlist_count']=live.length;
    if(excerpts.isEmpty) return '';
    return '【${dated?"按发言时间查到的普通聊天摘录":"相关普通聊天原话"}】${ConversationHistoryReader.contract}\n'
       '注意当时与现在的区别，同一件事以最新明确更正为准。无关内容不用提。\n${excerpts.join("\n\n")}';
  }
}
