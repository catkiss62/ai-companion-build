import 'package:flutter/material.dart';
import '../../core/platform/android_bridge.dart';
import 'memory_benchmark.dart';

class MemoryExam22Page extends StatefulWidget {
  const MemoryExam22Page({super.key});
  @override
  State<MemoryExam22Page> createState()=>_MemoryExam22PageState();
}

class _MemoryExam22PageState extends State<MemoryExam22Page> {
  String split='dev', board='M01', batch='ten', stage='';
  bool loading=true, exporting=false, stopping=false, failed=false;
  MemoryExam22? active;
  Map plan={};
  Map<String,Map> reports={};
  bool get busy=>active!=null || loading || exporting;
  Map get report=>reports[board] ?? const {};
  static const batches={'ten':'写入 10 轮','one':'完成下一题','all':'跑完本榜'};
  static const states={'paused':'已暂停','running':'上次中断','error':'需要重试',
    'limit':'达到用量上限','completed':'已完成'};
  static const groups={'X':'该提时提','Y':'不该提时克制','H':'不确定时说明',
    'Z':'可提可不提','N0':'无关闲聊','legacy':'原有考点','implicit':'暗考','regular':'常规',
    'aggregate':'聚合计数','date_key':'日期检索','due_day':'到期提醒','premise_twin':'真假前提',
    'time_twin':'时间对照','condition_twin':'条件对照','no_due_control':'未到期对照',
    'condition_control':'条件控制'};

  @override
  void initState(){
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState((){loading=true;failed=false;});
    try {
      final p=await MemoryExam22(split,board,(_){}).plan();
      final data=<String,Map>{};
      for (final b in MemoryExam22.boards.keys) {
        data[b]=await MemoryExam22(split,b,(_){}).status();
      }
      if (mounted) setState((){plan=p;reports=data;});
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
    if (busy) return;
    final yes=await showDialog<bool>(context:context,builder:(context)=>AlertDialog(
      title:Text('${MemoryExam22.splits[split]} · ${MemoryExam22.boards[board]}'),
      content:SingleChildScrollView(child:Text([
        if (fresh) '本榜已有进度和报告会被替换，其他榜保留。',
        if (batch=='ten') '本次最多再写入 10 轮历史。未到出题时间时暂时没有分数。'
        else if (batch=='one') '本次推进到下一题判完。第一题前也可能需要整理数百轮历史。'
        else '将连续运行本榜，可能需要数千次模型调用。建议先分段试跑。',
        '整理和判分走第一通道，作答走当前正文通道。合成历史、题目和判分材料会按需发给对应模型，可能消耗订阅或产生实际费用。请保持前台运行。',
      ].join('\n\n'))),
      actions:[
        TextButton(onPressed:()=>Navigator.pop(context,false),child:const Text('取消')),
        FilledButton(onPressed:()=>Navigator.pop(context,true),child:Text(fresh?'覆盖并开始':'确认运行')),
      ]));
    if(!mounted || yes!=true || busy) return;
    final run=MemoryExam22(split,board,(s){if(mounted) setState(()=>stage=s);});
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
      final file=await MemoryExam22(split,board,(_){}).export();
      await AndroidBridge.instance.saveDiagnosticReport(sourcePath:file.path,
        suggestedName:'chat-memory-2.2-$split-$board-${DateTime.now().millisecondsSinceEpoch}.json.gz');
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
    final ended=report['state']=='completed' || report['state']=='limit';
    return PopScope(canPop:active==null && !exporting,child:Scaffold(
      appBar:AppBar(title:const Text('聊天记忆评测 2.2')),
      body:SafeArea(child:ListView(padding:const EdgeInsets.fromLTRB(18,6,18,32),children:[
        _choices(MemoryExam22.splits,split,(v){split=v;_load();}),
        _choices(MemoryExam22.boards,board,(v){board=v;_load();}),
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
          if(report.isNotEmpty) ...[
            Text('${states[report["state"]]??"准备中"} · 已完成 $done / ${items.length} 题'),
            Text('已写入 ${report["turns"]} 轮 · 回答 ${report["answered"]} 次 · 判分 ${report["judged"]} 次'),
            Text('已统计 ${usage["n"]} 次用量 · 参考价 ¥${(usage["e"] as num? ?? 0).toStringAsFixed(4)}'),
            if(report['unmetered']==true) const Text('部分调用没有用量信息，费用统计不完整。'),
            if(report['error']!=null) Text('${report["error"]}'),
          ],
          if(active!=null) ...[
            const LinearProgressIndicator(),Text(stage),
            OutlinedButton(onPressed:stopping?null:(){
              setState(()=>stopping=true);active?.stop();
            },child:Text(stopping?'正在保存进度…':'暂停并保存')),
          ] else ...[
            if(!ended) ...[
              _choices(batches,batch,(v)=>setState(()=>batch=v)),
              FilledButton(onPressed:busy?null:()=>_run(false),
                child:Text(report.isEmpty?'开始本榜':'继续本榜')),
            ],
            if(report.isNotEmpty) ...[
              OutlinedButton(onPressed:busy?null:_export,child:Text(exporting?'导出中…':'导出本榜报告与逐题证据')),
              TextButton(onPressed:busy?null:()=>_run(true),child:const Text('重新开始本榜')),
            ],
          ],
          if(summary is Map && done>0) ..._scores(summary),
          const Divider(height:28),
          const Text('每榜独立保存，不写入日常聊天。短、长、自然权重为 25%、25%、50%。同一套三榜完成后显示总分。'),
          const SizedBox(height:8),
          const Text('本机自测 · 模型与计量环境可能不同于比赛。按上游 Flash 价折算已报告的用量，每榜估算达到 ¥50 时停止，实际扣费以服务商为准。封存集用量齐全时另列 S 估算。'),
          const SizedBox(height:8),
          const Text('Ornn8/chat-memory-benchmark · 2.2 · bf16944 · MIT'),
        ],
      ]))));
  }
}
