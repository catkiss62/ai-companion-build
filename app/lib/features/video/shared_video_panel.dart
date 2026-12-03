import 'package:flutter/material.dart';
import 'shared_video_task.dart';
import 'video_reader.dart';
export 'shared_video_task.dart';

Future<void> showSharedVideo(BuildContext context, SharedVideoTask task) async {
  // Clear the chat route’s remembered editor before the sheet takes focus.
  FocusManager.instance.primaryFocus?.unfocus(disposition: UnfocusDisposition.scope);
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
                      child: Wrap(
                        alignment: WrapAlignment.spaceBetween,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 12,
                        runSpacing: 2,
                        children: [
                          Text('分享视频', style: Theme.of(context).textTheme.titleLarge),
                          Text('每段最多 30 分钟', style: Theme.of(context).textTheme.bodySmall),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: '返回聊天',
                      icon: const Icon(Icons.close),
                      onPressed: () => _closeSharedSheet(context),
                    ),
                  ],
                ),
                if (!task.locked)
                  Wrap(
                    spacing: 12,
                    children: [
                      TextButton.icon(
                        icon: const Icon(Icons.link),
                        label: const Text('B站链接'),
                        onPressed: task.isLocal ? task.resetInput : null,
                      ),
                      TextButton.icon(
                        icon: const Icon(Icons.video_library_outlined),
                        label: const Text('手机相册'),
                        onPressed: () => task.pickLocal((bytes) async {
                          if (!context.mounted) return false;
                          return await showDialog<bool>(
                                context: context,
                                builder: (dialog) => AlertDialog(
                                  title: const Text('临时复制这段视频？'),
                                  content: Text(
                                    bytes == null
                                        ? '相册无法直接读取这段视频，复制体积未知。临时副本用于阅读和回看。'
                                        : '相册无法直接读取这段视频，需要临时占用约 ${(bytes / 1048576).toStringAsFixed(1)} MiB。临时副本用于阅读和回看。',
                                  ),
                                  actions: [
                                    TextButton(
                                      onPressed: () =>
                                          Navigator.pop(dialog, false),
                                      child: const Text('取消'),
                                    ),
                                    FilledButton(
                                      onPressed: () =>
                                          Navigator.pop(dialog, true),
                                      child: const Text('临时复制'),
                                    ),
                                  ],
                                ),
                              ) ??
                              false;
                        }),
                      ),
                    ],
                  ),
                if (!task.isLocal)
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
                    task.displayTitle,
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
                      task.isLocal
                          ? '手机相册 · ${videoTime(task.part!.seconds * 1000)}'
                          : 'P${task.part!.number} · ${videoTime(task.part!.seconds * 1000)}',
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
                if (task.part != null && task.phase != 'completed')
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Text(_sizeText(task)),
                  ),
                if (task.busy) LinearProgressIndicator(value: task.fraction),
                if (task.panelStatus.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Text(task.panelStatus),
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
                        subtitle: Text(
                          task.isLocal
                              ? '关闭时按镜头变化选帧。'
                              : '关闭时按镜头变化选帧。再次阅读会重新下载并调用模型。',
                        ),
                        value: task.uniform,
                        onChanged: task.setUniform,
                      ),
                    ],
                  ),
                const SizedBox(height: 8),
                if (task.canRequestPause)
                  OutlinedButton(
                    onPressed: task.pause,
                    child: Text(task.pauseLabel),
                  ),
                if (task.phase == 'catalogPaused' ||
                    task.phase == 'paused' ||
                    task.phase == 'failed')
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
                else if (!task.isLocal || result == null)
                  FilledButton(
                    onPressed: task.part == null
                        ? null
                        : () => task.read(
                            onShared: () => _closeSharedSheet(context),
                            onDurationExceeded: (message) => _showDurationLimit(context, message),
                          ),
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

Future<void> _showDurationLimit(BuildContext context, String message) async {
  if (!context.mounted || ModalRoute.of(context)?.isCurrent != true) return;
  await showDialog<void>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: const Text('视频过长'),
      content: Text(message),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialog).pop(),
          child: const Text('知道了'),
        ),
      ],
    ),
  );
}

void _closeSharedSheet(BuildContext context) {
  if (!context.mounted || ModalRoute.of(context)?.isCurrent != true) return;
  FocusManager.instance.primaryFocus?.unfocus(disposition: UnfocusDisposition.scope);
  Navigator.of(context).pop();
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
      final vpn = task.vpnWait;
      return Semantics(
        button: true,
        label: vpn == null ? '视频阅读 $percent%，点开查看' : '${vpn.short}，点开查看',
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
                    child: vpn != null
                        ? Text(vpn.short, style: const TextStyle(color: Colors.white, fontSize: 11))
                        : Row(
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
                        _DownloadArrow(
                          moving: task.downloading && !task.pauseRequested,
                        ),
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

String _sizeText(SharedVideoTask task) {
  String size(int bytes) => bytes >= 1024 * 1024 * 1024
      ? '${(bytes / 1073741824).toStringAsFixed(1)} GiB'
      : '${(bytes / 1048576).toStringAsFixed(1)} MiB';
  if (task.isLocal)
    return task.localBytes == null ? '相册视频' : '原片 ${size(task.localBytes!)}';
  final info = task.sizeInfo;
  final video = info?.videoBytes, audio = info?.audioBytes;
  return [
    video == null
        ? '下载大小未知'
        : '视频${info!.estimated ? "约 " : " "}${size(video)}',
    if (audio != null) '若需音轨约 ${size(audio)}',
    if (task.freeBytes case final free?) '本机可用 ${size(free)}',
    if (video != null &&
        task.freeBytes != null &&
        video + 8 * 1048576 > task.freeBytes!)
      '可用空间可能不足，请先释放空间'
    else if (video != null &&
        audio != null &&
        task.freeBytes != null &&
        video + audio + 8 * 1048576 > task.freeBytes!)
      '若需下载音轨，空间可能不足',
  ].join(' · ');
}

class _DownloadArrow extends StatefulWidget {
  const _DownloadArrow({required this.moving});
  final bool moving;
  @override
  State<_DownloadArrow> createState() => _DownloadArrowState();
}

class _DownloadArrowState extends State<_DownloadArrow>
    with SingleTickerProviderStateMixin {
  late final motion = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 720),
  );
  void sync() {
    if (widget.moving && !MediaQuery.disableAnimationsOf(context)) {
      if (!motion.isAnimating) motion.repeat(reverse: true);
    } else {
      motion.stop();
      motion.value = 0;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    sync();
  }

  @override
  void didUpdateWidget(_DownloadArrow old) {
    super.didUpdateWidget(old);
    sync();
  }

  @override
  void dispose() {
    motion.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: motion,
    child: const Icon(
      Icons.arrow_downward_rounded,
      size: 14,
      color: Colors.white,
    ),
    builder: (_, child) =>
        Transform.translate(offset: Offset(0, motion.value * 2), child: child),
  );
}
