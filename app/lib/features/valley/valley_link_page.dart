import 'package:flutter/material.dart';

import '../../core/database/app_database.dart';
import '../../core/valley/valley_fishing.dart';

class ValleyLinkPage extends StatefulWidget {
  const ValleyLinkPage({super.key, this.link});
  final ValleyFishingLink? link;

  @override
  State<ValleyLinkPage> createState() => _ValleyLinkPageState();
}

class _ValleyLinkPageState extends State<ValleyLinkPage> {
  late final _link = widget.link ?? ValleyFishingLink.local(AppDatabase.instance);
  String? _identity;
  FishingSnapshot? _snapshot;
  String? _notice;
  bool _busy = true;
  bool _confirming = false;

  @override
  void initState() {
    super.initState();
    _loadBinding();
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
          title: Text(_identity == null ? '绑定山谷居民？' : '更换绑定的居民？'),
          content: Text('确认绑定你在山谷中选定的存档和居民。\n'
              '游戏第 $day 天 · 授权编号 $label\n\n'
              '绑定后，普通聊天中问起钓鱼结果时，小鲸鱼可以查看最近一竿。'),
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

  Future<void> _read({bool disconnect = false}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _snapshot = null;
      _notice = null;
    });
    try {
      if (disconnect) {
        await _link.disconnect();
        _identity = null;
        _notice = '已解除小鲸鱼端绑定。山谷里的存档和授权不受影响。';
      } else {
        final result = await _link.inspect(confirm: _confirm, currentTurn: () async => mounted);
        _snapshot = result;
        _identity = result.identity;
      }
    } on FishingFailure catch (e) {
      if (e.code != 'cancelled') _notice = e.message;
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
            const SizedBox(height: 24),
            Text('怎样联动', style: theme.textTheme.titleMedium),
            const SizedBox(height: 10),
            const Text('在同一部手机的山谷中打开存档，进入「存档设置 → 小鲸鱼联动」，'
                '选择居民并确认授权，再回到这里绑定。\n\n'
                '只读取授权后随档保存的最近一竿。没有保存的进度不会显示，'
                '也不会启动游戏或消耗游戏模型额度。\n\n'
                '换档、回溯或重新授权后，请重新核对。要彻底停止提供记录，可在山谷中关闭联动。'),
          ],
        ),
      ),
    );
  }
}
