import 'package:flutter/material.dart';

import '../../core/database/app_database.dart';
import '../../core/valley/valley_fishing.dart';

class ValleyLinkPage extends StatefulWidget {
  const ValleyLinkPage({super.key, this.link});
  final ValleyFishingLink? link;

  @override
  State<ValleyLinkPage> createState() => _ValleyLinkPageState();
}

class _ValleyLinkPageState extends State<ValleyLinkPage> with WidgetsBindingObserver {
  late final _link = widget.link ?? ValleyFishingLink.local(AppDatabase.instance);
  String? _identity;
  FishingSnapshot? _snapshot;
  ValleyFactsSnapshot? _facts;
  String? _notice;
  bool _busy = true;
  bool _confirming = false;
  int _foreground = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadBinding();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.hidden && state != AppLifecycleState.paused) return;
    // Access may change while the user is in the game. Don't refresh automatically.
    setState(() {
      _foreground++;
      _snapshot = null;
      _facts = null;
      _notice = null;
    });
  }

  Future<void> _loadBinding() async {
    try {
      _identity = await _link.binding();
    } catch (_) {
      _notice = '无法读取本机绑定，请稍后重试。';
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<bool> _confirm(String label, int day) async {
    if (!mounted) return false;
    // Keep the read locked, but stop animating behind a consent dialog.
    setState(() => _confirming = true);
    try {
      final accepted = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          scrollable: true,
          title: Text(_identity == null ? '绑定山谷居民？' : '更换绑定的居民？'),
          content: Text('确认绑定你在山谷中选定的存档和居民。\n'
              '游戏第 $day 天 · 授权编号 $label\n\n'
              '默认只能查最近一竿。如果你也在山谷授权生活记录，聊天问到时，小鲸鱼可将对应的游戏记录节选交给聊天模型。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('确认绑定')),
          ],
        ),
      );
      return mounted && accepted == true;
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  Future<void> _read({bool disconnect = false, String? topic}) async {
    if (_busy) return;
    final epoch = _foreground;
    bool active() => mounted && epoch == _foreground;
    Future<bool> current() async => active();
    setState(() {
      _busy = true;
      _snapshot = null;
      _facts = null;
      _notice = null;
    });
    try {
      if (disconnect) {
        await _link.disconnect();
        _identity = null;
        _notice = '已解除小鲸鱼端绑定。山谷里的存档和授权不受影响。';
      } else if (topic != null) {
        final result = await _link.inspectFacts(topic, currentTurn: current);
        if (active()) _facts = result;
      } else {
        final result = await _link.inspect(confirm: _confirm, currentTurn: current);
        if (active()) {
          _snapshot = result;
          _identity = result.identity;
        }
      }
    } on FishingFailure catch (e) {
      if (active() && e.code != 'cancelled') _notice = e.message;
    } catch (_) {
      _notice = '无法完成本次操作，请稍后重试。';
    }
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final snap = _snapshot;
    final facts = _facts;
    return Scaffold(
      appBar: AppBar(title: const Text('小鲸鱼山谷')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(18, 8, 18, 28),
          children: [
            Card(
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.all(18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      Icon(Icons.phishing_outlined, color: colors.primary),
                      const SizedBox(width: 10),
                      Expanded(child: Text('最近一竿', style: theme.textTheme.titleMedium)),
                    ]),
                    const SizedBox(height: 12),
                    Text(_identity == null ? '本机尚未绑定' :
                        '本机绑定 · ' + _identity!.substring(0, 8).toUpperCase(),
                        style: theme.textTheme.labelLarge?.copyWith(color: colors.primary)),
                    if (_busy && !_confirming) ...[
                      const SizedBox(height: 16),
                      const LinearProgressIndicator(),
                    ],
                    if (snap != null) ...[
                      const SizedBox(height: 12),
                      Text(snap.summary),
                      const SizedBox(height: 8),
                      Text('存档更新于 ' + snap.saved, style: theme.textTheme.bodySmall),
                    ],
                    if (_notice != null) ...[
                      const SizedBox(height: 12),
                      Text(_notice!),
                    ],
                    const SizedBox(height: 18),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        onPressed: _busy ? null : () => _read(),
                        icon: const Icon(Icons.sync_rounded),
                        label: Text(_identity == null ? '核对并绑定' : '核对最近一竿'),
                      ),
                    ),
                    if (_identity != null)
                      Center(child: TextButton(onPressed: _busy ? null : () => _read(disconnect: true),
                        child: const Text('解除本机绑定'))),
                  ],
                ),
              ),
            ),
            if (_identity != null) ...[
              const SizedBox(height: 20),
              Text('生活记录', style: theme.textTheme.titleMedium),
              const SizedBox(height: 6),
              const Text('需在山谷另行授权。点一项查看已保存的节选，不调用模型。'),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8, runSpacing: 6,
                children: [
                  for (final entry in ValleyFactsSnapshot.labels.entries)
                    ActionChip(
                      label: Text(entry.value),
                      onPressed: _busy ? null : () => _read(topic: entry.key),
                    ),
                ],
              ),
              if (facts != null) ...[
                const SizedBox(height: 10),
                Card(
                  margin: EdgeInsets.zero,
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(ValleyFactsSnapshot.labels[facts.topic]!, style: theme.textTheme.titleSmall),
                        const SizedBox(height: 4),
                        Text('游戏 ${facts.gameTime} · 保存于 ${facts.saved}', style: theme.textTheme.bodySmall),
                        if (facts.facts.isEmpty) const Text('存档里没有可核对的相关记录。'),
                        for (final line in facts.facts)
                          Padding(padding: const EdgeInsets.only(top: 8), child: Text(line)),
                      ],
                    ),
                  ),
                ),
              ],
            ],
            const SizedBox(height: 24),
            Text('怎样联动', style: theme.textTheme.titleMedium),
            const SizedBox(height: 10),
            const Text('在同一部手机的山谷中打开存档，进入「存档设置 → 小鲸鱼联动」，'
                '选择居民并确认授权，再回到这里绑定。\n\n'
                '默认只查授权后保存的最近一竿。要查日程、约定、聊天、日记或日常结果，可在新版山谷选择「最近一竿和生活记录」。已有授权需先关闭再选。\n\n'
                '生活记录包括现有存档节选。普通聊天问到时，相关节选会提供给聊天模型。查询不启动游戏，也不消耗游戏模型额度。\n\n'
                '换档、回溯或重新授权后，请重新核对。要彻底停止提供记录，可在山谷中关闭联动。'),
          ],
        ),
      ),
    );
  }
}
