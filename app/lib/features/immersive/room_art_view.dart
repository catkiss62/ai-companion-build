import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../core/immersive/room_art_engine.dart' show ArtMap;
import '../../core/immersive/room_art_service.dart';
import '../../core/immersive/room_art_settings.dart';
import '../../widgets/action_tint_text.dart';
import '../illustration/illustration_settings_page.dart';

typedef RoomArtTranslate = Future<String> Function(String, String);

class RoomArtSettingsPage extends StatefulWidget {
  const RoomArtSettingsPage({
    super.key,
    required this.settings,
    this.smallForm = false,
    required this.save,
    required this.translate,
  });

  final ArtMap settings;
  final bool smallForm;
  final Future<void> Function(ArtMap) save;
  final RoomArtTranslate translate;

  @override
  State<RoomArtSettingsPage> createState() => _RoomArtSettingsPageState();
}

class _RoomArtSettingsPageState extends State<RoomArtSettingsPage> {
  static const _advanced = {
    'width': '宽度', 'height': '高度', 'steps': '步数',
    'scale': '引导值', 'sampler': '采样器', 'noise': '噪声调度',
  };
  late final ArtMap _cfg = RoomArtSettings.normalize(widget.settings);
  late final Map<String, TextEditingController> _fields = {
    for (final key in [
      'playerLook', ..._advanced.keys,
      for (final id in RoomArtSettings.styles.keys)
        for (final field in RoomArtSettings.promptFields.keys) '$id$field',
    ]) key: TextEditingController(text: '${_cfg[key]}'),
  };
  String? _error;
  bool _saving = false;

  @override
  void dispose() {
    for (final controller in _fields.values) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    final draft = {
      ..._cfg,
      for (final entry in _fields.entries) entry.key: entry.value.text.trim(),
    };
    final cfg = RoomArtSettings.normalize(draft);
    for (final key in ['width', 'height', 'steps', 'scale']) {
      final n = key == 'scale'
          ? double.tryParse(draft[key])
          : int.tryParse(draft[key]);
      if (n == null || n != cfg[key]) {
        setState(() => _error = switch (key) {
          'scale' => '引导值应在 0.1 到 30 之间。',
          'steps' => '步数应为 1 到 100 的整数。',
          _ => '宽高应为 64 到 4096 之间的 64 倍数。',
        });
        return;
      }
    }
    for (final key in ['sampler', 'noise']) {
      if (draft[key] == '') {
        setState(() => _error = '请填写${_advanced[key]}。');
        return;
      }
    }
    for (final id in RoomArtSettings.styles.keys) {
      if (draft['${id}Look'] == '') {
        setState(() => _error = '请填写${RoomArtSettings.styles[id]}的小鲸鱼外观。');
        return;
      }
    }
    setState(() { _error = null; _saving = true; });
    try {
      await widget.save(cfg);
      if (mounted) Navigator.of(context).pop();
    } catch (_) {
      if (mounted) {
        setState(() { _saving = false; _error = '插图设置保存失败，请重试。'; });
      }
    }
  }

  Widget _choices(String key, Map<String, String> items) => Wrap(
    spacing: 10,
    children: [
      for (final item in items.entries)
        ChoiceChip(
          label: Text(item.value),
          selected: _cfg[key] == item.key,
          onSelected: (_) => setState(() => _cfg[key] = item.key),
        ),
    ],
  );

  Future<void> _tags(String key, String label) async {
    final result = await Navigator.of(context).push<String>(MaterialPageRoute(
      builder: (_) => _TagEditor(
        title: label, value: _fields[key]!.text, translate: widget.translate,
      ),
    ));
    if (result != null && mounted) _fields[key]!.text = result;
  }

  Widget _prompt(String key, String label) => Padding(
    padding: const EdgeInsets.only(top: 14),
    child: TextField(
      key: ValueKey(key),
      controller: _fields[key],
      minLines: key == 'playerLook' ? 1 : 2,
      maxLines: 5,
      autocorrect: false,
      enableSuggestions: false,
      decoration: InputDecoration(
        labelText: label,
        alignLabelWithHint: true,
        hintText: key == 'playerLook' ? '留空时按剧情决定' : '中英文标签，逗号分隔',
        suffixIcon: IconButton(
          tooltip: '编辑标签与查看中文',
          onPressed: () => _tags(key, label),
          icon: const Icon(Icons.sell_outlined, size: 19),
        ),
      ),
    ),
  );

  void _restore(Iterable<String> keys) {
    final defaults = RoomArtSettings.defaults();
    for (final key in keys) {
      _fields[key]!.text = '${defaults[key]}';
    }
    if (keys.contains('steps')) setState(() => _cfg['quality'] = true);
  }

  Widget _parameter(String key) => Padding(
    padding: const EdgeInsets.only(top: 12),
    child: TextField(
      controller: _fields[key],
      autocorrect: false,
      keyboardType: ['noise', 'sampler'].contains(key)
          ? TextInputType.text
          : TextInputType.numberWithOptions(decimal: key == 'scale'),
      decoration: InputDecoration(labelText: _advanced[key]),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final id = _cfg['style'] as String;
    return Scaffold(
      appBar: AppBar(title: const Text('插图设置')),
      bottomNavigationBar: SafeArea(
        minimum: const EdgeInsets.fromLTRB(16, 6, 16, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_error != null)
              Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
            FilledButton(
              onPressed: _saving ? null : _save,
              child: Text(_saving ? '保存中…' : '保存插图设置'),
            ),
          ],
        ),
      ),
      body: AbsorbPointer(
        absorbing: _saving,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 32),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('插图模式', style: theme.textTheme.titleMedium),
              _choices('mode', RoomArtSettings.modes),
              if (widget.smallForm)
                Text('当前是小豆丁形态。本房间不生成插图，设置在成年本体房间生效。',
                    style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.primary)),
              Text(
                switch (_cfg['mode']) {
                  'auto' => '自动分析新回复并直接生图，每条回复最多两张。分镜和生图均可能产生费用。',
                  'manual' => '自动分析新回复，点选画面后才生图。分镜也会使用模型额度。',
                  _ => '不再分析新回复，已生成的图片仍可查看。',
                },
                style: theme.textTheme.bodySmall,
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.tune),
                title: const Text('生图服务'),
                subtitle: const Text('沿用 App 的连接和模型。关闭生图后也会停止自动分析。'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
                  builder: (_) => const IllustrationSettingsPage(),
                )),
              ),
              const Divider(height: 24),
              Text('小鲸鱼人设', style: theme.textTheme.titleMedium),
              _choices('style', RoomArtSettings.styles),
              Text('两套画风均使用成年本体插画。只修改沉浸房间预设，点击标签图标可查看中文。',
                  style: theme.textTheme.bodySmall),
              for (final entry in RoomArtSettings.promptFields.entries)
                _prompt('$id${entry.key}', entry.value),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  onPressed: () => _restore(
                    RoomArtSettings.promptFields.keys.map((f) => '$id$f'),
                  ),
                  icon: const Icon(Icons.restore, size: 17),
                  label: Text('恢复${RoomArtSettings.styles[id]}默认值'),
                ),
              ),
              _prompt('playerLook', '我的外观（可选）'),
              const SizedBox(height: 12),
              ExpansionTile(
                title: const Text('采样与尺寸'),
                tilePadding: EdgeInsets.zero,
                maintainState: true,
                children: [
                  for (final pair in [('width', 'height'), ('steps', 'scale')])
                    Row(children: [
                      Expanded(child: _parameter(pair.$1)),
                      const SizedBox(width: 12),
                      Expanded(child: _parameter(pair.$2)),
                    ]),
                  _parameter('sampler'),
                  _parameter('noise'),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('添加质量标签'),
                    value: _cfg['quality'],
                    onChanged: (v) => setState(() => _cfg['quality'] = v),
                  ),
                  TextButton(
                    onPressed: () => _restore(_advanced.keys),
                    child: const Text('恢复默认采样与尺寸'),
                  ),
                ],
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('来源与许可'),
                subtitle: const Text('参考智绘姬 st-chatu8 · 从前跟你一样及贡献者'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => showLicensePage(context: context),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TagEditor extends StatefulWidget {
  const _TagEditor({
    required this.title,
    required this.value,
    required this.translate,
  });

  final String title;
  final String value;
  final RoomArtTranslate translate;

  @override
  State<_TagEditor> createState() => _TagEditorState();
}

class _TagEditorState extends State<_TagEditor> {
  static List<String> _split(String text) => text
      .split(RegExp(r'[,，\n]'))
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toList();

  final _input = TextEditingController();
  final _focus = FocusNode();
  late final List<String> _tags = _split(widget.value);
  List<String>? _translated;
  int? _edit;
  bool _loading = false;
  String? _error;

  @override
  void dispose() {
    _input.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _commit() {
    final values = _split(_input.text);
    if (values.isEmpty && _edit == null) return;
    setState(() {
      final i = _edit;
      if (i == null) {
        _tags.addAll(values);
      } else {
        _tags.replaceRange(i, i + 1, values);
      }
      _input.clear();
      _translated = null;
      _edit = null;
      _error = null;
    });
  }

  Future<void> _toggle() async {
    if (_translated != null) {
      setState(() => _translated = null);
      return;
    }
    _commit();
    if (_tags.isEmpty) return;
    setState(() { _loading = true; _error = null; });
    try {
      final display = _split(await widget.translate(_tags.join(', '), 'zh'));
      if (display.length != _tags.length) throw const FormatException();
      if (mounted) setState(() => _translated = display);
    } catch (_) {
      if (mounted) setState(() => _error = '翻译未完成，已保留原文。');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(widget.title),
      actions: [
        TextButton(
          onPressed: () {
            _commit();
            Navigator.of(context).pop(_tags.join(', '));
          },
          child: const Text('完成'),
        ),
      ],
    ),
    body: SafeArea(
      child: AbsorbPointer(
        absorbing: _loading,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: _input,
                focusNode: _focus,
                onSubmitted: (_) => _commit(),
                decoration: InputDecoration(
                  labelText: _edit == null ? '添加标签，多个用逗号分隔' : '编辑原标签',
                  suffixIcon: IconButton(
                    tooltip: _edit == null ? '添加' : '更新',
                    icon: Icon(_edit == null ? Icons.add : Icons.check),
                    onPressed: _commit,
                  ),
                ),
              ),
              Wrap(
                spacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text('${_tags.length} 个标签'),
                  TextButton(
                    onPressed: _toggle,
                    child: Text(_translated == null ? '显示中文' : '显示原文'),
                  ),
                  TextButton(
                    onPressed: () async {
                      final yes = await showDialog<bool>(
                        context: context,
                        builder: (ctx) => AlertDialog(
                          title: const Text('清空这组标签？'),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(ctx, false),
                              child: const Text('取消'),
                            ),
                            TextButton(
                              onPressed: () => Navigator.pop(ctx, true),
                              child: const Text('清空'),
                            ),
                          ],
                        ),
                      );
                      if (mounted && yes == true) {
                        setState(() {
                          _tags.clear();
                          _translated = null;
                          _edit = null;
                          _input.clear();
                        });
                      }
                    },
                    child: const Text('清空'),
                  ),
                ],
              ),
              if (_loading) const LinearProgressIndicator(),
              if (_error != null) Text(_error!),
              Expanded(
                child: SingleChildScrollView(
                  child: Wrap(
                    spacing: 6,
                    children: [
                      for (var i = 0; i < _tags.length; i++)
                        InputChip(
                          label: Text(
                            (_translated ?? _tags)[i],
                            overflow: TextOverflow.ellipsis,
                          ),
                          selected: _edit == i,
                          onPressed: () {
                            setState(() => _edit = i);
                            _input.text = _tags[i];
                            _focus.requestFocus();
                          },
                          onDeleted: () => setState(() {
                            _tags.removeAt(i);
                            _translated?.removeAt(i);
                            if (_edit == i) {
                              _edit = null;
                              _input.clear();
                            } else if (_edit != null && _edit! > i) {
                              _edit = _edit! - 1;
                            }
                          }),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

/// Preserves the existing text widget when there is nothing to insert.
/// Translate the surrounding prose separately: scene numbers belong to the
/// original Chinese message, not to translated sentences.
class RoomArtBody extends StatelessWidget {
  const RoomArtBody({
    super.key,
    required this.art,
    required this.messageId,
    required this.source,
    required this.display,
    required this.interactive,
    this.style = const TextStyle(height: 1.62),
  });

  final RoomArtService art;
  final String messageId;
  final String source;
  final String display;
  final bool interactive;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final batches = art.batchesFor(messageId);
    final slots = <int, Widget>{};
    if (batches.isNotEmpty) {
      final enabled = interactive && art.settings['mode'] != 'off';
      for (final batch in batches) {
        final scenes = batch['scenes'];
        if (scenes is List) {
          for (final scene in scenes.whereType<ArtMap>()) {
            final after = scene['after'];
            if (after is! int || (!enabled && scene['saved'] != true)) continue;
            slots[after] = _SceneCard(
              key: ValueKey('$messageId/$after'),
              art: art, messageId: messageId, scene: scene,
              enabled: enabled,
            );
          }
        } else if (enabled && batch['start'] is int && batch['end'] is int) {
          final start = batch['start'] as int;
          final busy = art.busy(messageId, start, plan: true);
          final error = batch['error'];
          slots[batch['end']] = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (!busy && error != null) Text('$error'),
              TextButton.icon(
                onPressed: busy ? null : () => art.retry(messageId, start),
                icon: const Icon(Icons.auto_awesome_outlined, size: 16),
                label: Text(busy ? '正在选画面…' : '重新分析插图'),
              ),
            ],
          );
        }
      }
    }
    if (slots.isEmpty) return NovelTintText(text: display, style: style);
    final paragraphs = art.paragraphs(source);
    final displayParagraphs = art.paragraphs(display);
    final lines = displayParagraphs.length == paragraphs.length
        ? displayParagraphs : paragraphs;
    // Split only where a picture is inserted so uninterrupted prose remains
    // selectable as one block, with the original dialogue rendering.
    final children = <Widget>[];
    var start = 0;
    for (var n = 1; n <= lines.length; n++) {
      if (n != lines.length && !slots.containsKey(n)) continue;
      children.add(NovelTintText(
        text: lines.sublist(start, n).join('\n\n'), style: style,
      ));
      if (slots[n] case final slot?) children.add(slot);
      start = n;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: children,
    );
  }
}

List<ArtMap> _people(ArtMap scene) => scene['chars'] is List
    ? (scene['chars'] as List).whereType<ArtMap>().toList() : [];

String _tags(Object? value) => value is List ? value.join(', ') : '';

String _sceneInfo(ArtMap scene) {
  final people = _people(scene);
  final actual = scene['lastRequest'];
  final params = actual?['parameters'];
  final positive = params?['v4_prompt']?['caption'];
  final negative = params?['v4_negative_prompt']?['caption'];
  String? caption(dynamic group, int i) {
    final entries = group?['char_captions'];
    if (entries is! List || entries.length <= i) return null;
    return entries[i]?['char_caption']?.toString();
  }
  final globalNegative = negative?['base_caption'] ?? params?['negative_prompt'];
  final parts = [
    if (scene['note'] != null) '${scene['note']}',
    if (scene['exposureLevel'] != null) '尺度档位  ${scene['exposureLevel']}',
    actual == null ? '画面总景' : '发出的主提示词',
    '${actual?['input'] ?? scene['scene'] ?? ''}',
    if (globalNegative != null && globalNegative != '') ...[
      '', '全局负面词', '$globalNegative',
    ],
  ];
  for (var i = 0; i < people.length; i++) {
    final c = people[i];
    final role = caption(positive, i) ?? [
      c['action'], c['look'], _tags(c['outfit']),
    ].where((v) => v != null && v != '').join(', ');
    final uc = caption(negative, i) ?? c['uc'];
    parts.addAll(['', '${c['name'] ?? c['id']}', role]);
    if (uc != null && uc != '') parts.addAll(['角色负面词', '$uc']);
  }
  return parts.join('\n');
}

class _SceneCard extends StatelessWidget {
  const _SceneCard({
    super.key,
    required this.art, required this.messageId, required this.scene,
    required this.enabled,
  });

  final RoomArtService art;
  final String messageId;
  final ArtMap scene;
  final bool enabled;

  Future<void> _edit(BuildContext context, int after) async {
    final choices = await showModalBottomSheet<List<ArtMap>>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _OutfitSheet(scene: scene),
    );
    if (choices == null || !context.mounted) return;
    await art.draw(messageId, after, outfits: choices);
  }

  // Reserve the correct space before the asynchronous file read so new
  // illustrations do not push the last line off screen after auto-scroll.
  double _aspectRatio() {
    final params = scene['lastRequest']?['parameters'];
    final width = params?['width'];
    final height = params?['height'];
    if (width is num && height is num && width > 0 && height > 0) {
      return (width / height).clamp(0.5, 2.0).toDouble();
    }
    return 832 / 1216;
  }

  @override
  Widget build(BuildContext context) {
    final after = scene['after'] as int;
    final busy = art.busy(messageId, after);
    final saved = scene['saved'] == true;
    final error = scene['error'];
    final draft = scene['outfitDraft'];
    final theme = Theme.of(context);
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.symmetric(vertical: 10),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        color: theme.colorScheme.surfaceContainerHigh.withValues(alpha: .64),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (saved) AspectRatio(
            aspectRatio: _aspectRatio(),
            child: _RoomPhoto(
              key: ValueKey((messageId, after, scene['revision'])),
              load: () => art.image(messageId, after),
              note: scene['note']?.toString() ?? '房间插图',
            ),
          ) else if (scene['note'] != null)
            Text('${scene['note']}', style: theme.textTheme.bodySmall),
          if (enabled) ...[
            if (!busy && error != null)
              Text('$error', style: TextStyle(color: theme.colorScheme.error)),
            if (!busy && scene['unconfirmed'] == true)
              Text('上次绘图结果未确认，重新生图可能再次计费。', style: theme.textTheme.bodySmall),
            if (busy) const LinearProgressIndicator(),
            Wrap(
              spacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                FilledButton.tonalIcon(
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                  ),
                  onPressed: busy ? null : () => art.draw(
                    messageId, after,
                    outfits: draft is List ? draft.whereType<ArtMap>().toList() : null,
                  ),
                  icon: Icon(saved ? Icons.refresh : Icons.brush_outlined, size: 17),
                  label: Text(busy ? (saved ? '正在重画…' : '正在生图…')
                      : error != null ? '重试生图' : saved ? '重新生图' : '点击生图'),
                ),
                TextButton(
                  onPressed: busy ? null : () => _edit(context, after),
                  child: const Text('本幕穿着'),
                ),
                PopupMenuButton<String>(
                  tooltip: '分镜操作',
                  icon: const Icon(Icons.more_horiz),
                  onSelected: (value) {
                    if (value == 'reframe') {
                      art.draw(messageId, after, reframe: true);
                      return;
                    }
                    showModalBottomSheet<void>(
                      context: context,
                      useSafeArea: true,
                      isScrollControlled: true,
                      showDragHandle: true,
                      builder: (ctx) => SafeArea(
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.fromLTRB(18, 0, 18, 20),
                          child: SelectableText(
                            _sceneInfo(scene),
                            style: const TextStyle(height: 1.55),
                          ),
                        ),
                      ),
                    );
                  },
                  itemBuilder: (_) => [
                    const PopupMenuItem(value: 'info', child: Text('本幕分镜')),
                    PopupMenuItem(
                      value: 'reframe', enabled: !busy,
                      child: const Text('重新分析并生图'),
                    ),
                  ],
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _RoomPhoto extends StatefulWidget {
  const _RoomPhoto({
    super.key,
    required this.load,
    required this.note,
  });

  final Future<Uint8List?> Function() load;
  final String note;

  @override
  State<_RoomPhoto> createState() => _RoomPhotoState();
}

class _RoomPhotoState extends State<_RoomPhoto> {
  late final _bytes = widget.load();

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List?>(
    future: _bytes,
    builder: (context, value) {
      if (value.connectionState != ConnectionState.done) {
        return const Center(child: CircularProgressIndicator());
      }
      final bytes = value.data;
      if (bytes == null || bytes.isEmpty) return const Text('图片文件缺失');
      return ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: GestureDetector(
          onTap: () => showDialog<void>(
            context: context,
            builder: (ctx) => Dialog.fullscreen(
              backgroundColor: Colors.black,
              child: SafeArea(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    InteractiveViewer(
                      maxScale: 5,
                      child: Image.memory(bytes, fit: BoxFit.contain,
                          errorBuilder: (_, _, _) => const Center(child: Text('无法读取图片'))),
                    ),
                    Align(
                      alignment: Alignment.topRight,
                      child: IconButton(
                        icon: const Icon(Icons.close, color: Colors.white),
                        tooltip: '关闭大图',
                        onPressed: () => Navigator.pop(ctx),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          child: Image.memory(
            bytes, width: double.infinity, cacheWidth: 720, fit: BoxFit.contain,
            semanticLabel: widget.note,
            errorBuilder: (_, _, _) => const Text('无法读取图片'),
          ),
        ),
      );
    },
  );
}

class _OutfitSheet extends StatefulWidget {
  const _OutfitSheet({required this.scene});

  final ArtMap scene;

  @override
  State<_OutfitSheet> createState() => _OutfitSheetState();
}

class _OutfitSheetState extends State<_OutfitSheet> {
  late final _peopleHere = _people(widget.scene);
  final _fields = <TextEditingController>[];
  final _modes = <String>[];

  String _original(ArtMap c) => _tags(c['originalOutfit'] ?? c['outfit']);

  @override
  void initState() {
    super.initState();
    final draft = widget.scene['outfitDraft'];
    for (final (i, c) in _peopleHere.indexed) {
      final item = draft is List && i < draft.length && draft[i] is Map
          ? draft[i] as Map : null;
      final mode = item?['mode'] ?? c['outfitMode'] ??
          (c['outfitOverride'] == true ? 'custom' : 'original');
      _modes.add(mode.toString());
      _fields.add(TextEditingController(
        text: item?['text']?.toString() ??
            (mode == 'custom' ? _tags(c['outfit']) : _original(c)),
      ));
    }
  }

  @override
  void dispose() {
    for (final field in _fields) {
      field.dispose();
    }
    super.dispose();
  }

  void _change(String mode, [int? index]) {
    setState(() {
      for (var i = 0; i < _modes.length; i++) {
        if (index != null && i != index) continue;
        _modes[i] = mode;
        if (mode == 'original') _fields[i].text = _original(_peopleHere[i]);
      }
    });
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
    child: SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('本幕穿着', style: Theme.of(context).textTheme.titleLarge),
            const Text('只改这一幕，选择原本穿着可恢复分镜时的状态。'),
            if (_peopleHere.length > 1) Wrap(children: [
              TextButton(
                onPressed: () => _change('original'),
                child: const Text('全部还原'),
              ),
              TextButton(
                onPressed: () => _change('nude'),
                child: const Text('全员全裸'),
              ),
            ]),
            for (final (i, c) in _peopleHere.indexed) ...[
              const SizedBox(height: 14),
              Text('${c['name'] ?? c['id']}',
                  style: Theme.of(context).textTheme.titleMedium),
              Wrap(
                spacing: 6,
                children: [
                  for (final entry in const {
                    'original': '原本穿着', 'custom': '自定义', 'nude': '全裸',
                  }.entries)
                    ChoiceChip(
                      label: Text(entry.value),
                      selected: _modes[i] == entry.key,
                      onSelected: (_) => _change(entry.key, i),
                    ),
                ],
              ),
              if (_modes[i] != 'nude') TextField(
                controller: _fields[i],
                minLines: 2,
                maxLines: 5,
                onChanged: (_) {
                  if (_modes[i] != 'custom') _change('custom', i);
                },
                decoration: const InputDecoration(hintText: '本幕服装，支持中文或英文标签'),
              ),
            ],
            const SizedBox(height: 18),
            FilledButton(
              onPressed: _peopleHere.isEmpty ? null : () {
                Navigator.of(context).pop(<ArtMap>[
                  for (final (i, mode) in _modes.indexed)
                    {'mode': mode, 'text': _fields[i].text.trim()},
                ]);
              },
              child: Text(widget.scene['saved'] == true ? '用这套穿着重画' : '用这套穿着生图'),
            ),
          ],
        ),
      ),
    ),
  );
}
