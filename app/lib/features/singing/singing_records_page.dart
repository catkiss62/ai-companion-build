import 'dart:io';

import 'package:flutter/cupertino.dart' show CupertinoPicker;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../widgets/microphone_icon.dart';
import '../../widgets/media_task_progress.dart';
import 'singing_backdrop.dart';
import 'singing_playback.dart';
import 'qq_singing_inbox.dart';
import 'singing_service.dart';
import 'singing_time_fields.dart';

String _errorText(Object error) {
  if (error is PlatformException && error.message != null) {
    return error.message!;
  }
  return error.toString().replaceFirst(
    RegExp(r'^(Bad state|Exception|StateError):\s*'),
    '',
  );
}

Future<void> _perform(
  BuildContext context,
  Future<void> Function() action,
) async {
  try {
    await action();
  } catch (error) {
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(_errorText(error))));
    }
  }
}

Future<bool> _confirm(BuildContext context, String title, String body) async =>
    await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('保留'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('删除'),
          ),
        ],
      ),
    ) ??
    false;

typedef _RecordingEdit = ({String title, String artist, int pitch});

Future<_RecordingEdit?> _recordingEdit(BuildContext context, SingingJob job) async {
  return showDialog<_RecordingEdit>(context: context, builder: (_) => _RecordingEditor(job));
}

class _RecordingEditor extends StatefulWidget {
  const _RecordingEditor(this.job);
  final SingingJob job;
  @override
  State<_RecordingEditor> createState() => _RecordingEditorState();
}

class _RecordingEditorState extends State<_RecordingEditor> {
  late String name = widget.job.displayTitle;
  late String artist = widget.job.artist;
  late int pitch = widget.job.semitones;
  late final options = [for (var i = -8; i <= 8; i++) i, if (widget.job.semitones == 12) 12];
  late final wheel = FixedExtentScrollController(initialItem: options.indexOf(pitch));
  @override
  void dispose() { wheel.dispose(); super.dispose(); }
  @override
  Widget build(BuildContext context) {
    final job = widget.job;
    final source = job.sourceLink.trim().isEmpty ? job.pageUrl : job.sourceLink;
    return AlertDialog(title: const Text('修改歌曲'), content: SingleChildScrollView(child: Column(
          mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            TextFormField(initialValue: name, maxLength: 200, decoration: const InputDecoration(labelText: '歌名'),
                onChanged: (v) => setState(() => name = v)),
            TextFormField(initialValue: artist, maxLength: 120, decoration: const InputDecoration(labelText: '歌手'),
                onChanged: (v) => artist = v),
            if (source.isNotEmpty) Row(children: [
              Expanded(child: SelectableText(source, maxLines: 3)),
              IconButton(tooltip: '复制原链接', icon: const Icon(Icons.copy),
                onPressed: () => _perform(context, () async {
                  await Clipboard.setData(ClipboardData(text: source));
                  if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('已复制原链接')));
                })),
            ]),
            const SizedBox(height: 12), const Text('相对原音源的音高'),
            SizedBox(height: 110, child: CupertinoPicker(scrollController: wheel, itemExtent: 36,
              onSelectedItemChanged: (i) => setState(() => pitch = options[i]),
              children: [for (final n in options) Center(child: Text(n == 12 ? '原记录 · 人声升八度'
                  : n == 0 ? '原调' : '${n > 0 ? "+" : ""}$n 半音'))])),
          ])), actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
            FilledButton(onPressed: name.trim().isEmpty ? null : () => Navigator.pop(context,
                (title: name.trim(), artist: artist.trim(), pitch: pitch)),
              child: Text(pitch == job.semitones ? '保存' : '生成新版本')),
          ]);
  }
}

class SingingRecordsPage extends StatefulWidget {
  const SingingRecordsPage({super.key});
  @override
  State<SingingRecordsPage> createState() => _SingingRecordsPageState();
}

class _SingingRecordsPageState extends State<SingingRecordsPage> {
  final service = SingingService.instance;
  late Future<void> _ready;

  @override
  void initState() {
    super.initState();
    _ready = service.initialize();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('唱歌记录')),
    body: FutureBuilder<void>(
      future: _ready,
      builder: (context, ready) {
        if (ready.hasError) {
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('读取失败 · ${_errorText(ready.error!)}'),
                TextButton(
                  onPressed: () =>
                      setState(() => _ready = service.initialize()),
                  child: const Text('重试'),
                ),
              ],
            ),
          );
        }
        if (ready.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        return ListenableBuilder(
          listenable: service,
          builder: (context, _) {
            final jobs = service.jobs;
            return ListView.builder(
              padding: const EdgeInsets.fromLTRB(14, 8, 14, 24),
              itemCount: jobs.length + 1,
              itemBuilder: (context, index) {
                if (index > 0) {
                  return _SongTile(
                    service: service,
                    job: jobs[index - 1],
                    inChat: false,
                  );
                }
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                const Icon(Icons.library_music_outlined),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Text(
                                    service.hasModel
                                        ? service.modelName
                                        : '歌声模型包',
                                    style: Theme.of(
                                      context,
                                    ).textTheme.titleMedium,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            Text(
                              service.modelBusy
                                  ? '正在处理本地模型包…'
                                  : service.hasModel
                                  ? '本机占用 ${(service.modelBytes / 1048576).toStringAsFixed(1)} MiB'
                                  : '先导入要使用的歌声模型 ZIP 包。',
                            ),
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 6,
                              children: [
                                TextButton.icon(
                                  icon: const Icon(Icons.folder_open),
                                  label: Text(
                                    service.hasModel ? '更换模型包' : '导入模型包',
                                  ),
                                  onPressed: service.modelBusy || service.busy
                                      ? null
                                      : () => _perform(
                                          context,
                                          service.importModel,
                                        ),
                                ),
                                if (service.hasModel)
                                  TextButton.icon(
                                    icon: const Icon(Icons.delete_outline),
                                    label: const Text('删除模型'),
                                    onPressed: service.modelBusy || service.busy
                                        ? null
                                        : () async {
                                            if (await _confirm(
                                                  context,
                                                  '删除歌声模型包？',
                                                  '将释放本机模型空间。已经生成的歌曲仍可播放。',
                                                ) &&
                                                context.mounted) {
                                              await _perform(
                                                context,
                                                service.removeModel,
                                              );
                                            }
                                          },
                                  ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                    QqSingingInbox(singer: service),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(6, 16, 6, 8),
                      child: Text(
                        jobs.isEmpty
                            ? '还没有唱歌记录。在聊天里说「唱一首月亮代表我的心」就能点歌。'
                            : '歌曲 · ${jobs.length}',
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                    ),
                  ],
                );
              },
            );
          },
        );
      },
    ),
  );
}

class SingingProgress extends StatelessWidget {
  const SingingProgress({super.key, required this.service});
  final SingingService service;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: service,
    builder: (context, _) {
      final job = service.progressJob;
      if (job == null) return const SizedBox.shrink();
      final percent = (job.progress.clamp(0.0, 1.0) * 100).round();
      return MediaTaskProgress(
        icon: const MicrophoneIcon(),
        percent: percent,
        label: '唱歌 ${job.displayTitle}，${job.stage}，$percent%，点开查看',
        onTap: () => Navigator.push(
          context,
          SingingBackdropRoute(builder: (_) => const SingingRecordsPage()),
        ),
      );
    },
  );
}

class SingingChatCard extends StatelessWidget {
  const SingingChatCard({
    super.key,
    required this.service,
    required this.messageId,
  });
  final SingingService service;
  final String messageId;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: service,
      builder: (_, _) {
        final SingingJob? job;
        if (messageId.startsWith('singing-result.')) {
          final parts = messageId.split('.');
          if (parts.length != 3) return const SizedBox.shrink();
          job = service.byId(parts[1]);
          if (job == null || !job.playable || job.attempt != parts[2]) {
            return const SizedBox.shrink();
          }
        } else {
          job = service.forRequest(messageId);
        }
        if (job == null) return const SizedBox.shrink();
        return _SongTile(service: service, job: job, inChat: true);
      },
    );
  }
}

class _SongTile extends StatelessWidget {
  const _SongTile({
    required this.service,
    required this.job,
    required this.inChat,
  });
  final SingingService service;
  final SingingJob job;
  final bool inChat;

  @override
  Widget build(BuildContext context) {
    final status = switch (job.status) {
      'completed' => '已生成',
      'awaiting_segment' => '等待选择片段',
      'awaiting_confirmation' => '等待你确认',
      'interrupted' => '已中断',
      'cancelled' => '已取消',
      'failed' => '生成失败',
      'unavailable' => '没有可播放的成品',
      'queued' => '等待生成',
      _ => '生成中',
    };
    final source = [
      job.provider,
      job.sourceTitle,
      job.artist,
    ].where((s) => s.isNotEmpty).join(' · ');
    final canPlay = job.playable;
    final title = job.versionTitle;
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 8, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (canPlay)
                  const Icon(Icons.music_note_rounded)
                else
                  const MicrophoneIcon(),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                if (!inChat && canPlay)
                  IconButton(
                    tooltip: '修改歌曲',
                    icon: const Icon(Icons.edit_outlined),
                    onPressed: () async {
                      final edit = await _recordingEdit(context, job);
                      if (edit != null && context.mounted) {
                        await _perform(
                          context,
                          () => service.editRecording(job, edit.title, edit.artist, edit.pitch),
                        );
                      }
                    },
                  ),
                if (!inChat && !job.active)
                  IconButton(
                    icon: const Icon(Icons.delete_outline),
                    tooltip: '删除这条记录',
                    onPressed: () async {
                      if (await _confirm(
                            context,
                            '删除《$title》？',
                            '将同时移除这条记录与它的本地录音。',
                          ) &&
                          context.mounted) {
                        await _perform(
                          context,
                          () => service.deleteRecord(job.id),
                        );
                      }
                    },
                  ),
              ],
            ),
            Text(
              [
                job.aCappella ? '清唱' : '带伴奏',
                job.segmentLabel,
                if (job.isPreview && job.segmentMode != 'full') '试听音源',
                if (job.pitchMode == 'octave') job.pitchLabel,
                if (job.durationMs > 0)
                  '${job.durationMs ~/ 60000}:${(job.durationMs ~/ 1000 % 60).toString().padLeft(2, '0')}',
                job.active && job.stage.isNotEmpty ? job.stage : status,
              ].join(' · '),
            ),
            if (source.isNotEmpty)
              Text(
                '音源 · $source',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            if (job.active)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: LinearProgressIndicator(
                  value: job.progress > 0
                      ? job.progress.clamp(0.0, 1.0).toDouble()
                      : null,
                ),
              ),
            if (job.error.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  job.error,
                  style:
                      job.status == 'awaiting_confirmation' ||
                          job.status == 'awaiting_segment'
                      ? null
                      : TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            Wrap(
              spacing: 4,
              children: [
                if (canPlay)
                  TextButton.icon(
                    icon: const Icon(Icons.play_arrow),
                    label: const Text('播放'),
                    onPressed: () => _perform(context, () async {
                      final duration = await SingingService.recordingDuration(
                        File(job.outputPath),
                        job,
                      );
                      if (duration == null) {
                        throw StateError('录音文件缺失、损坏或时长与所选片段不符。');
                      }
                      if (context.mounted) {
                        await playSingingRecord(context, title, job.outputPath);
                      }
                    }),
                  ),
                if (job.status == 'awaiting_confirmation')
                  if (job.localChoices.isEmpty)
                    TextButton(
                      onPressed: () =>
                          _perform(context, () => service.confirmCard(job)),
                      child: Text(job.allowMuxed ? '同意下载合流文件' : '确认这首歌'),
                    )
                  else
                    for (var i = 0; i < job.localChoices.length; i++)
                      TextButton(
                        onPressed:
                            service.byId(job.localChoices[i])?.playable == true
                            ? () => _perform(
                                context,
                                () => service.confirmCard(job, choice: i + 1),
                              )
                            : null,
                        child: Text('选第${i + 1}个录音'),
                      ),
                if (job.status == 'awaiting_segment') ...[
                  TextButton(
                    onPressed: () async {
                      final range = await chooseSingingTimes(context);
                      if (range != null && context.mounted) {
                        await _perform(
                          context,
                          () => service.chooseSegment(
                            job.id,
                            startMs: range.startMs,
                            endMs: range.endMs,
                          ),
                        );
                      }
                    },
                    child: const Text('填写起止时间'),
                  ),
                  TextButton(
                    onPressed: () => _perform(
                      context,
                      () => service.chooseSegment(job.id, fullSong: true),
                    ),
                    child: const Text('改唱整首'),
                  ),
                ],
                if (job.active ||
                    job.status == 'awaiting_confirmation' ||
                    job.status == 'awaiting_segment')
                  TextButton(
                    onPressed: () =>
                        _perform(context, () => service.cancel(job.id)),
                    child: const Text('取消'),
                  ),
                if (job.canRetry && service.hasModel)
                  TextButton(
                    onPressed: service.modelBusy
                        ? null
                        : () => _perform(context, () => service.retry(job.id)),
                    child: const Text('重试'),
                  ),
                if (inChat && (!canPlay || !service.hasModel))
                  TextButton(
                    onPressed: () => Navigator.push(
                      context,
                      SingingBackdropRoute(
                        builder: (_) => const SingingRecordsPage(),
                      ),
                    ),
                    child: Text(service.hasModel ? '唱歌记录' : '管理模型'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
