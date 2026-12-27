import 'package:flutter/material.dart';

import '../../core/storage/generated_image_library.dart';

/// Manage local copies independently of export and restore.
class GeneratedLibraryPage extends StatefulWidget {
  const GeneratedLibraryPage({super.key, required this.library});

  final GeneratedImageLibrary library;

  @override
  State<GeneratedLibraryPage> createState() => _GeneratedLibraryPageState();
}

class _GeneratedLibraryPageState extends State<GeneratedLibraryPage> {
  bool? _supported;
  bool? _enabled;
  bool _busy = false;
  String _status = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final supported = await widget.library.supported;
      final enabled = supported && await widget.library.enabled;
      if (!mounted) return;
      setState(() {
        _supported = supported;
        _enabled = enabled;
        _status = '';
      });
    } catch (_) {
      if (mounted) setState(() => _status = '暂时读不到图片库设置，请重试。');
    }
  }

  Future<void> _run(Future<String> Function() task) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _status = '';
    });
    String message;
    try {
      message = await task();
    } catch (_) {
      message = '操作未完成，请检查当前存档、存储空间和目录权限。';
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _status = message;
    });
  }

  Future<void> _toggle(bool on) => _run(() async {
    await widget.library.setEnabled(on);
    if (mounted) setState(() => _enabled = on);
    return on
        ? '正在后台补存已有图片。新图片会自动保存。'
        : '已停止自动保存，现有图片库副本仍保留。';
  });

  Future<void> _verify() => _run(() async {
    final failures = <ImageLibraryFailure, int>{};
    final checked = await widget.library.checkAndRecover(onFailure: (cause) {
      failures[cause] = (failures[cause] ?? 0) + 1;
    });
    final result = checked.copies;
    final existing = result == null ? 0 : result.saved - result.repaired;
    final known = failures.values.fold<int>(0, (sum, count) => sum + count);
    final messages = [
      if (result != null && result.total > 0)
        '去重后共 ${result.total} 张，已有 $existing 张，本次补存 ${result.repaired} 张。',
      if (result != null && result.failed > 0) '有 ${result.failed} 张未核实。',
      for (final entry in failures.entries)
        switch (entry.key) {
          ImageLibraryFailure.access => '${entry.value} 张缺少访问权限，请重新选择图片库目录。',
          ImageLibraryFailure.unreadable => '${entry.value} 张无法读取目录或已有副本，请稍后重试。',
          ImageLibraryFailure.source => '${entry.value} 张在 App 内缺少可用原图。',
          ImageLibraryFailure.write => '${entry.value} 张写入或回读失败，请检查剩余空间。',
          ImageLibraryFailure.unknown => '${entry.value} 张核对失败，请重试。',
        },
      if (result != null && result.failed > known) '核对未完成，请重试。',
      if (checked.found > 0) '已为当前存档找回 ${checked.found} 张原图。',
      if (checked.missing > 0) '仍有 ${checked.missing} 张只有预览，请检查原文件、目录授权和剩余空间。',
    ];
    return messages.isNotEmpty ? messages.join('\n')
        : result == null ? '当前没有需要找回的预览图。' : '目前没有可核对的图片。';
  });

  Future<void> _authorize() => _run(() async {
    final selected = await widget.library.pickDirectory();
    return selected
        ? '已授权读取原图片库。可以核对找回原图，也可以返回恢复备份。'
        : '未授权。请选择 Download 下的「小鲸鱼图片库」文件夹。';
  });

  @override
  Widget build(BuildContext context) {
    final ready = !_busy && _supported == true && _enabled != null;
    return Scaffold(
      appBar: AppBar(title: const Text('小鲸鱼图片库')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (_supported == false)
            const Text('图片库需要 Android 10 或更高版本。仍可保存完整存档。')
          else ...[
            const SelectableText('Download/小鲸鱼图片库/'),
            const SizedBox(height: 8),
            const Text('原图另存到共享目录，会占用额外空间。文件管理器和有权限的应用可以查看。'),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('自动保存相册原图'),
              subtitle: const Text('包括生图和相册已收藏的聊天图、网页图。未收藏的聊天附件不保存。'),
              value: _enabled == true,
              onChanged: _busy || _enabled == null ? null : _toggle,
            ),
            if (_busy)
              const LinearProgressIndicator()
            else if (_status.isNotEmpty)
              Semantics(liveRegion: true, child: Text(_status)),
            if (_enabled == null && _status.isNotEmpty)
              TextButton(onPressed: _load, child: const Text('重试')),
            Text(_enabled == true
                ? '核对时会从 App 补存缺少的副本，保留你修改过的文件，也会为当前存档的预览图找回原图。'
                : '自动保存已关闭。仍可从图片库找回当前存档缺失的原图，不会向目录写入文件。'),
            OutlinedButton(
              onPressed: ready ? _verify : null,
              child: Text(_enabled == true ? '核对、补存并找回' : '核对并找回原图'),
            ),
            const Divider(height: 32),
            const Text('重装或换机后，将图片库按原目录和文件名放回，重新授权后再恢复轻量备份。已恢复的预览图可在这里找回原图。'),
            OutlinedButton(
              onPressed: _busy || _supported != true ? null : _authorize,
              child: const Text('重新选择图片库目录'),
            ),
          ],
        ],
      ),
    );
  }
}
