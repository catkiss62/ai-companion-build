import 'package:flutter/material.dart';
import 'shared_video_task.dart';
import 'video_reader.dart';
export 'shared_video_task.dart';

Future<void> showSharedVideo(BuildContext context, SharedVideoTask task) async {
  await task.initialize();
  if (!context.mounted) return;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (context) => AnimatedBuilder(
      animation: task,
      builder: (context, _) {
        final scheme = Theme.of(context).colorScheme;
        final result = task.result;
        return Padding(
          padding: EdgeInsets.only(
            bottom:
                MediaQuery.viewInsetsOf(context).bottom +
                MediaQuery.paddingOf(context).bottom,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '分享视频',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                    ),
                    IconButton(
                      tooltip: '返回聊天',
                      icon: const Icon(Icons.close),
                      onPressed: () => Navigator.pop(context),
                    ),
                  ],
                ),
                TextField(
                  controller: task.link,
                  enabled: !task.locked,
                  onChanged: (_) => task.resetInput(),
                  decoration: const InputDecoration(
                    labelText: 'B 站链接、分享文案或 BV 号',
                  ),
                ),
                if (task.listing case final listing?) ...[
                  const SizedBox(height: 12),
                  Text(
                    listing.title,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  if (listing.parts.length > 1 || task.part == null)
                    DropdownButton<int>(
                      isExpanded: true,
                      value: task.part?.cid,
                      hint: const Text('选择分 P'),
                      onChanged: task.locked ? null : task.choose,
                      items: [
                        for (final p in listing.parts)
                          DropdownMenuItem(
                            value: p.cid,
                            child: Text(
                              'P${p.number} · ${p.title}',
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                    )
                  else
                    Text(
                      'P${task.part!.number} · ${videoTime(task.part!.seconds * 1000)}',
                    ),
                ],
                TextField(
                  controller: task.note,
                  enabled: !task.locked,
                  minLines: 1,
                  maxLines: 3,
                  decoration: const InputDecoration(labelText: '想和她说些什么（选填）'),
                ),
                const SizedBox(height: 12),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('这条视频允许使用流量'),
                  value: task.mobile,
                  onChanged: task.changing || task.phase == 'resolving'
                      ? null
                      : task.setMobile,
                ),
                if (task.busy) LinearProgressIndicator(value: task.fraction),
                if (task.status.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Text(task.status),
                  ),
                if (task.error.isNotEmpty)
                  SelectableText(
                    task.error,
                    style: TextStyle(color: scheme.error),
                  ),
                if (result != null) ...[
                  const SizedBox(height: 12),
                  SelectableText(result.reply),
                  ExpansionTile(
                    tilePadding: EdgeInsets.zero,
                    title: const Text('阅读详情'),
                    children: [
                      SelectableText(result.metrics),
                      const Divider(),
                      for (final item in result.segments)
                        Align(
                          alignment: Alignment.centerLeft,
                          child: SelectableText(item),
                        ),
                    ],
                  ),
                ],
                if (!task.locked && task.listing != null)
                  ExpansionTile(
                    tilePadding: EdgeInsets.zero,
                    title: const Text('取帧对照'),
                    children: [
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('全片均匀取 3 帧'),
                        subtitle: const Text('关闭时按镜头变化选帧。再次阅读会重新下载并调用模型。'),
                        value: task.uniform,
                        onChanged: task.setUniform,
                      ),
                    ],
                  ),
                const SizedBox(height: 8),
                if (task.canPause)
                  OutlinedButton(
                    onPressed: task.pause,
                    child: const Text('暂停下载'),
                  ),
                if (task.phase == 'paused' || task.phase == 'failed')
                  FilledButton(
                    onPressed: task.changing ? null : task.resume,
                    child: const Text('继续阅读'),
                  ),
                if (task.phase == 'changed')
                  FilledButton(
                    onPressed: task.changing ? null : task.restart,
                    child: const Text('重新下载这条视频'),
                  ),
                if (task.locked)
                  TextButton(
                    onPressed: task.changing ? null : task.cancel,
                    child: const Text('取消本次阅读'),
                  )
                else if (task.listing == null)
                  FilledButton(
                    onPressed: task.link.text.trim().isEmpty
                        ? null
                        : task.resolve,
                    child: const Text('读取分 P'),
                  )
                else
                  FilledButton(
                    onPressed: task.part == null ? null : task.read,
                    child: Text(result == null ? '分享给她' : '重新阅读'),
                  ),
              ],
            ),
          ),
        );
      },
    ),
  );
}

class SharedVideoProgress extends StatelessWidget {
  const SharedVideoProgress({super.key, required this.task});
  final SharedVideoTask task;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: task,
    builder: (context, _) {
      if (!task.pending) return const SizedBox.shrink();
      final percent = task.percent;
      return Semantics(
        button: true,
        label: '视频阅读 $percent%，点开查看',
        excludeSemantics: true,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => showSharedVideo(context, task),
            child: SizedBox(
              height: 48,
              width: 110,
              child: Center(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: Colors.black54,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 3,
                    ),
                    child: Row(
                      children: [
                        Text(
                          '$percent%',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 11,
                          ),
                        ),
                        const SizedBox(width: 5),
                        Expanded(
                          child: LinearProgressIndicator(
                            value: percent / 100,
                            minHeight: 2,
                            backgroundColor: Colors.white30,
                            color: const Color(0xFFDEC8FF),
                          ),
                        ),
                        const SizedBox(width: 3),
                        const Icon(Icons.add, size: 14, color: Colors.white),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}
