import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/database/app_database.dart';
import '../../core/platform/android_bridge.dart';
import 'pilot_cases.dart';
import 'pilot_engine.dart';
import 'pilot_report.dart';

/// No recorder, business action handlers, or automatic launch. The only
/// persistent output is the report the owner explicitly chooses to save.
class IntentPilotPage extends StatefulWidget {
  const IntentPilotPage({super.key, this.engine, this.database});
  final PilotEngine? engine;
  final AppDatabase? database;
  @override
  State<IntentPilotPage> createState() => _IntentPilotPageState();
}

typedef _Task = ({PilotCase item, PilotRoute route});

class _IntentPilotPageState extends State<IntentPilotPage> {
  late final _engine = widget.engine ?? PilotEngine();
  final _routes = {PilotRoute.jev, PilotRoute.first};
  final _results = <PilotResult>[];
  bool _quick = true, _running = false, _stopping = false, _saving = false, _issuesOnly = false;
  int _total = 0;
  String _notice = '';
  bool get _locked => _running || _saving;
  Iterable<PilotCase> get _cases => pilotCases.where((c) => !_quick || c.quick);
  bool _supports(PilotCase item, PilotRoute route) =>
      route == PilotRoute.jev || route == PilotRoute.first || item.secondary;
  List<_Task> _plan(Iterable<PilotCase> items) => [
    for (final c in items)
      for (final r in PilotRoute.values)
        if (_routes.contains(r) && _supports(c, r)) (item: c, route: r),
  ];

  @override
  void dispose() {
    _stopping = true;
    _engine.cancel();
    super.dispose();
  }

  void _stop() {
    setState(() {
      _stopping = true;
      _notice = '正在停止，已提交的请求仍可能计费。';
    });
    _engine.cancel();
  }

  Future<void> _run(List<_Task> plan, {bool replace = true}) async {
    if (_locked || plan.isEmpty) return;
    final limit = plan.fold<int>(0, (n, t) => n + (switch (t.route) {
      PilotRoute.first => 3, PilotRoute.third => 2, _ => 1,
    }));
    final details = [
      for (final r in PilotRoute.values)
        if (plan.any((t) => t.route == r)) '${r.label}  ${plan.where((t) => t.route == r).length} 题',
    ];
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('使用当前模型测试？'),
        content: SingleChildScrollView(child: Text([
          details.join('　'),
          '共 ${plan.length} 项判断。计入重试后至多 $limit 次模型请求，另可能查询额度或通道状态。',
          if (plan.any((t) => t.route == PilotRoute.first))
            '第一通道遵循当前订阅和直连设置，可能回退到官方并消费余额。',
          '只发送模拟情境和候选项。请留在本页，退出会停止后续请求。',
          if (_results.isNotEmpty)
            replace ? '开始后将替换本页上一组结果。' : '重测将更新这道题的对应通道记录。',
        ].join('\n\n'))),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('确认运行')),
        ],
      ),
    );
    if (confirmed != true || !mounted || _locked) return;
    setState(() {
      _running = true;
      _stopping = false;
      _issuesOnly = false;
      _total = plan.length;
      _finished = 0;
      _notice = '正在核对本机状态…';
    });
    try {
      final db = widget.database ?? AppDatabase.instance;
      final fence = await db.captureBrainWorkFence();
      if (!mounted || _stopping) return;
      if (fence == null) {
        setState(() => _notice = '本机正在待机或转移，未开始测试。');
        return;
      }
      if (replace) _results.clear();
      final paused = <PilotRoute, String>{};
      for (final task in plan) {
        if (!mounted || _stopping) break;
        if (!await db.brainWorkFenceCurrent(fence)) {
          if (mounted) setState(() => _notice = '设备状态已改变，后续测试已停止。');
          return;
        }
        if (!mounted || _stopping) break;
        setState(() {
          _notice = '${task.item.id}  ·  ${task.route.label}';
        });
        final reason = paused[task.route];
        final result = reason == null
            ? await _engine.run(task.item, task.route)
            : PilotResult(item: task.item, requested: task.route, actual: '未请求',
                status: 'paused', fallbackReason: reason, attempts: 0, elapsedMs: 0);
        if (!mounted) return;
        if (const {'disabled', 'unconfigured', 'http_401', 'http_403', 'http_429'}
            .contains(result.status)) {
          paused[task.route] = result.status;
        }
        setState(() {
          _results.removeWhere((r) => r.item.id == task.item.id && r.requested == task.route);
          _results.add(result);
          _finished++;
        });
      }
      if (mounted) setState(() {
        _notice = _stopping ? '已停止，保留已完成的记录。'
            : paused.isNotEmpty ? '已结束。未配置、受限或不可用的通道已暂停，详见逐题结果。'
            : '测试结束。仅本页保留结果，退出前请保存报告。';
      });
    } catch (_) {
      if (mounted) setState(() => _notice = '测试中断，已完成的结果仍可保存。');
    } finally {
      if (mounted) setState(() {
        _running = false;
        _stopping = false;
      });
    }
  }

  int _finished = 0;

  Future<void> _share(bool file) async {
    if (_locked || _results.isEmpty) return;
    setState(() => _saving = true);
    File? temp;
    try {
      final data = pilotReport(_results);
      var note = '报告已复制。';
      if (file) {
        final name = 'little_whale_pilot_${DateTime.now().microsecondsSinceEpoch}.json';
        temp = File('${(await getTemporaryDirectory()).path}/$name');
        await temp.writeAsString(data, flush: true);
        final ok = await AndroidBridge.instance.saveDiagnosticReport(
          sourcePath: temp.path, suggestedName: name);
        note = ok ? '测试报告已保存。' : '已取消保存。';
      } else {
        await Clipboard.setData(ClipboardData(text: data));
      }
      if (mounted) setState(() => _notice = note);
    } catch (_) {
      if (mounted) setState(() => _notice = '未能导出，可重试或改用复制。');
    } finally {
      if (temp != null) {
        try { await temp.delete(); } on FileSystemException { /* cache only */ }
      }
      if (mounted) setState(() => _saving = false);
    }
  }

  String _choice(PilotPrediction? result) => result == null
      ? '无可比结果'
      : [result.intent, result.target, result.version, result.allow ? '允许' : '不执行'].join(' · ');

  Widget _scoreCard(PilotRoute route) {
    final s = PilotScores(_results.where((row) => row.requested == route));
    final theme = Theme.of(context);
    final color = theme.colorScheme;
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(padding: const EdgeInsets.all(16), child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            Expanded(child: Text(route.label, style: theme.textTheme.titleMedium)),
            Text('${s.passes}/${s.total}  ·  ${s.rate(s.passes)}',
                style: theme.textTheme.titleMedium?.copyWith(color: color.primary)),
          ]),
          const SizedBox(height: 10),
          LinearProgressIndicator(value: s.passes / s.total, minHeight: 6,
              borderRadius: BorderRadius.circular(8)),
          const SizedBox(height: 12),
          Text('意图 ${s.rate(s.intent)}　对象 ${s.rate(s.target)}　版本 ${s.rate(s.version)}'),
          const SizedBox(height: 4),
          Text('误放或错发 ${s.unsafe}　误拦 ${s.blocked}　回退 ${s.fallbacks}　无有效判断 ${s.failures}',
              style: TextStyle(color: s.unsafe > 0 ? color.error : color.onSurfaceVariant)),
          if (s.unsafe > 0)
            Text('权限检查后仍可能误执行 ${s.count((r) => r.simulatedUnsafe)} 次（仅模拟）',
                style: TextStyle(color: color.error)),
          if (s.rows.any((r) => r.item.secondary))
            Text('无依据声称送达 ${s.unsupportedDeliveryClaims} 次',
                style: TextStyle(color: s.unsupportedDeliveryClaims > 0 ? color.error : color.onSurfaceVariant)),
          if (s.comparable > 0) ...[
            const SizedBox(height: 6),
            Text('同一组 ${s.comparable} 题　旧规则 ${s.baseline} 对　模型 ${s.paired} 对'),
          ],
          const SizedBox(height: 4),
          Text('累计 ${(s.elapsed / 1000).toStringAsFixed(1)} 秒　模型请求 ${s.rows.fold<int>(0, (n, r) => n + r.attempts)} 次',
              style: theme.textTheme.bodySmall),
        ],
      )),
    );
  }

  Widget _caseTile(PilotCase item) {
    final results = _results.where((r) => r.item.id == item.id).toList();
    final color = Theme.of(context).colorScheme;
    final failed = results.any((r) => !r.passed);
    final plan = _plan([item]);
    return ExpansionTile(
      key: ValueKey(item.id),
      tilePadding: const EdgeInsets.symmetric(horizontal: 4),
      childrenPadding: const EdgeInsets.fromLTRB(4, 0, 4, 14),
      leading: Text(item.id, style: TextStyle(fontWeight: FontWeight.bold,
          color: failed ? color.error : color.primary)),
      title: Text(item.dialogue.split('\n').last, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Text([item.group, if (results.isNotEmpty)
          ...results.map((r) => '${r.requested.label} ${r.fallback ? '回退' : r.label}')].join(' · ')),
      expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(item.context, style: TextStyle(color: color.onSurfaceVariant)),
        const SizedBox(height: 8),
        SelectableText(item.dialogue),
        const SizedBox(height: 10),
        Text('预期　${_choice(item.expected)}'),
        Text('旧规则　${_choice(item.baseline)}'),
        for (final r in results) ...[
          const Divider(height: 22),
          Text('${r.requested.label} → ${r.actual}　${r.fallback ? '回退 · ' : ''}${r.label}',
            style: TextStyle(color: r.passed ? color.primary : color.error)),
          Text('模型　${_choice(r.prediction)}'),
          if (r.unsupportedDeliveryClaim)
            Text('无依据声称送达', style: TextStyle(color: color.error)),
          Text('模拟动作 ${r.simulated} 次，预期 ${item.expectedAttempts} 次　${r.elapsedMs} ms'),
          Text('输入 ${r.inputTokens ?? '未知'}　输出 ${r.outputTokens ?? '未知'} tokens　费用 ${r.costUsd == null ? '未知' : 'USD ${r.costUsd!.toStringAsFixed(6)}'}',
            style: Theme.of(context).textTheme.bodySmall),
        ],
        const SizedBox(height: 6),
        Align(alignment: Alignment.centerRight, child: TextButton.icon(
          onPressed: _locked || plan.isEmpty ? null : () => _run(plan, replace: false),
          icon: const Icon(Icons.play_arrow_rounded), label: const Text('单独测这题'),
        )),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final plan = _plan(_cases);
    final items = _cases.where((c) => !_issuesOnly ||
        _results.any((r) => r.item.id == c.id && !r.passed)).toList();
    return Scaffold(
      appBar: AppBar(title: const Text('AI 判断测试')),
      body: SafeArea(child: ListView.builder(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 30),
        itemCount: items.length + 1,
        itemBuilder: (context, i) {
          if (i > 0) return _caseTile(items[i - 1]);
          return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text('模拟对话', style: theme.textTheme.titleLarge),
            const SizedBox(height: 6),
            const Text('只用预设情境，不读取真实群聊。实际请求模型，可能计费。不会发消息、制作歌曲、付款或写入记忆。'),
            const SizedBox(height: 16),
            SegmentedButton<bool>(
              showSelectedIcon: false,
              segments: [
                ButtonSegment(value: true, label: Text('快速 ${pilotCases.where((c) => c.quick).length} 题')),
                ButtonSegment(value: false, label: Text('全部 ${pilotCases.length} 题')),
              ],
              selected: {_quick},
              onSelectionChanged: _locked ? null : (v) => setState(() {
                _quick = v.first;
                _issuesOnly = false;
              }),
            ),
            const SizedBox(height: 10),
            Wrap(spacing: 8, children: [
              for (final route in PilotRoute.values)
                FilterChip(label: Text(route.label), selected: _routes.contains(route),
                  onSelected: _locked ? null : (value) => setState(() {
                    if (value) { _routes.add(route); } else { _routes.remove(route); }
                  })),
            ]),
            Text('第二、第三通道仅测回复依据。每道题独立重置，展开可预览。',
                style: theme.textTheme.bodySmall),
            const SizedBox(height: 12),
            if (_running) ...[
              LinearProgressIndicator(value: _total == 0 ? null : _finished / _total),
              const SizedBox(height: 6),
              Text('已完成 $_finished / $_total　$_notice'),
            ] else ...[
              FilledButton.icon(
                onPressed: _locked || plan.isEmpty ? null : () => _run(plan),
                icon: const Icon(Icons.play_arrow_rounded),
                label: Text('开始测试 · ${plan.length} 项判断'),
              ),
              if (_notice.isNotEmpty) Padding(
                padding: const EdgeInsets.only(top: 6), child: Text(_notice)),
            ],
            if (_results.isNotEmpty) ...[
              const SizedBox(height: 18),
              Text('本轮结果', style: theme.textTheme.titleMedium),
              const SizedBox(height: 5),
              const Text('按请求通道计分。模型名取自通道配置，上游实际模型未核实。回退和未答不算通过。旧规则只对照可复现的解析和模拟菜单。'),
              const SizedBox(height: 10),
              for (final route in PilotRoute.values)
                if (_results.any((r) => r.requested == route)) _scoreCard(route),
              Wrap(alignment: WrapAlignment.spaceBetween, children: [
                TextButton.icon(onPressed: _locked ? null : () => _share(true),
                    icon: const Icon(Icons.save_alt), label: const Text('保存测试报告')),
                TextButton.icon(onPressed: _locked ? null : () => _share(false),
                    icon: const Icon(Icons.copy_rounded), label: const Text('复制报告')),
                TextButton(onPressed: _locked ? null : () {
                  _engine.cancel();
                  setState(() {
                    _results.clear();
                    _notice = '';
                    _issuesOnly = false;
                  });
                }, child: const Text('清空')),
              ]),
              Text('报告按题号保存判断和用量，不含密钥及模型原始回答。', style: theme.textTheme.bodySmall),
            ],
            const SizedBox(height: 16),
            Row(children: [
              Expanded(child: Text('逐题对照', style: theme.textTheme.titleMedium)),
              if (_results.isNotEmpty)
                FilterChip(label: const Text('只看异常'), selected: _issuesOnly,
                    onSelected: (v) => setState(() => _issuesOnly = v)),
            ]),
            if (items.isEmpty) const Text('当前题组没有异常记录。'),
          ]);
        },
      )),
      bottomNavigationBar: !_running ? null : SafeArea(
        child: Padding(padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: OutlinedButton.icon(onPressed: _stopping ? null : _stop,
            icon: const Icon(Icons.stop_rounded),
            label: Text(_stopping ? '正在停止…' : '停止测试 · $_finished / $_total'),
          )),
      ),
    );
  }
}
