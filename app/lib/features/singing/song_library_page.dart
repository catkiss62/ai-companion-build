import 'package:flutter/material.dart';

import 'singing_service.dart';

class SongLibraryPage extends StatefulWidget {
  const SongLibraryPage({super.key, required this.service});

  final SingingService service;

  @override
  State<SongLibraryPage> createState() => _SongLibraryPageState();
}

class _SongLibraryPageState extends State<SongLibraryPage> {
  SongLibrary get library => widget.service.library;
  bool? _supported;
  bool _enabled = false;
  bool _waiting = false;
  String _hint = '';

  @override
  void initState() {
    super.initState();
    _run(() async {
      _supported = await library.supported;
    });
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_waiting) return;
    setState(() {
      _waiting = true;
      _hint = '';
    });
    try {
      await action();
      _enabled = await library.enabled;
    } catch (_) {
      _hint = '操作未完成，请检查可用空间和目录权限后重试。';
    } finally {
      if (mounted) setState(() => _waiting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('本地歌曲库')),
      body: ListenableBuilder(
        listenable: library,
        builder: (context, _) {
          final ready = _supported == true && !_waiting && !library.busy;
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('自动保存和找回录音'),
                subtitle: const Text('Download/小鲸鱼歌曲库/'),
                value: _enabled,
                onChanged: ready ? (value) => _run(() async {
                  await library.setEnabled(value);
                }) : null,
              ),
              if (_supported == false)
                const Text('需要 Android 10 或更高版本。'),
              const Text('仅对本机生效。开启时会补存已有成品，以后每首新歌会自动多存一份 WAV，占用额外空间。下载目录里的文件可通过文件管理器查看。'),
              const SizedBox(height: 12),
              const Text('恢复存档时先找 App 内的录音，缺失时再按当前记录的校验信息找回。仅有 WAV 无法重建记录。关闭本功能或删除记录都会保留目录里的副本。'),
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: ready && _enabled
                    ? () => _run(() => library.sync()) : null,
                icon: const Icon(Icons.sync),
                label: const Text('补存并找回'),
              ),
              const SizedBox(height: 16),
              const Text('用轻量或旧版备份换机时，请把歌曲库按原文件名放回上述位置，授权该文件夹并开启自动保存，再恢复对应存档。完整存档中已打包的录音可直接恢复。'),
              OutlinedButton.icon(
                onPressed: ready ? () => _run(() async {
                  final ok = await library.pickDirectory();
                  _hint = ok ? '已授权歌曲目录。' : '未选择歌曲目录。';
                }) : null,
                icon: const Icon(Icons.folder_open_outlined),
                label: const Text('授权已有歌曲目录'),
              ),
              if (_waiting || library.busy) const LinearProgressIndicator(),
              if (_hint.isNotEmpty) Text(_hint),
              if (library.message.isNotEmpty) Text(library.message),
            ],
          );
        },
      ),
    );
  }
}
