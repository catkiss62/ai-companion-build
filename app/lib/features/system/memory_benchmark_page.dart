import 'memory_exam_22_page.dart';
import 'official_memory_exam_page.dart';
import 'dart:convert';
import 'package:flutter/material.dart';
import '../../core/platform/android_bridge.dart';
import 'memory_benchmark.dart';

class MemoryBenchmarkPage extends StatefulWidget {
  const MemoryBenchmarkPage({super.key});
  @override
  State<MemoryBenchmarkPage> createState() => _MemoryBenchmarkPageState();
}

class _MemoryBenchmarkPageState extends State<MemoryBenchmarkPage> {
  static MemoryBenchmark? active;
  bool answers = false;
  bool _reportBusy = false;
  int _reportRevision = 0;
  String step = '';
  BenchmarkReport? report;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final revision = _reportRevision;
    try {
      final file = await MemoryBenchmark.lastReport();
      if (!await file.exists()) return;
      final saved = jsonDecode(await file.readAsString());
      if (mounted && revision == _reportRevision && active == null &&
          saved is Map<String,dynamic>) {
        setState(() => report = saved);
      }
    } catch (_) { /* A new run can replace an unreadable report. */ }
  }

  Future<void> _start() async {
    if (active != null || _reportBusy) return;
    _reportRevision++;
    final run = MemoryBenchmark(answers:answers,
      progress:(value) { if (mounted) setState(()=>step=value); });
    setState(() { active=run; step='准备隔离测试库'; report=null; });
    try {
      final result = await run.run();
      if (mounted) setState(()=>report=result);
    } catch (_) {
      if (mounted) setState(()=>step='无法保存完整报告，请检查设备存储');
    } finally {
      active=null;
      if (mounted) setState((){});
    }
  }

  Future<void> _export() async {
    if (active != null || _reportBusy || report == null) return;
    setState(() => _reportBusy = true);
    try {
      final file = await MemoryBenchmark.lastReport();
      await AndroidBridge.instance.saveDiagnosticReport(sourcePath:file.path,
        suggestedName:'memory_benchmark_${DateTime.now().millisecondsSinceEpoch}.json');
    } catch (_) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('导出失败，请重试')));
    } finally {
      if (mounted) setState(() => _reportBusy = false);
    }
  }

  Future<void> _deleteReport() async {
    if (active != null || _reportBusy || report == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('删除本次模拟报告？'),
        content: const Text('只清除本机的四轮模拟结果。原版评测进度和已导出的文件会保留。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
          TextButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('删除')),
        ],
      ),
    );
    if (!mounted || confirmed != true || active != null || _reportBusy) return;
    _reportRevision++;
    setState(() => _reportBusy = true);
    try {
      final file = await MemoryBenchmark.lastReport();
      if (await file.exists()) await file.delete();
      if (mounted) {
        setState(() {
          report = null;
          step = '';
        });
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('删除失败，请重试')),
        );
      }
    } finally {
      if (mounted) setState(() => _reportBusy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final busy = active != null;
    final locked = busy || _reportBusy;
    final result = report;
    final rows = (result?['rows'] as List? ?? []).whereType<Map>().toList();
    final amount = (result?['known_cny'] as num?)?.toStringAsFixed(5);
    final state = {'completed':'已完成','stopped':'已停止','running':'上次运行中断',
      'missing_key':'需要先配置第一通道 API Key','error':'运行失败，已保留部分结果'}[result?['state']];
    return PopScope(canPop:!locked, child:ListView(padding:const EdgeInsets.all(16),children:[
      ListTile(title:const Text('原版聊天记忆评测 2.2'),
        subtitle:const Text('开发集与封存集 · 短对话、长对话、自然用记忆'),
        trailing:const Icon(Icons.chevron_right),
        onTap:locked?null:()=>Navigator.of(context).push(MaterialPageRoute(builder:(_)=>const MemoryExam22Page()))),
      ListTile(title:const Text('原版聊天记忆评测 1.0'),subtitle:const Text('示例卷 108 题 · 正式卷 714 题'),trailing:const Icon(Icons.chevron_right),
        onTap:locked?null:()=>Navigator.of(context).push(MaterialPageRoute(builder:(_)=>const OfficialMemoryExamPage()))),
      const Divider(),const ListTile(title:Text('小鲸鱼从零模拟'),subtitle:Text('四轮合成对话，检查记忆整理、召回和可选的正文理解。')),
      SwitchListTile(value:answers,onChanged:locked?null:(v)=>setState(()=>answers=v),
        title:const Text('同时测试模型作答'),subtitle:const Text('沿当前正文通道另行请求，报告保留实际回答，可核对是否读错记忆。')),
      FilledButton(onPressed:locked?null:_start,child:const Text('开始四轮模拟')),
      if (busy) ...[const LinearProgressIndicator(),Text(step),
        TextButton(onPressed:active!.stopped?null:()=>setState((){active!.stopped=true;step='正在停止并保存已完成结果';}),child:const Text('停止测试'))],
      if (!busy && result==null && step.isNotEmpty) Text(step),
      if (!busy && result!=null) ...[
        const Divider(),
        Row(children: [
          Expanded(child: Text('小鲸鱼从零模拟 · ${state??'部分结果'}',
              style: Theme.of(context).textTheme.titleMedium)),
          TextButton(onPressed: locked ? null : _deleteReport, child: const Text('删除')),
        ]),
        if (result['metrics'] case final Map metrics)
          Text('小鲸鱼进入上下文的标准片段　${metrics['injected_fragments']} / ${metrics['gold_fragments']}'),
        if (amount!=null) Text('本次已估算金额　¥$amount${(result['unknown_costs']??0)>0?'　另有用量未能计价':''}'),
        if (result['balance_after'] case final String balance) Text('结束时$balance'),
        for (final row in rows) ExpansionTile(title:Text(row['text'] as String),subtitle:Text(row['negative']==true?'无答案对照 · 查看带入资料':
          '入库 ${(row['stored_matches'] as List).length}/${(row['expect'] as List).length}　候选 ${(row['candidate_matches'] as List).length}　进入上下文 ${(row['injected_matches'] as List).length}'),
          children:[Padding(padding:const EdgeInsets.all(12),child:SelectableText([
            if (row['negative']!=true) '标准片段：${(row['expect'] as List).join('、')}',
            row['finding']?.toString() ?? '',
            '候选条数：${row['trace']['ranked_candidate_count']??0}',
            if (row['reply'] case final Map reply) '实际回答：${reply['text']}',
            '逐字命中仅作定位，改写、说话人和新旧进度可在导出报告中复核。',
          ].join('\n')))]),
        OutlinedButton.icon(onPressed:locked?null:_export,icon:const Icon(Icons.file_download_outlined),label:const Text('导出本次测试报告')),
      ]
    ]));
  }
}
