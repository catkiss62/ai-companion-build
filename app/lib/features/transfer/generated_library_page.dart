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
    if (mounted) setState(() => _enabled = on);
    return on
        ? '正在后台补存已有图片。新图片会自动保存。'
        : '已停止自动保存，现有图片库副本仍保留。';
  });

  Future<void> _verify() => _run(() async {
    final result = await widget.library.sync(verify: true);
    if (result.total == 0) return '目前没有可核对的图片。';
    final existing = result.saved - result.repaired;
    return '去重后共 ${result.total} 张，已有 $existing 张，本次补存 ${result.repaired} 张。'
        '${result.failed == 0 ? '' : '有 ${result.failed} 张未核实，请检查原图、目录权限和剩余空间。'}';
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
            const Text('手动核对会从 App 补回缺失的原图，保留你在图片库里修改过的文件。'),
            OutlinedButton(
              onPressed: ready ? _verify : null,
              child: const Text('核对并补存'),
            ),
            const Divider(height: 32),
            Text('轻量备份', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            const Text('已核实副本的图片可只存预览。恢复时若找不到原图，将只保留预览。'),
            const SizedBox(height: 8),
            const Text('含相册收藏预览的备份请用当前或更新版本恢复。换机或使用旧版时，请在上一页「保存备份」，将完整备份另存到其他设备。'),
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
