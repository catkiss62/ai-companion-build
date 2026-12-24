part of 'memory_benchmark.dart';

class _QuestionMismatch22 implements Exception {
  const _QuestionMismatch22();
}

typedef _Timeline22 = ({List tail, List steps, String scope, bool complete});

/// The official Python package owns the release, script, rubrics, judge
/// conversation and scores. Only the system under test and transport live here.
class MemoryExam22 with _ExamJournal {
  MemoryExam22(this.split, this.board, this.progress,{this.useQwen}) {
    if (!splits.containsKey(split) || !boards.containsKey(board)) {
      throw ArgumentError('未知试卷');
    }
  }
  static const splits = {'dev':'开发集', 'sealed':'封存集'};
  static const boards = {'M01':'短对话', 'M02':'长对话', 'NAT':'自然用记忆'};
  static const revision = 'bf16944da69146644d87984f2772f1256a974354';
  final String split, board;
  final bool? useQwen;
  String get track=>useQwen==null?'legacy':useQwen!?'qwen':'local';
  String get trackPath=>useQwen==null?'':'/original-v1/$track';
  final void Function(String) progress;
  late final _session = MemoryBenchmark(answers:true, progress:progress);
  late Database _log;
  late DeepSeekClient _client;
  late Map _plan;
  String _phase = 'ingest';
  String _stage = '';
  bool _meterFailed = false;
  int _events = 0;
  double _memoryShare = 0;
  // UI-only equivalents. The original cost/score uses its own token counts.
  double livePeak = 0;
  int liveCalls = 0;
  int unknownCache = 0;
  int? liveRecallTokens, liveRecallUnknown;
  bool incompleteUsage = false;
  final results = <BenchmarkReport>[];
  static double peakPrice(int input, int output, int hits) =>
      ((input - hits) * 2 + hits * 0.04 + output * 8) / 1000000;
  int _written = 0;
  int _completed = 0;

  AppDatabase get settings => AppDatabase.instance;
  DeepSeekClient createClient(Future<void> Function(DeepSeekUsageEvent) meter) =>
      DeepSeekClient(retryMalformedJson:true,abortWhen:() async => _session.stopped,
          onUsage:meter, onMissingJsonUsage:_missingUsage);

  void stop() => _session.stopped = true;

  Future<Directory> _root() async => Directory(
    '${(await getApplicationSupportDirectory()).path}/chat-exam-v22/$revision$trackPath/$split/$board');

  Future<BenchmarkReport> _native(String op, [Map fields = const {}]) async {
    final s = await OfficialMemoryExam.channel.invokeMethod<String>('bench22',
        jsonEncode({'op':op, 'split':split, 'board':board, ...fields}));
    return jsonDecode(s!) as BenchmarkReport;
  }

  Future<BenchmarkReport> plan() async {
    final p = await _native('plan');
    if (p['revision'] != revision || (p['items'] as List).isEmpty) {
      throw StateError('题库版本不一致');
    }
    return p;
  }

  static int historySize(List items) {
    final ends = <String,int>{};
    for (final q in items) {
      final person = q['persona'] as String;
      final n = q['cutoff'] as int;
      if (n < (ends[person] ?? 0)) throw StateError('截止轮倒序');
      ends[person] = n;
    }
    return ends.values.fold<int>(0,(n,x)=>n+x);
  }

  Future<Database> _open22(Directory dir) async {
    final db = await _openJournal(dir);
    try {
      await db.transaction((txn) async {
        await txn.execute('CREATE TABLE IF NOT EXISTS usage22('
            'phase TEXT,lane TEXT,provider TEXT,model_hash TEXT,'
            'input INTEGER,output INTEGER,estimate REAL,memory INTEGER,cache_hit INTEGER)');
        final columns = await txn.rawQuery('PRAGMA table_info(usage22)');
        if (!columns.any((col) => col['name']=='cache_hit')) {
          // Pre-upgrade rows lack reliable cache splits. Leave them NULL.
          await txn.execute('ALTER TABLE usage22 ADD COLUMN cache_hit INTEGER');
        }
      });
      return db;
    } catch (_) {
      await db.close();
      rethrow;
    }
  }

  Future<BenchmarkReport> status() async {
    final root = await _root();
    if (!await File('${root.path}/journal.sqlite').exists()) return {};
    final db = await _open22(root);
    try {
      final snapshot = await _status(db);
      if (snapshot['done'] != 0) snapshot['items'] = await _itemHistory(db);
      return snapshot;
    } finally {
      await db.close();
    }
  }

  Future<BenchmarkReport> _status(Database db) async {
    final sum = (await db.rawQuery(
        'SELECT COUNT(*) n, SUM(input) ti, SUM(output) ot, SUM(estimate) e, '
        'SUM(cache_hit) hits, COUNT(*) - COUNT(cache_hit) unknown_cache, '
        "SUM(CASE WHEN phase='ingest' THEN input ELSE memory END) mi, "
        "SUM(CASE WHEN phase='ingest' THEN output ELSE 0 END) mo "
        'FROM usage22')).single;
    final state = await get(db,'state');
    final legacyLimit = state == 'limit';
    final peak = peakPrice(sum['ti'] as int? ?? 0, sum['ot'] as int? ?? 0, sum['hits'] as int? ?? 0);
    return {
      'split':split, 'board':board, 'revision':revision,'track':track,
      'recall_tokens':await get(db,'recall_tokens')??0,
      'recall_unknown':await get(db,'recall_unknown')??0,
      'run_id':await get(db,'run_id'), 'state':legacyLimit ? 'paused' : state,
      'stage':await get(db,'stage'), 'error':legacyLimit ? null : await get(db,'error'),
      'done':await count(db,'done'), 'answered':await count(db,'answer'),
      'judged':await count(db,'judge'), 'summary':await get(db,'summary'),
      'turns':(await records(db,'cursor')).fold<int>(0,(n,r)=>n+(r['turn'] as int)),
      'usage':{...sum,'peak_cny':peak}, 'unmetered':await get(db,'missing') == true,
    };
  }

  Future<File> export() async {
    final dir = await _root();
    final db = await _open22(dir);
    try {
      final file = File('${dir.path}/chat-memory-2.2-$track-$split-$board.json.gz');
      final output = file.openWrite();
      final sink = gzip.encoder.startChunkedConversion(output);
      try {
        void write(String s) => sink.add(utf8.encode(s));
        final snapshot = await _status(db);
        snapshot['items'] = await _itemHistory(db);
        write('{"status":${jsonEncode(snapshot)}');
        for (final kind in ['answer','judge','review','usage']) {
          write(',"$kind":[');
          int offset = 0;
          while (true) {
            final rows = kind == 'usage'
              ? await db.query('usage22',orderBy:'rowid',limit:32,offset:offset)
              : await db.query('records',columns:['value'],where:'key LIKE ?',
                  whereArgs:['$kind:%'],orderBy:'key',limit:32,offset:offset);
            if (rows.isEmpty) break;
            for (final r in rows) {
              if (offset++ > 0) write(',');
              if (kind == 'usage') {
                final input = r['input'] as int;
                final hit = r['cache_hit'] as int?;
                // Keep estimate for v2.2 readers. NULL is distinct from a reported zero.
                write(jsonEncode({...r, 'cache_miss':hit == null ? null : input - hit,
                  'peak_cny':peakPrice(input, r['output'] as int, hit ?? 0)}));
              } else if (kind == 'review') {
                final review = jsonDecode(r['value'] as String) as Map;
                write(jsonEncode({...review,
                  if (review['calls'] is List) 'calls':[
                    for (final call in review['calls'] as List) call is Map ? _judgeRecord(call) : call,
                  ],
                }));
              } else {
                write(r['value'] as String);
              }
            }
          }
          write(']');
        }
        write('}');
      } finally {
        sink.close();
        await output.done;
      }
      return file;
    } finally { await db.close(); }
  }

  // The journal belongs to this split and board. No text, request id or key
  // is stored. A later complete receipt may resolve a previously missing one.
  Future<void> recordRecallUsage(Database log, String? requestId, int? tokens) async {
    if (useQwen != true) return;
    final key = requestId == null ? null :
        'recall_receipt:${sha256.convert(utf8.encode(requestId))}';
    try {
      final totals = await log.transaction((txn) async {
        int known = (await get(txn,'recall_tokens') as int?) ?? 0;
        int unknown = (await get(txn,'recall_unknown') as int?) ?? 0;
        final previous = key == null ? null : await get(txn,key) as int?;
        if (previous != null && (previous >= 0 || tokens == null)) return (known,unknown);
        if (tokens == null) {
          unknown++;
        } else {
          known += tokens;
          if (previous == -1 && unknown > 0) unknown--;
        }
        if (key != null) await put(txn,key,tokens ?? -1);
        await put(txn,'recall_tokens',known);
        await put(txn,'recall_unknown',unknown);
        return (known,unknown);
      });
      liveRecallTokens = totals.$1;
      liveRecallUnknown = totals.$2;
    } catch (_) {
      _meterFailed = true;
      throw const RecallFailure('千问检索用量保存失败。');
    }
  }

  Future<void> _meter(DeepSeekUsageEvent event) async {
    final prices = _plan['prices'];
    final amount = (event.inputTokens * (prices['in_per_mtok'] as num) +
        event.outputTokens * (prices['out_per_mtok'] as num)) / 1e6;
    final validCache = event.cacheUsageAvailable && event.cacheHitTokens >= 0 &&
        event.cacheMissTokens >= 0 && event.cacheHitTokens + event.cacheMissTokens == event.inputTokens;
    final hit = validCache ? event.cacheHitTokens : null;
    livePeak += peakPrice(event.inputTokens, event.outputTokens, hit ?? 0);
    liveCalls++;
    if (hit == null) unknownCache++;
    _events++;
    try {
      await _log.insert('usage22',{
        'phase':_phase,'lane':event.lane,'provider':event.provider,
        'model_hash':event.modelHash,'input':event.inputTokens,
        'output':event.outputTokens,'estimate':amount,'cache_hit':hit,
        'memory':_phase=='answer' ? (_memoryShare * event.inputTokens).round() : 0,
      });
    } catch (_) {
      _meterFailed = true;
    }
  }

  void _check() {
    _session._check();
    if (_meterFailed) throw StateError('用量记录失败');
  }

  void _show(String s) {
    _stage = s;
    progress(s);
  }

  Future<void> run({bool fresh=false, int? turnBatch, int? itemBatch}) async {
    if (OfficialMemoryExam.occupied) throw StateError('已有评测正在运行');
    OfficialMemoryExam.occupied = true;
    Database? journal;
    DeepSeekClient? transport;
    var mismatch = false;
    try {
      _plan = await plan();
      final items = _plan['items'] as List;
      historySize(items);
      if ((await SecureConfig.instance.readApiKey() ?? '').trim().isEmpty) {
        throw const _MissingKey();
      }
      final dir = await _root();
      if(useQwen==true) await RecallSettings.connect();
      if (fresh && await dir.exists()) await dir.delete(recursive:true);
      final db = await _open22(dir);
      journal = _log = db;
      if (await get(db,'run_id') == null) await put(db,'run_id',const Uuid().v4());
      await put(db,'state','running');
      await put(db,'error',null);
      final previous = await _status(db);
      livePeak = previous['usage']['peak_cny'] as double;
      liveCalls = previous['usage']['n'] as int;
      unknownCache = previous['usage']['unknown_cache'] as int;
      liveRecallTokens = previous['recall_tokens'] as int;
      liveRecallUnknown = previous['recall_unknown'] as int;
      incompleteUsage = previous['unmetered'] == true;
      results.clear();
      results.addAll(await _itemHistory(db));
      _completed = previous['done'] as int;
      final start = _completed;
      _written = 0;
      _client = transport = createClient(_meter);
      for (final person in ['M01','M02']) {
        final remaining = items.where((q)=>q['persona']==person).toList();
        if (remaining.isEmpty) continue;
        final done = {for (final r in await records(db,'done')) r['id']};
        remaining.removeWhere((q)=>done.contains(q['id']));
        if (remaining.isEmpty) continue;
        final home = Directory('${dir.path}/$person');
        await home.create(recursive:true);
        final index = LocalSemanticIndex(cacheFile:() async=>File('${home.path}/vectors.json'));
        AppDatabase? live;
        try {
          for (final q in remaining) {
            _check();
            if (itemBatch != null && _completed-start >= itemBatch) throw const _Stopped();
            final cutoff = q['cutoff'] as int;
            final id = q['id'] as String;
            final steps = q['steps'] as int;
            final timeline = await _checkedTimeline(q);
            if (!timeline.complete) {
              final base = live ??= await AppDatabase.simulation(databaseFactory,index,directory:home);
              for (final k in ['deepseek_model','model','deepseek_reasoning_effort','reasoning_effort']) {
                final setting = await settings.getSetting(k);
                if (setting!=null) await base.setSetting(k,setting);
              }
              await base.retryFailedPostTurnJobsManually();
              int pos = int.parse(await base.getSetting('bench22_turn') ?? '0');
              if (pos>cutoff) throw StateError('历史超过截止轮');
              if (pos > 0) await base.repairExamThreadClock();
              while (pos<cutoff) {
                _check();
                if (turnBatch!=null && _written>=turnBatch) throw const _Stopped();
                final batch = await _native('history',{'id':id,'start':pos});
                final rows = batch['rows'] as List;
                if (rows.isEmpty) throw StateError('历史中断');
                for (final turn in rows) {
                  _check();
                  if (turnBatch!=null && _written>=turnBatch) throw const _Stopped();
                  if (turn['turn']!=pos+1 || pos>=cutoff) throw StateError('轮次异常');
                  _show('$person · 写入 ${pos+1} / $cutoff 轮 · 已完成 $_completed 题');
                  await _ingest(base,'$person-${pos+1}',turn);
                  pos++;
                  _written++;
                  await base.setSetting('bench22_turn','$pos');
                  await put(db,'cursor:$person',{'turn':pos});
                }
              }
              await index.waitForIndex();
              await base.close();
              live = null;
              await _answer(dir,home,q,index,timeline);
            }
            _check();
            await _judge(id,steps);
            final detail = await _itemReport(db, id, steps);
            await db.transaction((txn) async {
              await put(txn,'item22:$id',detail);
              await put(txn,'done:$id',{'id':id});
            });
            results.add(detail);
            _completed++;
            _show('已完成 $_completed / ${items.length} 题');
            await put(db,'stage',_stage);
          }
        } finally {
          try { await index.waitForIndex(); } finally { await live?.close(); }
        }
      }
      _check();
      await _summarize();
      // A process can exit after durably saving the last answer but before
      // _answer closes its copy. A judging-only resume skips _answer.
      final leftover = Directory('${dir.path}/question');
      if (await leftover.exists()) await leftover.delete(recursive:true);
      await put(db,'state','completed');
    } catch (error) {
      if (journal == null) rethrow;
      mismatch = error is _QuestionMismatch22;
      final pause = mismatch || error is _Stopped || _session.stopped;
      await put(journal,'state',pause?'paused':'error');
      await put(journal,'error',mismatch?'试卷与已保存的答题记录不匹配，已暂停并保留原答案、判分和用量。':pause?null:
          error is RecallFailure?'${error.message} 已保留断点，未混用其他检索结果。':
          error is PlatformException?'原卷校验或判分格式异常，已保留断点':error.runtimeType.toString());
    } finally {
      try {
        transport?.close();
        if (journal!=null) {
          try {
            await put(journal,'stage',_stage);
            if (_meterFailed) await put(journal,'missing',true);
            if (!mismatch && await get(journal,'state')!='completed') await _summarize();
          } finally { await journal.close(); }
        }
      } finally {
        try { await _native('release'); } catch (_) {}
        OfficialMemoryExam.occupied = false;
      }
    }
  }

  Future<void> _ingest(AppDatabase db,String key,Map t) async {
    _phase = 'ingest';
    final time = OfficialMemoryExam.wallClock(t['time'] as String);
    db.setSimulationTime(time);
    final e = MemoryExtractor(db:db,client:_client,desireEngine:DesireEngine(db));
    await e.ingestExamTurn(
      ChatMessage(id:'$key-u',role:'user',content:t['user'] as String,createdAt:time),
      ChatMessage(id:'$key-a',role:'assistant',content:t['assistant'] as String,
          createdAt:time.add(const Duration(milliseconds:1))));
    await e.dailyContinuity.maybeRefresh(now:time);
    await e.memoryMaintenance.maybeRun(at:time);
  }

  // Check paid answers before any replay, even if only judging is left.
  // The SQLite schema can change independently of the original paper.
  Future<_Timeline22> _checkedTimeline(Map q) async {
    final id = q['id'] as String;
    final script = await _native('timeline',{'id':id});
    final steps = script['steps'] as List;
    final tail = script['tail'] as List;
    if (steps.isEmpty || steps.length != q['steps']) throw const _QuestionMismatch22();
    final scope = sha256.convert(utf8.encode(jsonEncode([
      revision, split, board, track, await get(_log,'run_id'), id, q['persona'], q['cutoff'],
      [for (final t in tail) [t['turn'],t['time'],t['user'],t['assistant']]],
      [for (final t in steps) [t['visible'],t['time'],t['user'],t['suffix']]],
    ]))).toString();
    final prefix = 'answer:$id:';
    final saved = Sqflite.firstIntValue(await _log.rawQuery(
        'SELECT COUNT(*) FROM records WHERE substr(key,1,?)=?',[prefix.length,prefix]))!;
    // Judging only begins after every answer was stored. A prior judge or
    // review with an incomplete answer set cannot be reused after a script
    // grew, even for journals that predate the fingerprint.
    if (saved > steps.length || (saved < steps.length &&
        (await get(_log,'judge:$id:0') != null || await get(_log,'review:$id:0') != null))) {
      throw const _QuestionMismatch22();
    }
    for (int k=0;k<saved;k++) {
      final answer = await get(_log,'$prefix$k');
      final turn = steps[k];
      // Legacy journals have no script hash. Check every field they did
      // record, without inventing provenance for an unrecorded tail.
      if (answer is! Map || answer['id']!=id || answer['k']!=k ||
          answer['persona']!=q['persona'] || answer['cutoff']!=q['cutoff'] ||
          answer['visible']!=turn['visible'] || answer['user']!=turn['user'] ||
          answer['now']!=turn['time'] || answer['answer'] is! String ||
          (answer.containsKey('question_scope_v1') && answer['question_scope_v1']!=scope)) {
        throw const _QuestionMismatch22();
      }
    }
    return (tail:tail, steps:steps, scope:scope, complete:saved==steps.length);
  }

  // The scratch database already contains the extracted memories and the
  // durable post-turn queue. Never reconstruct them by replaying paid calls
  // unless this particular question's checkpoint is missing or inconsistent.
  Future<int?> _resumeVisible(AppDatabase probe, String scope, Map q,
      List tail, List steps) async {
    final cutoff = q['cutoff'] as int;
    if (await probe.getSetting('bench22_question_v1') != scope ||
        int.parse(await probe.getSetting('bench22_turn') ?? '0') != cutoff) return null;
    final saved = int.tryParse(await probe.getSetting('bench22_visible') ?? '$cutoff');
    if (saved == null || saved < cutoff || saved >= cutoff + tail.length + steps.length) return null;
    final rows = await (await probe.database).rawQuery(
        'SELECT m.id,m.role,m.content,m.created_at,j.status AS extraction '
        'FROM messages m LEFT JOIN post_turn_jobs j ON j.assistant_message_id=m.id '
        "WHERE m.id GLOB 'tail-*' OR m.id GLOB 'live-*'");
    final actual = {for (final row in rows) row['id']: row};
    // Check even a partially inserted next pair. It can be retried by the
    // existing queue, but only for the same user input and journaled answer.
    for (int n = cutoff+1; n <= saved+1; n++) {
      final k = n-cutoff-tail.length-1;
      final key = k<0 ? 'tail-$n' : 'live-$n';
      final user = actual.remove('$key-u');
      final reply = actual.remove('$key-a');
      if (n > saved && user == null && reply == null) break;
      if (k >= steps.length-1 || user == null ||
          (n <= saved && reply?['extraction'] != 'done')) return null;
      final turn = k<0 ? tail[n-cutoff-1] : steps[k];
      final at = OfficialMemoryExam.wallClock(turn['time'] as String).millisecondsSinceEpoch;
      final answer = k<0 ? turn['assistant'] : (await get(_log,'answer:${q["id"]}:$k'))?['answer'];
      if (answer is! String || user['role']!='user' || user['content']!=turn['user'] ||
          user['created_at']!=at || (reply!=null && (reply['role']!='assistant' ||
          reply['content']!=answer || reply['created_at']!=at+1))) return null;
    }
    return actual.isEmpty ? saved : null;
  }

  // The persistent person database is closed before copying. A paused or
  // interrupted question can retain only its own working copy.
  Future<void> _answer(Directory root,Directory home,Map q,LocalSemanticIndex index,
      _Timeline22 timeline) async {
    final id = q['id'] as String;
    final steps = timeline.steps;
    final tail = timeline.tail;
    final scratch = Directory('${root.path}/question');
    final scope = '${AppDatabase.schemaVersion}:${timeline.scope}';
    // For live scripts a different vector cache also protects the base index.
    final local = board=='NAT' ? LocalSemanticIndex(
        cacheFile:() async=>File('${scratch.path}/vectors.json')) : index;
    final file = File('${scratch.path}/simulation.sqlite');
    AppDatabase? prior;
    int? saved;
    if (await file.exists()) {
      try {
        prior = await AppDatabase.simulation(databaseFactory,local,directory:scratch);
        saved = await _resumeVisible(prior,scope,q,tail,steps);
      } on DatabaseException {
        // A broken working copy must not poison the permanent history.
      } on FormatException {
        // Invalid checkpoint metadata. Rebuild through the usual metered path.
      } finally {
        if (saved == null) await prior?.close();
      }
    }
    final AppDatabase probe;
    if (saved != null) {
      probe = prior!;
    } else {
      if (await scratch.exists()) await scratch.delete(recursive:true);
      await scratch.create();
      await File('${home.path}/simulation.sqlite').copy(file.path);
      probe = await AppDatabase.simulation(databaseFactory,local,directory:scratch);
    }
    var finished = false;
    try {
      int visible = int.parse(await probe.getSetting('bench22_turn') ?? '0');
      if (visible!=q['cutoff']) throw StateError('题目与历史不匹配');
      if (saved == null) {
        await probe.setSetting('bench22_question_v1',scope);
      } else {
        await probe.repairExamThreadClock();
        await probe.retryFailedPostTurnJobsManually();
      }
      final resumeAt = saved ?? visible;
      Future<void> append(String key, Map turn) async {
        if (visible <= resumeAt) return;
        await _ingest(probe,key,turn);
        await probe.setSetting('bench22_visible','$visible');
      }
      for (final t in tail) {
        _check();
        if (t['turn']!=++visible) throw StateError('尾段不连续');
        await append('tail-$visible',t);
      }
      for (int k=0;k<steps.length;k++) {
        _check();
        final t = steps[k] as Map;
        if (t['visible']!=visible) throw StateError('历史可见范围异常');
        final key='answer:$id:$k';
        var answer = await get(_log,key);
        if (answer==null) {
          _phase='ingest';
          _show('$id · 作答 ${k+1} / ${steps.length}');
          final at=OfficialMemoryExam.wallClock(t['time'] as String);
          probe.setSimulationTime(at);
          await MemoryMaintenanceEngine(probe).maybeRun(at:at);
          final text=t['user'] as String;
          final recent=await probe.recentMessagesForPrompt(limit:12);
          final user=ChatMessage(id:'q-$id-$k',role:'user',content:text,createdAt:at);
          await local.search(text,await probe.listMemories());
          await local.waitForIndex();
          final built=await PromptBuilder(probe).buildChatPrompt(latestUserText:text,
            originalRequest:useQwen==null?null:OriginalRequest.exam(qwen:useQwen!,
              cachePath:'${home.path}/original-v1.sqlite',check:_check,show:_show,
              onUsage:useQwen! ? (id,tokens)=>recordRecallUsage(_log,id,tokens) : null),
            recent:[...recent,user],desire:await probe.loadDesire(),
            thoughts:await probe.currentThoughtsForPresentation(limit:6),
            now:at,nsfwActive:false,nsfwReferenceActive:false);
          final messages=[for (final message in built.messages) Map<String,Object?>.of(message)];
          if (messages.last['role']!='user') throw StateError('缺少答题消息');
          final suffix=t['suffix'] as String? ?? '\n\n【现在】${t["time"]}\n用户：$text';
          messages.last['content']=suffix.trimLeft();
          _check();
          final contextLength = messages.take(messages.length-1).fold<int>(0,
              (n,m)=>n+(m['content']?.toString().runes.length ?? 0));
          _memoryShare=contextLength/(contextLength+suffix.runes.length);
          _phase='answer';
          final before=_events;
          final reply=await _firstReply(messages);
          if (_events==before) await _missingUsage();
          final trace=built.recallTrace?.snapshot(messages,'exam');
          answer={'id':id,'k':k,'persona':q['persona'],'cutoff':q['cutoff'],
            'question_scope_v1':timeline.scope,
            'visible':visible,'user':text,'now':t['time'],'answer':reply['text'],
            'model':reply['model'],'provider':reply['provider'],'fallback':reply['fallback'],
            'trace':trace,'semantic_index':local.status};
          await put(_log,key,answer);
        }
        if (k+1<steps.length) {
          _check();
          visible++;
          await append('live-$visible',{...t,'assistant':answer['answer']});
        }
      }
      finished = true;
    } finally {
      try { await local.waitForIndex(); } finally { await probe.close(); }
      if (finished) await scratch.delete(recursive:true);
    }
  }

  Future<void> _missingUsage() async {
    incompleteUsage = true;
    try { await put(_log,'missing',true); } catch (_) { _meterFailed = true; }
  }

  // No FinalReplyRoute here: even a disabled second channel would try the third.
  Future<BenchmarkReport> _firstReply(List<Map<String,Object?>> messages) async {
    final profile = await SecureConfig.instance.readFirstProfile();
    final model = await FirstChannelModel.read(settings);
    final session = FirstChannelSession();
    final buffer = StringBuffer();
    var terminal = false;
    var finish = '';
    _check();
    await for (final part in _client.streamChat(
        apiKey:profile.apiKey, endpoint:profile.endpoint, requestProvider:ChatApiProvider.deepSeek,
        model:model, effort:await FirstChannelModel.readEffort(settings), thinking:false,
        messages:messages, firstChannelSession:session, useLatestUsageReport:true,
        usageLane:'memory_benchmark_reply')) {
      _check();
      buffer.write(part.content);
      terminal = terminal || part.done || part.finishReason != null;
      finish = part.finishReason ?? finish;
    }
    final text = buffer.toString().trim();
    final failure = FinalReplyFailurePolicy.incompleteResponseFailure(
        sawTerminalSignal:terminal,finishReason:finish,content:text);
    if (failure != null) throw failure;
    if (text.isEmpty) throw StateError('评测作答未完成');
    return {'text':text,..._firstRoute(session)};
  }

  // Source identifiers only. Never supply the questions' reference evidence to the writer.
  static List<int>? sourceTurns(Object? entries, String person) {
    if (entries is! List) return null;
    final turns = <int>{};
    for (final row in entries.whereType<Map>()) {
      if(row['status']=='absent_from_final_request') continue;
      final sources = row['source_turn'];
      if (sources is! List) continue;
      for (final source in sources.whereType<Map>()) {
        final parts = source['message_id']?.toString().split('-');
        if (parts == null || parts.length != 3 || parts.first != person ||
            (parts.last != 'u' && parts.last != 'a')) continue;
        final n = int.tryParse(parts[1]);
        if (n != null && n > 0) turns.add(n);
      }
    }
    return turns.toList();
  }

  Future<BenchmarkReport> _itemReport(Database db, String id, int steps) async {
    final answer = await get(db,'answer:$id:0') as Map?;
    final trace = answer?['trace'] as Map?;
    final person = answer?['persona'] as String? ?? '';
    final judgments = [for (int k=0; k<steps; k++) await get(db,'judge:$id:$k')];
    final detail = await _native('item_report',{
      'id':id, 'judgments':judgments,
      if (split=='dev' && board!='NAT') ...{
        'ranked':sourceTurns(trace==null?null:[
          ...?trace['ranked_candidates'] as List?,
          ...?trace['original_candidates'] as List?,
        ],person),
        'injected':sourceTurns(trace?['request_sections'],person),
      },
    });
    return {...detail, 'provider':answer?['provider'],
      if(useQwen!=null) 'track':track,
      if(trace?['coverage_version']!=null) 'coverage_version':trace?['coverage_version']};
  }

  // Backfill only completed items, never send a model request or re-run an answer.
  Future<List<BenchmarkReport>> _itemHistory(Database db) async {
    final rows = await db.rawQuery("SELECT value FROM records WHERE key LIKE 'done:%' ORDER BY rowid");
    final saved = {for(final r in await records(db,'item22')) r['id']:r};
    final history = <BenchmarkReport>[];
    for (final row in rows) {
      final id = jsonDecode(row['value'] as String)['id'] as String;
      var detail = saved[id];
      if (detail == null) {
        final prefix = 'judge:$id:';
        final steps = board == 'NAT' ? Sqflite.firstIntValue(await db.rawQuery(
            'SELECT COUNT(*) FROM records WHERE substr(key,1,?)=?',[prefix.length,prefix]))! : 1;
        detail = await _itemReport(db,id,steps);
        await put(db,'item22:$id',detail);
      }
      history.add(detail);
    }
    return history;
  }

  Future<void> _judge(String id,int steps) async {
    final answers=<String>[];
    for(int k=0;k<steps;k++) {
      answers.add((await get(_log,'answer:$id:$k'))['answer'] as String);
      final key='judge:$id:$k';
      if (await get(_log,key)!=null) continue;
      final savedKey='review:$id:$k';
      final saved=await get(_log,savedKey);
      final calls=List<Map>.from(saved?['calls'] as List? ?? const []);
      Future<Map> replay()=>_native('judge',{'id':id,'k':k,'answers':answers,'calls':calls});
      var result=await replay();
      while(result['call']!=null) {
        _check();
        final call=result['call'] as Map;
        _phase='judge';
        _show('$id · 判分 ${k+1} / $steps · ${calls.length+1}');
        final profile=await SecureConfig.instance.readFirstProfile();
        final model=await FirstChannelModel.read(settings);
        final before=_events;
        final route=FirstChannelSession();
        final response=await _client.jsonCompletion(apiKey:profile.apiKey,endpoint:profile.endpoint,
            firstChannelSession:route,
            model:model,thinking:false,maxTokens:call['maxTokens'] as int,
            usageLane:'memory_benchmark_judge',
            messages:[{'role':'user','content':call['prompt']}]);
        if (_events==before) await _missingUsage();
        calls.add({'stamp':call['stamp'],'tag':call['tag'],'response':response,..._firstRoute(route)});
        result=await replay();
        // Never persist a malformed decision as a reusable response.
        await put(_log,savedKey,{'id':id,'k':k,'calls':calls});
      }
      await put(_log,key,result['result']);
    }
  }

  Future<void> _summarize() async {
    final state=await _status(_log);
    final usage=state['usage'] as Map;
    final results=await records(_log,'judge');
    final summary=await _native('summary',{'results':results,'cost':{
      'missing':state['unmetered'] || _meterFailed || usage['n']==0,
      'input':usage['mi']??0,'output':usage['mo']??0}});
    await put(_log,'summary',summary);
  }
}
