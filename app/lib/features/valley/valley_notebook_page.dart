import 'package:flutter/material.dart';

import '../../core/valley/valley_fishing.dart';
import '../../core/valley/valley_notebook.dart';

/// Only the binding selected on the settings page may be displayed here.
class ValleyNotebookPage extends StatefulWidget {
  const ValleyNotebookPage({super.key, required this.notebook, required this.identity});

  final ValleyNotebook notebook;
  final String identity;

  @override
  State<ValleyNotebookPage> createState() => _ValleyNotebookPageState();
}

class _ValleyNotebookPageState extends State<ValleyNotebookPage> with WidgetsBindingObserver {
  ValleyNotebookSnapshot? _snapshot;
  int _generation = 0;
  bool _loading = false;
  String? _notice;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _read();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.hidden && state != AppLifecycleState.paused) return;
    // The game may switch slots or revoke access while this page is hidden.
    setState(() {
      _generation++;
      _snapshot = null;
      _loading = false;
      _notice = '已收起笔记。重新读取时会核对当前绑定。';
    });
  }

  Future<void> _read({ValleyNote? remove}) async {
    if (_loading) return;
    final before = _snapshot;
    if (remove != null && before == null) return;
    final generation = ++_generation;
    bool active() => mounted && generation == _generation;
    Future<bool> current() async => active();
    setState(() {
      _loading = true;
      _snapshot = null;
      _notice = null;
    });
    try {
      if (remove != null) {
        final deleted = await widget.notebook.delete(before!, remove, current: current);
        if (!active()) return;
        if (!deleted) {
          _notice = '笔记或绑定已变化，未删除。请重新读取。';
          return;
        }
      }
      final book = await widget.notebook.read(current: current);
      if (!active()) return;
      if (book.identity != widget.identity) throw const FishingFailure('changed');
      _snapshot = book;
    } on FishingFailure catch (e) {
      if (active()) _notice = e.message;
    } catch (_) {
      if (active()) _notice = '暂时无法核对记事本，请稍后再试。';
    } finally {
      if (active()) setState(() => _loading = false);
    }
  }

  Future<void> _confirmDelete(ValleyNotebookSnapshot book, ValleyNote note) async {
    if (_loading || !identical(book, _snapshot)) return;
    final generation = _generation;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        scrollable: true,
        title: const Text('删除这条山谷笔记？'),
        content: const Text('只删除主 App 里的这条笔记。主聊原文、山谷存档和游戏进度都会保留。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(dialog).colorScheme.error),
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true || generation != _generation || !identical(book, _snapshot)) {
      return;
    }
    await _read(remove: note);
  }

  String _date(DateTime value) {
    final t = value.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final book = _snapshot;
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('山谷记事本'),
        actions: [
          IconButton(tooltip: '重新读取', icon: const Icon(Icons.refresh),
              onPressed: _loading ? null : () => _read()),
        ],
      ),
      body: SafeArea(
        child: _loading
            ? const Align(alignment: Alignment.topCenter, child: LinearProgressIndicator())
            : book == null
                ? ListView(
                    padding: const EdgeInsets.all(18),
                    children: [
                      Text(_notice ?? '暂时无法读取山谷记事本。'),
                      const SizedBox(height: 12),
                      OutlinedButton(onPressed: () => _read(), child: const Text('重新读取')),
                    ],
                  )
                : ListView.builder(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
                    itemCount: book.items.length + 1,
                    itemBuilder: (context, i) {
                      if (i == 0) {
                        return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text('当前绑定 · ${book.items.length} 条', style: theme.textTheme.titleMedium),
                          const SizedBox(height: 8),
                          const Text('开启自动记忆整理后，主聊中的山谷话题可以记在这里。'
                              '获得居民决策授权后，第一通道可参考相关摘要。'),
                          const SizedBox(height: 6),
                          Text('小鲸鱼可以放下建议。是否有发现、留图或送达，要分别看实际记录。',
                              style: theme.textTheme.bodySmall),
                          if (book.items.isEmpty) ...[
                            const SizedBox(height: 24),
                            const Text('当前存档和居民还没有主聊笔记。'),
                          ],
                        ]);
                      }
                      final note = book.items[i - 1];
                      return Card(
                        margin: const EdgeInsets.only(top: 12),
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(16, 8, 8, 16),
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Row(children: [
                              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                Text(note.label, style: theme.textTheme.titleSmall?.copyWith(
                                    color: theme.colorScheme.primary)),
                                Text('主聊 · ${_date(note.createdAt)}', style: theme.textTheme.bodySmall),
                              ])),
                              IconButton(
                                tooltip: '删除这条笔记',
                                icon: const Icon(Icons.delete_outline),
                                onPressed: () => _confirmDelete(book, note),
                              ),
                            ]),
                            const SizedBox(height: 6),
                            Padding(padding: const EdgeInsets.only(right: 8), child: Text(note.text)),
                          ]),
                        ),
                      );
                    },
                  ),
      ),
    );
  }
}
