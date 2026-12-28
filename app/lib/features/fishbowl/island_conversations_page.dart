import 'package:flutter/material.dart';

import '../../core/fishbowl/island_client.dart';
import '../../core/fishbowl/island_service.dart';

String _when(int? ms) {
  if (ms == null) return '';
  final at = DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true)
      .add(const Duration(hours: 8));
  String two(int n) => n.toString().padLeft(2, '0');
  return '${at.year}-${two(at.month)}-${two(at.day)}  ${two(at.hour)}:${two(at.minute)}';
}

class IslandConversationsPage extends StatelessWidget {
  const IslandConversationsPage({super.key, required this.title, required this.load});

  final String title;
  final Future<IslandConversationList> Function() load;

  @override
  Widget build(BuildContext context) => _ReaderPage<IslandConversationList>(
    title: title,
    load: load,
    refresh: true,
    current: (page) async => page == null || await page.isCurrent(),
    content: (state, page) {
      final items = page.items;
      return ListView.builder(
        padding: const EdgeInsets.only(bottom: 20),
        itemCount: items.length + 2,
        itemBuilder: (context, index) {
          if (index == 0) {
            return _note([
              '仅显示岛服本次返回的记录 · 北京时间',
              if (page.partial) '部分记录未返回或暂时无法显示。',
              if (items.isEmpty && !page.partial) '岛服暂未返回记录。',
            ].join('\n'));
          }
          if (index > items.length) {
            if (!page.hasMore) return const SizedBox.shrink();
            return Center(
              child: TextButton(
                onPressed: state.busy ? null : () => state.read(more: page.earlier),
                child: Text(state.busy ? '读取中…' : '查看更早'),
              ),
            );
          }
          final item = items[index - 1];
          final metadata = [
            if (item.unread > 0) '${item.unread} 条未读',
            if (item.at != null) _when(item.at),
          ].join(' · ');
          return ListTile(
            title: Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (item.subtitle.isNotEmpty)
                  Text(item.subtitle, maxLines: 2, overflow: TextOverflow.ellipsis),
                if (metadata.isNotEmpty)
                  Text(metadata, style: Theme.of(context).textTheme.bodySmall),
              ],
            ),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: state.busy ? null : () async {
              await Navigator.of(context).push<void>(MaterialPageRoute(
                builder: (_) => _ReaderPage<IslandTranscript>(
                  title: item.title,
                  load: item.open,
                  current: (_) => page.isCurrent(),
                  content: (_, transcript) => _dialogue(transcript),
                ),
              ));
              if (state.mounted) await state.checkOwner();
            },
          );
        },
      );
    },
  );
}

Widget _note(String text) => Padding(
  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
  child: Text(text, textAlign: TextAlign.center),
);

Widget _dialogue(IslandTranscript data) {
  final lines = data.lines;
  return ListView.builder(
    padding: const EdgeInsets.fromLTRB(14, 0, 14, 16),
    itemCount: lines.length + 2,
    itemBuilder: (context, index) {
      if (index == 0) {
        return _note([
          '北京时间',
          if (data.summary.isNotEmpty) '串门摘要 · ${data.summary}',
          if (data.partial) '只显示本次能核实的内容，可能不完整。',
          if (lines.isEmpty) '岛服暂未返回可显示的逐句记录。',
        ].join('\n'));
      }
      if (index > lines.length) {
        return data.ending.isEmpty ? const SizedBox.shrink() : _note('结束 · ${data.ending}');
      }
      final line = lines[index - 1];
      final label = [line.speaker, if (line.at != null) _when(line.at)].join(' · ');
      if (line.outcome) return _note('$label\n${line.text}');
      final theme = Theme.of(context);
      final colors = theme.colorScheme;
      return Padding(
        padding: EdgeInsets.only(left: line.mine ? 36 : 0, right: line.mine ? 0 : 36, bottom: 12),
        child: Column(
          crossAxisAlignment: line.mine ? CrossAxisAlignment.end : CrossAxisAlignment.start,
          children: [
            Text(label, style: theme.textTheme.bodySmall),
            const SizedBox(height: 4),
            DecoratedBox(
              decoration: BoxDecoration(
                color: line.mine ? colors.primaryContainer : colors.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                child: Text(line.text, style: theme.textTheme.bodyLarge?.copyWith(
                  color: line.mine ? colors.onPrimaryContainer : colors.onSurface,
                )),
              ),
            ),
          ],
        ),
      );
    },
  );
}

// Keep the result only while its route is alive. Returning to the app checks
// the local owner and generation, without another island request.
class _ReaderPage<T extends Object> extends StatefulWidget {
  const _ReaderPage({
    required this.title,
    required this.load,
    required this.current,
    required this.content,
    this.refresh = false,
  });

  final String title;
  final Future<T> Function() load;
  final Future<bool> Function(T?) current;
  final Widget Function(_ReaderState<T>, T) content;
  final bool refresh;

  @override
  State<_ReaderPage<T>> createState() => _ReaderState<T>();
}

class _ReaderState<T extends Object> extends State<_ReaderPage<T>>
    with WidgetsBindingObserver {
  T? _value;
  String? _error;
  bool busy = false;
  bool _hidden = false;
  bool _expired = false;
  int _lifecycle = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    read();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      _lifecycle++;
      setState(() => _hidden = true);
    } else if (state == AppLifecycleState.resumed) {
      checkOwner(resuming: true);
    }
  }

  Future<void> checkOwner({bool resuming = false}) async {
    final lifecycle = _lifecycle;
    final valid = await widget.current(_value);
    if (!mounted) return;
    setState(() {
      if (resuming && lifecycle == _lifecycle) _hidden = false;
      if (!valid) _expire();
    });
  }

  void _expire() {
    _expired = true;
    _value = null;
    _error = '账号或同步状态已更改，请返回鱼缸岛重新打开。';
  }

  Future<void> read({Future<T> Function()? more}) async {
    if (busy || _expired) return;
    setState(() {
      busy = true;
      _error = null;
      if (more == null) _value = null;
    });
    try {
      final data = await (more ?? widget.load)();
      if (!mounted || _expired) return;
      final valid = await widget.current(data);
      if (!mounted || _expired) return;
      setState(() {
        if (valid) {
          _value = data;
        } else {
          _expire();
        }
      });
    } catch (error) {
      if (!mounted || _expired) return;
      await checkOwner();
      if (!mounted || _expired) return;
      final message = error is IslandError && error.retryAfter != null
          ? '岛服暂时繁忙，请稍后再试。'
          : '暂时无法读取，请检查网络和鱼缸岛同步状态。';
      if (_value == null) {
        setState(() => _error = message);
      } else {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final data = _value;
    return Scaffold(
      appBar: AppBar(
        title: Text(_hidden || _expired || (!widget.refresh && data == null)
            ? '岛上记录' : widget.title,
            maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          if (widget.refresh && !_expired)
            IconButton(
              tooltip: '刷新',
              onPressed: busy || _hidden ? null : () => read(),
              icon: const Icon(Icons.refresh_rounded),
            ),
        ],
      ),
      body: SafeArea(
        child: _hidden
            ? const SizedBox.shrink()
            : data != null
            ? widget.content(this, data)
            : _error == null
            ? const Center(child: CircularProgressIndicator())
            : Center(child: SingleChildScrollView(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  _note(_error!),
                  if (!_expired) TextButton(onPressed: () => read(), child: const Text('重试')),
                ]),
              )),
      ),
    );
  }
}
