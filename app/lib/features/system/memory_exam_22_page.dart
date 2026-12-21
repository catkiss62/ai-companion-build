import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../../core/platform/android_bridge.dart';
import 'memory_benchmark.dart';
import '../../core/memory/recall_provider.dart';
import '../memory/recall_settings_page.dart';

class MemoryExam22Page extends StatefulWidget {
  const MemoryExam22Page({super.key});
  @override
  State<MemoryExam22Page> createState()=>_MemoryExam22PageState();
}

class _MemoryExam22PageState extends State<MemoryExam22Page> {
  String split='dev', board='M01', batch='ten', stage='';
  String track='local';
  bool legacy=false;
  String _lastTrack='local';
  bool? get cloud=>track=='legacy'?null:track=='qwen';
  bool loading=true, exporting=false, stopping=false, failed=false;
  MemoryExam22? active;
  Map plan={};
  Map<String,Map> reports={};
  bool get busy=>active!=null || loading || exporting;
  Map get report=>reports[board] ?? const {};
  static const batches={'ten':'写入 10 轮','one':'完成下一题','all':'跑完本榜'};
  static const states={'paused':'已暂停','running':'上次中断','error':'需要重试',
    'completed':'已完成'};
  static const groups={'X':'该提时提','Y':'不该提时克制','H':'不确定时说明',
    'Z':'可提可不提','N0':'无关闲聊','legacy':'原有考点','implicit':'暗考','regular':'常规',
    'aggregate':'聚合计数','date_key':'日期检索','due_day':'到期提醒','premise_twin':'真假前提',
    'time_twin':'时间对照','condition_twin':'条件对照','no_due_control':'未到期对照',
    'condition_control':'条件控制'};

  @override
  void initState(){
    super.initState();
    _restoreTrack();
  }

  static const _storage=FlutterSecureStorage(aOptions:AndroidOptions());
  static const _trackKey='exam22_retrieval_track_v1';
  Future<void> _restoreTrack() async {
    try{
      final saved=await _storage.read(key:_trackKey);
      if(saved=='qwen' || saved=='local') track=_lastTrack=saved!;
    }catch(_){}
    if(mounted) await _load();
  }

  Future<void> _chooseTrack(String value) async {
    if(busy) return;
    setState((){track=_lastTrack=value;loading=true;});
    try{await _storage.write(key:_trackKey,value:value);}catch(_){}
    if(mounted) await _load();
  }

  Future<void> _load() async {
    setState((){loading=true;failed=false;});
    try {
      final p=await MemoryExam22(split,board,(_){},useQwen:cloud).plan();
      final old=await MemoryExam22(split,board,(_){}).status();
      final data=<String,Map>{};
      for (final b in MemoryExam22.boards.keys) {
        data[b]=await MemoryExam22(split,b,(_){},useQwen:cloud).status();
      }
      if (mounted) setState((){plan=p;reports=data;legacy=old.isNotEmpty;});
    } catch (_) {
      if (mounted) setState(()=>failed=true);
    } finally {
      if (mounted) setState(()=>loading=false);
    }
  }

  void _message(String text){
    if(mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(text)));
  }

  Future<void> _run(bool fresh) async {
    if (busy || cloud==null) return;
    if(cloud==true){
      try{await RecallSettings.connect();}catch(_){
        _message('请先配置千问识图的百炼北京官方 API Key。');
        return;
      }
      if(!mounted || busy) return;
    }
    final yes=await showDialog<bool>(context:context,builder:(context)=>AlertDialog(
      title:Text('${MemoryExam22.splits[split]} · ${MemoryExam22.boards[board]}'),
      content:SingleChildScrollView(child:Text([
        if(cloud==true) '千问 3.7 将接收合成问题和历史片段，向量与重排单独计费。失败时保留断点，不切到本地成绩。'
        else '本地模型检索原话，不向千问发送评测内容。整理、作答和判分仍会调用第一通道。',
        if (fresh) '仅替换所选检索方式下的本榜进度和报告。',
        if (batch=='ten') '本次最多再写入 10 轮历史。未到出题时间时暂时没有分数。'
        else if (batch=='one') '本次推进到下一题判完。第一题前也可能需要整理数百轮历史。'
        else '将连续运行本榜，可能需要数千次模型调用。建议先分段试跑。',
        '整理、作答和判分均走第一通道。启用 M Plan 时优先使用订阅，必要时回退官方。合成历史、题目和判分材料会按需发送，可能产生费用。无金额自动停止，请留意进度并保持前台运行。',
      ].join('\n\n'))),
      actions:[
        TextButton(onPressed:()=>Navigator.pop(context,false),child:const Text('取消')),
        FilledButton(onPressed:()=>Navigator.pop(context,true),child:Text(fresh?'覆盖并开始':'确认运行')),
      ]));
    if(!mounted || yes!=true || busy) return;
    final run=MemoryExam22(split,board,(s){if(mounted) setState(()=>stage=s);},useQwen:cloud);
    setState((){active=run;stopping=false;stage='核对题库与断点';});
    try {
      await run.run(fresh:fresh,turnBatch:batch=='ten'?10:null,itemBatch:batch=='one'?1:null);
    } catch (_) {
      _message('无法完成评测，请检查第一通道、存储空间和题库。');
    } finally {
      if (mounted) {
        setState(()=>active=null);
        await _load();
      }
    }
  }

  Future<void> _export() async {
    if (busy) return;
    setState(()=>exporting=true);
    try {
      final file=await MemoryExam22(split,board,(_){},useQwen:cloud).export();
      await AndroidBridge.instance.saveDiagnosticReport(sourcePath:file.path,
        suggestedName:'chat-memory-2.2-$track-$split-$board-${DateTime.now().millisecondsSinceEpoch}.json.gz');
    } catch (_) {
      _message('导出报告失败，进度已保留');
    } finally {
      if (mounted) setState(()=>exporting=false);
    }
  }

  Widget _choices(Map<String,String> data,String value,ValueChanged<String> select) =>
    Wrap(spacing:8,children:[for(final e in data.entries) ChoiceChip(
      selected:e.key==value,showCheckmark:false,label:Text(e.value),
      onSelected:busy?null:(v){if(v) select(e.key);})]);

  String numText(dynamic n)=>n is num?n.toStringAsFixed(1):'—';

  Widget _bar(String label,num score) => Padding(
    padding:const EdgeInsets.symmetric(vertical:5),
    child:Column(children:[
      Row(children:[Expanded(child:Text(label)),Text('${numText(score)}%')]),
      const SizedBox(height:5),
      LinearProgressIndicator(value:(score/100).clamp(0.0,1.0).toDouble(),minHeight:6,
          borderRadius:BorderRadius.circular(6)),
    ]));

  num? _weighted(String field) {
    double sum=0;
    for(final b in MemoryExam22.boards.keys) {
      final s=reports[b]?['summary'];
      if (reports[b]?['state']!='completed' || s?[field] is! num) return null;
      sum+=(s[field] as num).toDouble()*(s['weight'] as num);
    }
    return sum;
  }

  List<Widget> _scores(Map s) {
    final ci=s['ci'];
    final categories=(s['by_class']??s['by_type']??{}) as Map;
    return [
      const Divider(height:28),
      if(s['complete']==true) ...[
        Text('本榜 A   ${numText(s["A"])} 分',style:Theme.of(context).textTheme.titleLarge),
        if (ci is List) Text('95% 区间  ${numText(ci[0])} – ${numText(ci[1])}'),
        if(s['S_est']!=null) Text('本机估算 S  ${numText(s["S_est"])} 分'),
      ] else const Text('阶段结果 · 完成本榜后计算 A 分与置信区间'),
      if (s['n_units']!=null) Text('已计分 ${s["n_units"]} 个单元，其中 ${s["n_pairs"]} 组成对题'),
      for(final e in const {'D':'日常','L':'长期','R_side':'想起侧','P_side':'克制侧',
          'recall_rate':'应提召回','restraint_rate':'克制率','fabrication_rate':'编造率（越低越好）'}.entries)
        if (s[e.key] is num) _bar(e.value,s[e.key] as num),
      if (categories.isNotEmpty) ExpansionTile(tilePadding:EdgeInsets.zero,
        title:const Text('按考点查看'),children:[
          for (final e in categories.entries)
            _bar(groups[e.key]??e.key.toString(),
                (e.value is Map?e.value['pass_pct']:e.value) as num),
        ]),
    ];
  }

  @override
  Widget build(BuildContext context){
    final items=plan['items'] as List? ?? const [];
    final done=report['done'] as int? ?? 0;
    final usage=report['usage'];
    final summary=report['summary'];
    final total=_weighted('A'), estimate=_weighted('S_est');
    final ended=report['state']=='completed';
    final rows=active?.results ?? (report['items'] as List? ?? const []);
    final calls=active?.liveCalls ?? usage?['n'] ?? 0;
    final peak=active?.livePeak ?? usage?['peak_cny'] ?? 0.0;
    final unknown=active?.unknownCache ?? usage?['unknown_cache'] ?? 0;
    final recallTokens=active?.liveRecallTokens ?? report['recall_tokens'] ?? 0;
    final recallMissing=active?.liveRecallUnknown ?? report['recall_unknown'] ?? 0;
    return PopScope(canPop:active==null && !exporting,child:Scaffold(
      appBar:AppBar(title:const Text('聊天记忆评测 2.2'),actions:[
        IconButton(tooltip:'日常检索设置',onPressed:busy?null:()=>Navigator.of(context).push(
          MaterialPageRoute<void>(builder:(_)=>const RecallSettingsPage())),icon:const Icon(Icons.tune)),
      ]),
      body:SafeArea(child:ListView(padding:const EdgeInsets.fromLTRB(18,6,18,32),children:[
        _choices(const {'qwen':'千问 3.7','local':'本地小模型'},track,_chooseTrack),
        if(legacy || cloud==null)
          Align(alignment:Alignment.centerLeft,child:TextButton(onPressed:busy?null:(){
            track=cloud==null?_lastTrack:'legacy';_load();
          },child:Text(cloud==null?'返回上次检索方式':'查看升级前记录'))),
        Text(cloud==null?'升级前记录 · 仅供查看和导出':cloud==true?
          '千问向量和重排 · 独立进度，失败时可重试':'本地 BGE 向量 · 独立进度，作答和判分仍用第一通道',
          style:Theme.of(context).textTheme.bodySmall),
        const Divider(height:22),
        _choices(MemoryExam22.splits,split,(v){split=v;if(cloud==null)track=_lastTrack;_load();}),
        _choices(MemoryExam22.boards,board,(v){board=v;if(cloud==null)track=_lastTrack;_load();}),
        const SizedBox(height:12),
        if(loading) const LinearProgressIndicator()
        else if(failed) ...[
          const Text('题库或进度读取失败，未发起模型请求。'),
          OutlinedButton(onPressed:_load,child:const Text('重新读取')),
        ] else ...[
          Text('${items.length} 题 · ${MemoryExam22.historySize(items)} 轮历史',
              style:Theme.of(context).textTheme.titleMedium),
          Text(board=='NAT'?'看她什么时候该想起、什么时候该克制。多轮题接着现场回答继续聊，题后回退。'
              :'用${board=="M01"?"短":"长"}对话历史考日常与长期记忆。成对题两题都答对才通过。'),
          const SizedBox(height:14),
          if(total!=null) Text('三榜加权 A  ${numText(total)} 分${estimate==null?"":"  ·  估算 S  ${numText(estimate)} 分"}',
            style:Theme.of(context).textTheme.titleMedium),
          if(active==null && report.isNotEmpty) ...[
            Text('${states[report["state"]]??"准备中"} · 已完成 $done / ${items.length} 题'),
            Text('已写入 ${report["turns"]} 轮 · 回答 ${report["answered"]} 次 · 判分 ${report["judged"]} 次'),
            if(report['error']!=null) Text('${report["error"]}'),
          ],
          if(calls>0)
            Text('已统计 $calls 次用量 · 高峰参考价 ¥${peak.toStringAsFixed(4)}'),
          if(cloud==true)
            Text('千问检索另计 · 已记录 $recallTokens tokens，约 ¥${(recallTokens*0.0000005).toStringAsFixed(4)}（仅含已报告用量）',
              style:Theme.of(context).textTheme.bodySmall),
          if(cloud==true && recallMissing>0)
            Text('千问有 $recallMissing 批未报告用量，费用估算不完整。',
              style:Theme.of(context).textTheme.bodySmall),
          if(unknown>0) Text('$unknown 次缺少缓存明细，按普通输入估算。',style:Theme.of(context).textTheme.bodySmall),
          if(active?.incompleteUsage ?? (report['unmetered']==true))
            const Text('部分调用没有用量信息，费用统计不完整。'),
          if(active!=null) ...[
            const LinearProgressIndicator(),Text(stage),
            OutlinedButton(onPressed:stopping?null:(){
              setState(()=>stopping=true);active?.stop();
            },child:Text(stopping?'正在保存进度…':'暂停并保存')),
          ] else ...[
            if(!ended && cloud!=null) ...[
              _choices(batches,batch,(v)=>setState(()=>batch=v)),
              FilledButton(onPressed:busy?null:()=>_run(false),
                child:Text(report.isEmpty?'开始本榜':'继续本榜')),
            ],
            if(report.isNotEmpty) ...[
              OutlinedButton(onPressed:busy?null:_export,child:Text(exporting?'导出中…':'导出本榜报告与逐题证据')),
              if(cloud!=null) TextButton(onPressed:busy?null:()=>_run(true),child:const Text('重新开始本榜')),
            ],
          ],
          if(rows.isNotEmpty) Exam22Results(rows:rows, natural:board=='NAT',
              evidence:split=='dev' && board!='NAT', key:ValueKey('$track/$split/$board')),
          if(active==null && summary is Map && done>0) ..._scores(summary),
          const Divider(height:28),
          const Text('每榜独立保存，不写入日常聊天。短、长、自然权重为 25%、25%、50%。同一套三榜完成后显示总分。'),
          const SizedBox(height:8),
          const Text('按 DeepSeek Flash 高峰价折算所有已报告用量。每百万 Token 输入 ¥2、缓存命中 ¥0.04、输出 ¥8。实际扣费以服务商为准。原版评分与封存集 S 估算保持不变。'),
          const SizedBox(height:8),
          const Text('Ornn8/chat-memory-benchmark · 2.2 · bf16944 · MIT'),
        ],
      ]))));
  }
}

/// Compact, paginated local results. The page always starts on the newest item.
class Exam22Results extends StatefulWidget {
  const Exam22Results({super.key,required this.rows,required this.natural,required this.evidence});
  final List rows;
  final bool natural, evidence;

  @override
  State<Exam22Results> createState() => _Exam22ResultsState();
}

class _Exam22ResultsState extends State<Exam22Results> {
  int page = 0;
  static const size = 6;

  @override
  Widget build(BuildContext context) {
    final rows = widget.rows;
    final n = rows.length;
    if (n == 0) return const SizedBox.shrink();
    final current = page * size >= n ? 0 : page;
    final end = n - current * size;
    final passed = rows.where((r) => r['pass']==true).length;
    final tagged = rows.where((r)=>r['injected'] is int && r['expected'] is int);
    final hits = tagged.fold<int>(0,(a,r)=>a+(r['injected'] as int));
    final expected = tagged.fold<int>(0,(a,r)=>a+(r['expected'] as int));
    final scheme = Theme.of(context).colorScheme;
    final accent = Theme.of(context).textTheme.titleSmall?.copyWith(color:scheme.primary);
    final showEvidence = widget.evidence;
    return Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
      const Divider(height:24),
      Text(widget.natural ? '逐题记录 · 已完成 $n 题' :
          '逐题正确 $passed/$n · ${(100*passed/n).toStringAsFixed(1)}%',style:accent),
      if(showEvidence && expected>0)
        Text('证据覆盖 $hits/$expected · ${(100*hits/expected).toStringAsFixed(1)}%',
          style:Theme.of(context).textTheme.bodyMedium),
      if(rows.any((r)=>r['provider']=='third_channel' || r['provider']=='gemini_relay'))
        const Text('包含升级前的正文通道作答。'),
      const SizedBox(height:8),
      Row(children:[
        const Expanded(child:Text('题号')),
        if(showEvidence) const Expanded(child:Text('证据覆盖',textAlign:TextAlign.end)),
        Expanded(child:Text(widget.natural?'得分':'作答',textAlign:TextAlign.end)),
      ]),
      for(int i=end-1;i>=0 && i>=end-size;i--)
        _row(rows[i] as Map,i+1,scheme),
      if(n>size) Row(mainAxisAlignment:MainAxisAlignment.end,children:[
        IconButton(tooltip:'较新记录',onPressed:current==0?null:()=>setState(()=>page=current-1),
            icon:const Icon(Icons.chevron_left)),
        Text('${current+1} / ${(n/size).ceil()}'),
        IconButton(tooltip:'较早记录',onPressed:end<=size?null:()=>setState(()=>page=current+1),
            icon:const Icon(Icons.chevron_right)),
      ]),
      if(showEvidence) Text('按实际带入的记忆来源轮次统计。— 表示没有标注或记录，未计入覆盖率。',
          style:Theme.of(context).textTheme.bodySmall),
    ]);
  }

  Widget _row(Map row,int number,ColorScheme scheme) {
    final correct=row['pass']==true;
    final score=row['score'];
    final hit=row['injected'];
    return Padding(padding:const EdgeInsets.symmetric(vertical:5),child:Row(children:[
      Expanded(child:Text('第 $number 题')),
      if(widget.evidence) Expanded(child:Text(hit is int?'$hit/${row["expected"]}':'—',
          textAlign:TextAlign.end)),
      Expanded(child:Align(alignment:Alignment.centerRight,child:widget.natural
          ? Text(score is num?'${(score*100).toStringAsFixed(1)}%':'—')
          : Icon(correct?Icons.check_circle_outline:Icons.cancel_outlined,size:20,
              semanticLabel:correct?'答对':'答错',color:correct?Colors.green:scheme.error))),
    ]));
  }
}
