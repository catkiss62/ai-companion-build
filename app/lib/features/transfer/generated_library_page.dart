import 'package:flutter/material.dart';

import '../../core/storage/generated_image_library.dart';

/// A one-off lightweight export is requested only through this page. It never
/// changes the ordinary save button or the encrypted device takeover flow.
class GeneratedLibraryPage extends StatefulWidget {
  const GeneratedLibraryPage({super.key, required this.library});

  final GeneratedImageLibrary library;

  @override
  State<GeneratedLibraryPage> createState() => _GeneratedLibraryPageState();
}

class _GeneratedLibraryPageState extends State<GeneratedLibraryPage> {
  bool? _supported;
  bool? _enabled;
  bool _albumEnabled = false;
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
      final albumEnabled = enabled && await widget.library.albumEnabled;
      if (!mounted) return;
      setState(() {
        _supported = supported;
        _enabled = enabled;
        _albumEnabled = albumEnabled;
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
      message = '操作未完成，请检查存储空间和目录权限。App 内原图仍保留。';
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _status = message;
    });
  }

  Future<void> _toggle(bool on) => _run(() async {
    await widget.library.setEnabled(on);
    if (mounted) {
      setState(() {
        _enabled = on;
        if (!on) _albumEnabled = false;
      });
    }
    return on
        ? '已开启生图保存。旧生图会在后台分批补存。'
        : '已停止自动保存，现有图片库副本仍保留。';
  });

  Future<void> _toggleAlbum(bool on) => _run(() async {
    await widget.library.setAlbumEnabled(on);
    if (mounted) setState(() => _albumEnabled = on);
    return on
        ? '正在后台补存已有收藏。以后新收藏的图片也会自动保存。'
        : '已停止保存相册收藏。仍会自动保存生图，已有副本不删除。';
  });

  Future<void> _verify() => _run(() async {
    final result = await widget.library.sync(verify: true);
    final scope = _albumEnabled ? '生图与相册收藏' : '生图';
    if (result.total == 0) return '当前范围内没有可核对的图片。';
    return '${scope}去重后共 ${result.total} 张，已核对 ${result.saved} 张。'
        '${result.failed == 0 ? '' : '有 ${result.failed} 张未核实，备份会保留可用的原图。'}';
  });

  Future<void> _authorize() => _run(() async {
    final selected = await widget.library.pickDirectory();
    return selected
        ? '已授权读取原图片库。现在可以返回恢复轻量备份。'
        : '未授权。请选择 Download 下的「小鲸鱼图片库」文件夹。';
  });

  @override
  Widget build(BuildContext context) {
    final ready = !_busy && _enabled == true;
    return Scaffold(
      appBar: AppBar(title: const Text('小鲸鱼图片库')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (_supported == false)
            const Text('图片库需要 Android 10 或更高版本。仍可返回上一页保存普通备份。')
          else ...[
            const SelectableText('Download/小鲸鱼图片库/'),
            const SizedBox(height: 8),
            const Text('图片库会在共享目录另存一份原图，占用额外空间。文件管理器和有权限的应用可能看到这些图片。'),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('自动保存生图原图'),
              subtitle: const Text('包括聊天、日记和相册中的生图。'),
              value: _enabled == true,
              onChanged: _busy || _enabled == null ? null : _toggle,
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('同时保存相册收藏'),
              subtitle: const Text('把相册里已有和新收藏的聊天图、网页图也存到共享目录。你发来但未被收藏的图片不在其中。'),
              value: _albumEnabled,
              onChanged: ready ? _toggleAlbum : null,
            ),
            if (_busy)
              const LinearProgressIndicator()
            else if (_status.isNotEmpty)
              Semantics(liveRegion: true, child: Text(_status)),
            if (_enabled == null && _status.isNotEmpty)
              TextButton(onPressed: _load, child: const Text('重试')),
            OutlinedButton(
              onPressed: ready ? _verify : null,
              child: const Text('核对并补存'),
            ),
            const Divider(height: 32),
            Text('轻量备份', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            const Text('只有核实图片库副本后，备份才可能用预览代替原图。恢复时会在本机找回原图，找不到就只保留预览。'),
            if (_albumEnabled)
              const Text('轻量备份含相册收藏预览时，请用当前或更新版本恢复。需用旧版恢复时，请在上一页保存完整备份。'),
            const SizedBox(height: 8),
            const Text('手机丢失时，同机图片库也可能一起丢失。换机前请用上一页的「保存备份」并把文件另存到其他设备。'),
            const SizedBox(height: 10),
            FilledButton(
              onPressed: ready ? () => Navigator.pop(context, true) : null,
              child: const Text('保存轻量备份'),
            ),
            if (_enabled == false)
              const Text('开启自动保存后可创建轻量备份。'),
            const Divider(height: 32),
            const Text('重装或换机后，先将原图片库放回上面的目录并重新授权，再恢复轻量备份。读取旧库无需开启自动保存。'),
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
