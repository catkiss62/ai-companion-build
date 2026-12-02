import 'video_reader.dart';
import 'video_records.dart';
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
  const VideoRecordsPage({super.key});
  @override
  State<VideoRecordsPage> createState() => _VideoRecordsPageState();
}

class _VideoRecordsPageState extends State<VideoRecordsPage> {
  final task = SharedVideoTask.instance;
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

  @override
  void dispose() {
    task.archiveRevision.removeListener(refresh);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('视频记录')),
    body: FutureBuilder(
      future: records,
      builder: (context, snap) {
        if (snap.hasError) return const Center(child: Text('视频记录读取失败'));
        if (!snap.hasData)
          return const Center(child: CircularProgressIndicator());
        final items = snap.data!;
        if (items.isEmpty) return const Center(child: Text('还没有看过的视频'));
        return ListView.separated(
          itemCount: items.length,
          separatorBuilder: (_, _) => const Divider(height: 1),
          itemBuilder: (context, i) {
            final h = items[i];
            return ListTile(
              leading: const Icon(Icons.video_library_outlined),
              title: Text(
                h['title'],
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                '${VideoRecords.sourceLabel(h)}\n${DateTime.fromMillisecondsSinceEpoch(h['at']).toLocal().toString().substring(0, 16)}',
              ),
              onTap: () => openVideoRecord(context, h),
            );
          },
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
    if (mounted && scope != SharedVideoTask.instance.archiveScope)
      Navigator.maybePop(context);
  }

  @override
  void dispose() {
    SharedVideoTask.instance.archiveRevision.removeListener(onRevision);
    super.dispose();
  }

  late final notes = SharedVideoTask.instance.records.segments(
    widget.header['id'],
  );
  late final discussion = SharedVideoTask.instance.records.dialogueNotes(widget.header['id']);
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
            Text(h['title'], style: Theme.of(context).textTheme.titleLarge),
            Text(VideoRecords.sourceLabel(h)),
            if (h['source'] == 'local') ...[
              if ((h['filename'] ?? '') != '') Text('原文件名 · ${h['filename']}'),
              Text('时长 · ${videoTime((h['seconds'] as int) * 1000)}'),
              Text(
                '分享时间 · ${DateTime.fromMillisecondsSinceEpoch(h['at']).toLocal().toString().substring(0, 16)}',
              ),
            ] else
              Text('BV号 · ${h['bv']}'),
            if ((h['author'] ?? '') != '') Text('UP主 · ${h['author']}'),
            if (h['note'] != '') Text('分享附言 · ${h['note']}'),
            const SizedBox(height: 16),
            SelectableText(h['reply']),
            FutureBuilder<List<String>>(future: discussion, builder: (context, result) {
              final items = result.data ?? const <String>[];
              if (items.isEmpty) return const SizedBox.shrink();
              return Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
                const Divider(), Text('视频笔记',style:Theme.of(context).textTheme.titleMedium),
                for (final note in items) Padding(padding:const EdgeInsets.symmetric(vertical:4),child:SelectableText(note)),
              ]);
            }),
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
