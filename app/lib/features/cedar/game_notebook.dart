import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/database/app_database.dart';
import '../../core/mcp/cedar_game_arrangements.dart';
import '../../core/mcp/cedar_receipt_book.dart';
import '../../core/storage/secure_config.dart';

/// The settings sheet and the floating activity window read the same saved
/// notes. A viewer heartbeat is deliberately not a reason to query the store.
class GameNotebook extends StatefulWidget {
  const GameNotebook({
    super.key,
    this.viewingGame = '',
    this.inSheet = false,
    this.store,
  });

  final String viewingGame;
  final bool inSheet;
  final CedarGameArrangementStore? store;

  static Future<void> show(BuildContext context) => showModalBottomSheet<void>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (context) => const SafeArea(
      top: false,
      child: FractionallySizedBox(
        heightFactor: .82,
        child: GameNotebook(inSheet: true),
      ),
    ),
  );

  @override
  State<GameNotebook> createState() => _GameNotebookState();
}

class _GameNotebookState extends State<GameNotebook> {
  late final _store =
      widget.store ?? CedarGameArrangementStore(AppDatabase.instance,
          receiptAccountReader: () async => CedarReceiptNote.account(
              await SecureConfig.instance.readCedarToyToken() ?? ''));
  List<CedarGameNote>? _notes;
  int _isolated = 0;
  int _readId = 0;
  bool _failed = false;
  bool _deleting = false;
  bool _archive = false;
  String? _notice;

  @override
  void initState() {
    super.initState();
    unawaited(_read());
  }

  @override
  void didUpdateWidget(GameNotebook oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.viewingGame != widget.viewingGame) {
      _archive = false;
      _notice = null;
      unawaited(_read());
    }
  }

  Future<void> _read() async {
    final id = ++_readId;
    try {
      final snapshot = await _store.notebookSnapshot(includeArchived: true);
      if (!mounted || id != _readId) return;
      setState(() {
        _notes = snapshot.notes;
        _isolated = snapshot.isolatedCount;
        _failed = false;
        if (snapshot.notes.every((n) => n.factState == 'ongoing')) {
          _archive = false;
        }
      });
    } catch (_) {
      if (!mounted || id != _readId) return;
      setState(() {
        _notes = null;
        _isolated = 0;
        _failed = true;
      });
    }
  }

  Future<void> _remove(CedarGameNote note) async {
    if (_deleting) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('删除这条笔记？'),
        scrollable: true,
        content: Text(note.metadata['kind'] == 'receipt'
            ? '将清除这个存档的局内记录。游戏进度会保留，以后收到新结果时可再次记录。'
            : '${note.content}\n\n删除后，她将不再参考这条笔记。游戏进度会保留。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(
              '删除',
              style: TextStyle(color: Theme.of(dialog).colorScheme.error),
            ),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true || _deleting) return;
    setState(() {
      _deleting = true;
      _notice = null;
    });
    try {
      final deleted = await _store.deleteSnapshot(note);
      if (!deleted) _notice = '笔记已变化或暂时无法删除，已重新读取。';
    } catch (_) {
      _notice = '未能确认删除结果，请查看最新记录。';
    } finally {
      if (mounted) {
        await _read();
        if (mounted) setState(() => _deleting = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final count = _notes?.where((n) => n.factState == 'ongoing').length;
    final title = count == null ? '游戏记事本' : '游戏记事本（$count）';
    if (widget.inSheet) {
      return Column(
        children: [
          ListTile(
            leading: const Icon(Icons.menu_book_outlined),
            title: Text(title, style: Theme.of(context).textTheme.titleMedium),
            trailing: IconButton(
              tooltip: '关闭',
              icon: const Icon(Icons.close),
              onPressed: () => Navigator.pop(context),
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(18, 0, 18, 16),
              children: _body(context),
            ),
          ),
        ],
      );
    }
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ExpansionTile(
        leading: const Icon(Icons.menu_book_outlined),
        title: Text(title),
        shape: const Border(),
        collapsedShape: const Border(),
        expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
        childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
        onExpansionChanged: (expanded) {
          if (expanded) {
            _notice = null;
            unawaited(_read());
          }
        },
        children: _body(context),
      ),
    );
  }

  List<Widget> _body(BuildContext context) {
    final theme = Theme.of(context);
    if (_failed) {
      return [
        TextButton.icon(
          onPressed: _read,
          icon: const Icon(Icons.refresh, size: 18),
          label: const Text('暂时读不到笔记，点此重试'),
        ),
      ];
    }
    final notes = _notes;
    if (notes == null) return [const LinearProgressIndicator()];
    final groups = <String, List<CedarGameNote>>{};
    var archivedCount = 0;
    for (final note in notes) {
      final past = note.factState != 'ongoing';
      if (past) archivedCount++;
      if (past != _archive) continue;
      final scope = note.metadata['scope'];
      final game = note.isGlobal
          ? ''
          : (scope is Map ? scope['game']?.toString() : null) ?? '?';
      (groups[game] ??= []).add(note);
    }
    final keys = groups.keys.toList();
    int priority(String id) => id.isEmpty
        ? 0
        : id == widget.viewingGame
        ? 1
        : 2;
    int time(CedarGameNote n) =>
        (n.metadata['formed_at'] as num?)?.toInt() ?? 0;
    for (final list in groups.values) {
      list.sort((a, b) => time(b).compareTo(time(a)));
    }
    keys.sort((a, b) {
      final p = priority(a).compareTo(priority(b));
      return p != 0
          ? p
          : time(groups[b]!.first).compareTo(time(groups[a]!.first));
    });
    return [
      if (_notice != null) Text(_notice!, style: theme.textTheme.bodySmall),
      if (keys.isEmpty && _isolated == 0)
        Text(
          archivedCount > 0 ? '当前没有生效中的笔记。' : '还没有笔记。聊天里说好的游戏安排和偏好会记在这里。',
          style: theme.textTheme.bodySmall,
        ),
      for (final key in keys)
        _group(
          context,
          key,
          groups[key]!,
          priority(key) < 2 || keys.length == 1,
        ),
      if (_isolated > 0)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Text(
            '有 $_isolated 条旧笔记暂未采用，来源或游戏归属还需核实。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      if (archivedCount > 0)
        TextButton.icon(
          icon: Icon(
            _archive ? Icons.arrow_back : Icons.inventory_2_outlined,
            size: 17,
          ),
          onPressed: () => setState(() => _archive = !_archive),
          label: Text(_archive ? '返回当前笔记' : '查看已归档（$archivedCount）'),
        ),
    ];
  }

  Widget _group(
    BuildContext context,
    String game,
    List<CedarGameNote> list,
    bool open,
  ) {
    final meta = list.first.metadata['scope'];
    final name = meta is Map ? meta['title']?.toString().trim() : null;
    final label = game.isEmpty
        ? '游戏厅通用'
        : name == null || name.isEmpty
        ? game
        : name;
    return ExpansionTile(
      key: ValueKey((_archive, game, widget.viewingGame)),
      title: Text(
        '$label（${list.length}）',
        style: Theme.of(context).textTheme.labelLarge,
      ),
      initiallyExpanded: open,
      tilePadding: const EdgeInsets.symmetric(horizontal: 4),
      shape: const Border(),
      collapsedShape: const Border(),
      dense: true,
      children: [
        for (final note in list)
          _NoteRow(
            key: ValueKey(note.id),
            note: note,
            onDelete: _deleting ? null : () => _remove(note),
          ),
      ],
    );
  }
}

class _NoteRow extends StatelessWidget {
  const _NoteRow({super.key, required this.note, required this.onDelete});
  final CedarGameNote note;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final (label, color) = switch ((note.factState, note.metadata['kind'])) {
      ('completed', _) => ('已完成', colors.onSurfaceVariant),
      ('cancelled', _) => ('已取消', colors.onSurfaceVariant),
      ('ongoing', 'receipt') => ('局内记录', colors.primary),
      ('ongoing', 'experience') => (
        '经验',
        dark ? Colors.lightBlue.shade200 : Colors.blue.shade800,
      ),
      ('ongoing', 'impression') => (
        '印象',
        dark ? Colors.teal.shade200 : Colors.teal.shade800,
      ),
      ('ongoing', _) when note.persistent => (
        '长期偏好',
        dark ? Colors.deepPurple.shade200 : Colors.deepPurple.shade700,
      ),
      ('ongoing', _) => (
        '待办',
        dark ? Colors.orange.shade200 : Colors.orange.shade900,
      ),
      _ => ('已归档', colors.onSurfaceVariant),
    };
    final scope = note.metadata['scope'];
    final slot = scope is Map ? scope['slot']?.toString() ?? '' : '';
    return Padding(
      padding: const EdgeInsets.only(bottom: 8, left: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: 4),
                Wrap(
                  spacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: color.withValues(alpha: .1),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 3,
                        ),
                        child: Text(
                          label,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: color,
                          ),
                        ),
                      ),
                    ),
                    if (!note.isGlobal && int.tryParse(slot) != null)
                      Text(
                        '存档 $slot',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(note.content, style: theme.textTheme.bodyMedium),
              ],
            ),
          ),
          IconButton(
            tooltip: '删除笔记',
            onPressed: onDelete,
            icon: Icon(
              Icons.delete_outline,
              size: 19,
              color: colors.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}
