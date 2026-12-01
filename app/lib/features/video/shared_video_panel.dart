import 'dart:async';
import 'package:flutter/material.dart';
import 'bili_source.dart';
import 'video_reader.dart';

class SharedVideoTask extends ChangeNotifier {
  final link = TextEditingController(), note = TextEditingController();
  VideoListing? listing;
  VideoPart? part;
  VideoReading? result;
  VideoReader? _reader;
  String status = '', error = '';
  bool busy = false, uniform = false;
  int _generation = 0;

  void resetInput() {
    listing = null;
    part = null;
    result = null;
    error = '';
    status = '';
    notifyListeners();
  }

  void choose(int? cid) {
    if (cid == null) return;
    part = listing!.parts.firstWhere((p) => p.cid == cid);
    result = null;
    error = '';
    notifyListeners();
  }

  void setUniform(bool value) {
    uniform = value;
    result = null;
    notifyListeners();
  }

  Future<void> _run(
    Future<void> Function(VideoReader, int) action,
    String opening,
  ) async {
    if (busy) return;
    final generation = ++_generation;
    busy = true;
    error = '';
    status = opening;
    notifyListeners();
    VideoReader? reader;
    try {
      reader = await VideoReader.begin();
      if (generation != _generation) return;
      _reader = reader;
      await action(reader, generation);
    } catch (e) {
      if (generation == _generation) {
        error = videoError(e);
        status = '';
      }
    } finally {
      if (reader != null) await reader.close();
      if (generation == _generation) {
        _reader = null;
        busy = false;
        notifyListeners();
      }
    }
  }

  Future<void> resolve() => _run((reader, g) async {
    final value = await reader.source.resolve(link.text);
    if (g != _generation) return;
    listing = value;
    part = value.initial;
    status = '';
    if (part == null) error = '链接指定的分 P 不在当前目录，请重新选择';
  }, '正在读取分 P 目录');

  Future<void> read() async {
    final video = listing, selected = part;
    if (video == null || selected == null || busy) return;
    result = null;
    final focus = note.text.trim();
    await _run((reader, g) async {
      final value = await reader.read(video, selected, focus, uniform, (text) {
        if (g == _generation) {
          status = text;
          notifyListeners();
        }
      });
      if (g == _generation) {
        result = value;
        status = '';
      }
    }, '正在准备阅读');
  }

  void cancel() {
    _generation++;
    final reader = _reader;
    _reader = null;
    if (reader != null) unawaited(reader.close());
    busy = false;
    status = '已停止本次阅读';
    error = '';
    notifyListeners();
  }

  @override
  void dispose() {
    _generation++;
    final reader = _reader;
    if (reader != null) unawaited(reader.close());
    link.dispose();
    note.dispose();
    super.dispose();
  }
}

Future<void> showSharedVideo(
  BuildContext context,
  SharedVideoTask task,
) => showModalBottomSheet<void>(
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
          bottom: MediaQuery.viewInsetsOf(context).bottom,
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
                enabled: !task.busy,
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
                    onChanged: task.busy ? null : task.choose,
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
                enabled: !task.busy,
                minLines: 1,
                maxLines: 3,
                decoration: const InputDecoration(labelText: '想和她说些什么（选填）'),
              ),
              const SizedBox(height: 12),
              if (task.busy) const LinearProgressIndicator(),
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
              if (!task.busy && task.listing != null)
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
              if (task.busy)
                TextButton(onPressed: task.cancel, child: const Text('停止本次阅读'))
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
                  child: Text(
                    result == null ? '分享给她 · 仅 Wi-Fi' : '重新阅读 · 仅 Wi-Fi',
                  ),
                ),
            ],
          ),
        ),
      );
    },
  ),
);
