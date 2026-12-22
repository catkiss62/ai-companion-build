import 'video_reader.dart';
import 'video_records.dart';
import 'video_visual_review.dart';
import 'package:flutter/material.dart';
import 'shared_video_task.dart';

Future<void> openVideoRecord(
  BuildContext context,
  Map<String, dynamic> h,
) async {
  await Navigator.of(
    context,
  ).push(MaterialPageRoute<void>(builder: (_) => _VideoRecordPage(header: h)));
}

class VideoRecordsPage extends StatefulWidget {
  const VideoRecordsPage({super.key, this.task});

  final SharedVideoTask? task;
  @override
  State<VideoRecordsPage> createState() => _VideoRecordsPageState();
}

class _VideoRecordsPageState extends State<VideoRecordsPage> {
  late final task = widget.task ?? SharedVideoTask.instance;
  late Future<List<Map<String, dynamic>>> records;
  Future<List<Map<String, dynamic>>> load() async {
    await task.initialize();
    return task.records.list();
  }

  @override
  void initState() {
    super.initState();
    records = load();
    task.archiveRevision.addListener(refresh);
  }

  void refresh() {
    if (mounted) setState(() => records = load());
  }

  Future<void> clearSources() async {
    await task.initialize();
    if (!mounted) return;
    final scope = task.archiveScope;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清理复看缓存？'),
        content: const Text('清除已读视频在 App 中的复看缓存。阅读记录、笔记和手机相册原片都会保留。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('清理'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true || scope != task.archiveScope) return;
    try {
      await task.clearCachedSources(scope);
      if (mounted && scope == task.archiveScope) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('已清理视频复看缓存')));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('清理失败，请重试')));
      }
    }
  }

  @override
  void dispose() {
    task.archiveRevision.removeListener(refresh);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('视频记录'),
      actions: [
        PopupMenuButton<String>(
          tooltip: '更多操作',
          onSelected: (_) => clearSources(),
          itemBuilder: (_) => const [
            PopupMenuItem(value: 'clearSources', child: Text('清理复看缓存')),
          ],
        ),
      ],
    ),
    body: FutureBuilder(
      future: records,
      builder: (context, snap) {
        final items = snap.data ?? const <Map<String, dynamic>>[];
        return CustomScrollView(
          slivers: [
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(19, 10, 19, 16),
                child: Text(
                  '原片缓存最多保留 2 条，每条从读完起最多保留 24 小时。缓存清理后，文字记录和笔记仍可查看。',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ),
            if (snap.hasError || !snap.hasData || items.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: snap.hasError
                      ? const Text('视频记录读取失败')
                      : !snap.hasData
                      ? const CircularProgressIndicator()
                      : Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.video_library_outlined,
                              color: Theme.of(context).colorScheme.primary,
                              size: 32,
                            ),
                            const SizedBox(height: 12),
                            const Text('还没有看过的视频'),
                          ],
                        ),
                ),
              )
            else
              SliverList.separated(
                itemCount: items.length,
                separatorBuilder: (_, _) => const SizedBox(height: 10),
                itemBuilder: (context, i) {
                  final h = items[i];
                  final colors = Theme.of(context).colorScheme;
                  return Card(
                    margin: EdgeInsets.fromLTRB(
                      17,
                      0,
                      17,
                      i == items.length - 1 ? 24 : 0,
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: ListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 5,
                      ),
                      isThreeLine: true,
                      leading: Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: colors.primary.withAlpha(26),
                          borderRadius: BorderRadius.circular(13),
                        ),
                        child: Icon(
                          h['source'] == 'local'
                              ? Icons.video_file_outlined
                              : Icons.video_library_outlined,
                          color: colors.primary,
                        ),
                      ),
                      trailing: const Icon(
                        Icons.chevron_right_rounded,
                        size: 18,
                      ),
                      title: Text(
                        h['title'],
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        '${VideoRecords.sourceLabel(h)}\n${DateTime.fromMillisecondsSinceEpoch(h['at']).toLocal().toString().substring(0, 16)}',
                      ),
                      onTap: () => openVideoRecord(context, h),
                    ),
                  );
                },
              ),
          ],
        );
      },
    ),
  );
}

class _VideoRecordPage extends StatefulWidget {
  const _VideoRecordPage({required this.header});
  final Map<String, dynamic> header;
  @override
  State<_VideoRecordPage> createState() => _VideoRecordPageState();
}

class _VideoRecordPageState extends State<_VideoRecordPage> {
  late final String scope;
  @override
  void initState() {
    super.initState();
    scope = SharedVideoTask.instance.archiveScope;
    SharedVideoTask.instance.archiveRevision.addListener(onRevision);
  }

  void onRevision() {
    if (mounted && scope != SharedVideoTask.instance.archiveScope) {
      Navigator.maybePop(context);
    }
  }

  @override
  void dispose() {
    SharedVideoTask.instance.archiveRevision.removeListener(onRevision);
    super.dispose();
  }

  late final notes = SharedVideoTask.instance.records.segments(
    widget.header['id'],
  );
  late final discussion = SharedVideoTask.instance.records.dialogueNotes(
    widget.header['id'],
  );
  bool selectingOriginal = false;
  Future<void> selectOriginal() async {
    if (selectingOriginal) return;
    setState(() => selectingOriginal = true);
    try {
      final review = VideoVisualReview(SharedVideoTask.instance.records.db);
      final message = await review.selectLocal(
        widget.header,
        scope,
        confirm: (name, size, copy) async {
          if (!mounted) return false;
          return await showDialog<bool>(
                context: context,
                builder: (ctx) => AlertDialog(
                  title: Text(copy ? '临时复制以核对原片？' : '将原片关联到这条分享？'),
                  content: Text(
                    copy
                        ? '系统无法直接解码「$name」，需要临时复制后检查时长。'
                        : '原分享：${widget.header['title']}\n所选文件：$name\n请确认这是当时分享的同一段视频。',
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      child: const Text('取消'),
                    ),
                    FilledButton(
                      onPressed: () => Navigator.pop(ctx, true),
                      child: Text(copy ? '临时复制' : '确认原片'),
                    ),
                  ],
                ),
              ) ??
              false;
        },
      );
      if (mounted && message != null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(message),
            duration: const Duration(seconds: 4),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => selectingOriginal = false);
    }
  }

  Future<void> remove() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除这条视频记录？'),
        content: const Text('会一并删除这次分享的阅读资料和视频笔记。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok == true && mounted) {
      await SharedVideoTask.instance.deleteRecord(widget.header['id'], scope);
      if (mounted) Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final h = widget.header;
    return Scaffold(
      appBar: AppBar(
        title: const Text('阅读记录'),
        actions: [
          IconButton(
            onPressed: remove,
            tooltip: '删除记录',
            icon: const Icon(Icons.delete_outline),
          ),
        ],
      ),
      body: FutureBuilder(
        future: notes,
        builder: (context, snap) => ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Card(
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      h['title'],
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                    const SizedBox(height: 8),
                    Text(VideoRecords.sourceLabel(h)),
                    if (h['source'] == 'local') ...[
                      if ((h['filename'] ?? '') != '')
                        Text('原文件名 · ${h['filename']}'),
                      Text('时长 · ${videoTime((h['seconds'] as int) * 1000)}'),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          onPressed: selectingOriginal ? null : selectOriginal,
                          icon: const Icon(Icons.video_file_outlined),
                          label: const Text('重新选择原片'),
                        ),
                      ),
                      Text(
                        '分享时间 · ${DateTime.fromMillisecondsSinceEpoch(h['at']).toLocal().toString().substring(0, 16)}',
                      ),
                    ] else ...[
                      Text('BV号 · ${h['bv']}'),
                      if (h['source'] == 'bili' && h['cid'] is int)
                        ValueListenableBuilder<int>(
                          valueListenable: VideoVisualReview.reuseChanges,
                          builder: (context, _, child) => SwitchListTile(
                            contentPadding: EdgeInsets.zero,
                            title: const Text('临时复用这条视频，限 10 分钟'),
                            subtitle: Text(
                              '原片失效后核对画面会重新下载视频轨，'
                              '${h['reviewMobile'] == true ? '允许使用流量' : '仅使用 Wi-Fi'}。'
                              '开启后只复用这条，和原片共用 2 个缓存名额。关闭或清理缓存即结束。',
                            ),
                            value: VideoVisualReview.reusing(scope, h),
                            onChanged: (value) => VideoVisualReview.setReuse(scope, h, value),
                          ),
                        ),
                    ],
                    if ((h['author'] ?? '') != '') Text('UP主 · ${h['author']}'),
                    if (h['note'] != '') Text('分享附言 · ${h['note']}'),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            SelectableText(
              h['reply'],
              style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                height: 1.65,
                color: Theme.of(context).colorScheme.onSurface,
              ),
            ),
            FutureBuilder<List<String>>(
              future: discussion,
              builder: (context, result) {
                final items = result.data ?? const <String>[];
                if (items.isEmpty) return const SizedBox.shrink();
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Divider(),
                    Text(
                      '视频笔记',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    for (final note in items)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: SelectableText(note),
                      ),
                  ],
                );
              },
            ),
            const Divider(),
            if (snap.hasError) const Text('分段资料读取失败'),
            for (final text in snap.data ?? const <String>[])
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: SelectableText(text),
              ),
          ],
        ),
      ),
    );
  }
}
