import 'package:flutter/material.dart';

import 'singing_service.dart';

class SongBackupPage extends StatefulWidget {
  const SongBackupPage({super.key});

  @override
  State<SongBackupPage> createState() => _SongBackupPageState();
}

class _SongBackupPageState extends State<SongBackupPage> {
  final _service = SingingService.instance;
  late final _cloud = _service.cloud;
  late final _changes = Listenable.merge([_service, _cloud]);
  bool _waiting = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    await _cloud.load();
    if (mounted) setState(() => _waiting = false);
  }

  Future<void> _run(Future<String> Function() action) async {
    if (_waiting) return;
    setState(() => _waiting = true);
    String message;
    try {
      message = await action();
    } catch (_) {
      // Never surface a platform exception or request details to the user.
      message = '操作未完成，请稍后再试';
    } finally {
      if (mounted) setState(() => _waiting = false);
    }
    if (!mounted || message.isEmpty) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _editToken() async {
    final form = GlobalKey<FormState>();
    var input = '';
    final save = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        scrollable: true,
        title: Text(_cloud.configured ? '更换 GitHub Token' : '配置 GitHub Token'),
        content: Form(
          key: form,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('仅授权 little-whale-songs 仓库，Contents 需要读写权限。Token 仅保存在这台设备。'),
              const SizedBox(height: 16),
              TextFormField(
                autofocus: true,
                obscureText: true,
                enableSuggestions: false,
                autocorrect: false,
                enableIMEPersonalizedLearning: false,
                keyboardType: TextInputType.visiblePassword,
                decoration: const InputDecoration(
                  labelText: '粘贴 GitHub Token',
                  border: OutlineInputBorder(),
                ),
                validator: (value) =>
                    (value ?? '').trim().isEmpty ? '请先填写 Token' : null,
                onChanged: (value) => input = value.trim(),
              ),
              if (_cloud.automatic) ...[
                const SizedBox(height: 12),
                Text(_cloud.wifiOnly
                    ? '保存后，连接 Wi-Fi 时会自动备份歌曲。'
                    : '保存后会自动备份歌曲，可能使用移动数据。'),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              if (form.currentState!.validate()) Navigator.pop(dialog, true);
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (save == true && mounted) await _run(() => _cloud.saveToken(input));
    input = '';
  }

  Future<void> _clearToken() async {
    final clear = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('移除本机 Token？'),
        content: const Text('这台设备将停止云端备份。已保存的录音和云端文件都会保留。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('移除'),
          ),
        ],
      ),
    );
    if (clear == true && mounted) await _run(() => _cloud.saveToken(''));
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('歌曲云端备份')),
        body: SafeArea(
          child: ListenableBuilder(listenable: _changes, builder: _body),
        ),
      );

  Widget _body(BuildContext context, Widget? child) {
    final theme = Theme.of(context);
    final caption = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
      height: 1.5,
    );
    final jobs = _service.jobs.where((job) => job.status == 'completed');
    final saved = jobs.where((job) => job.backedUp).length;
    final local = jobs.where((job) => job.playable).length;
    final canRestore = jobs.any((job) => job.hasRecordingKey);
    final unlinked = jobs.where((job) => !job.playable && !job.hasRecordingKey).length;
    final busy = _waiting || _cloud.busy;
    final ready = !busy && _cloud.configured;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
      children: [
        Card(
          child: Column(
            children: [
              ListTile(
                leading: Icon(Icons.lock_outline, color: theme.colorScheme.primary),
                title: const Text('little-whale-songs'),
                subtitle: Text(_cloud.configured ? '本机已配置 Token' : '本机尚未配置 Token'),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                child: Wrap(
                  spacing: 8,
                  children: [
                    FilledButton.tonal(
                      onPressed: busy ? null : _editToken,
                      child: Text(_cloud.configured ? '更换 Token' : '配置 Token'),
                    ),
                    TextButton(
                      onPressed: ready ? () => _run(_cloud.check) : null,
                      child: const Text('测试连接'),
                    ),
                    if (_cloud.configured)
                      TextButton(
                        onPressed: ready ? _clearToken : null,
                        child: const Text('移除 Token'),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
        if (busy) const LinearProgressIndicator(),
        if (_cloud.message.isNotEmpty)
          Semantics(
            liveRegion: true,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Text(_cloud.message, style: theme.textTheme.bodyMedium),
            ),
          ),
        Card(
          child: Column(
            children: [
              SwitchListTile(
                title: const Text('自动上传'),
                subtitle: const Text('歌曲生成后备份原始 WAV 文件'),
                value: _cloud.automatic,
                onChanged: busy ? null : (value) => _run(() => _cloud.setAutomatic(value)),
              ),
              const Divider(height: 1, indent: 16, endIndent: 16),
              SwitchListTile(
                title: const Text('仅 Wi-Fi 自动上传'),
                value: _cloud.wifiOnly,
                onChanged: busy ? null : (value) => _run(() => _cloud.setWifiOnly(value)),
              ),
            ],
          ),
        ),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('本机 $local 首 · 已备份 $saved 首', style: theme.textTheme.titleMedium),
                const SizedBox(height: 8),
                Text('手动传输可能使用移动数据。只下载与唱歌记录匹配的录音。', style: caption),
                if (unlinked > 0)
                  Text('另有 $unlinked 首缺少匹配信息，需在保留原录音的设备上补传并重新导出存档。', style: caption),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 12,
                  children: [
                    FilledButton.icon(
                      onPressed: ready && local > 0 ? () => _run(_cloud.uploadAll) : null,
                      icon: const Icon(Icons.cloud_upload_outlined),
                      label: const Text('一键补传'),
                    ),
                    OutlinedButton.icon(
                      onPressed: ready && canRestore ? () => _run(_cloud.downloadAll) : null,
                      icon: const Icon(Icons.cloud_download_outlined),
                      label: const Text('一键补下载'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(16),
          child: Text(
            '补传后请重新导出存档，保留最新的歌曲记录。换设备回档后，重新填写 Token 即可按需下载。',
            style: caption,
          ),
        ),
      ],
    );
  }
}
