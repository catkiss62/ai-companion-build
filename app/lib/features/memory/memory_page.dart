import 'dart:async';
import 'recall_settings_page.dart';

import 'package:flutter/material.dart';

import '../../core/database/app_database.dart';
import '../../core/memory/memory_browse_repository.dart';
import '../../core/memory/memory_revision.dart';
import '../../core/models/memory_item.dart';
import '../../core/platform/memory_galaxy.dart';
import '../../core/relationship/relationship_age.dart';
import 'remembered_user_facts_page.dart';

class MemoryPage extends StatefulWidget {
  const MemoryPage({super.key, this.database});

  final AppDatabase? database;

  @override
  State<MemoryPage> createState() => _MemoryPageState();
}

class _MemoryPageState extends State<MemoryPage> {
  late final db = widget.database ?? AppDatabase.instance;
  late final browser = MemoryBrowseRepository(db);
  List<MemoryItem> items = const [];
  bool loading = true;
  bool loadingMore = false;
  bool loadFailed = false;
  bool loadMoreFailed = false;
  MemoryBrowseCursor? nextCursor;
  RelationshipAge? relationshipAge;
  String kind = 'all';
  String status = 'active';
  final searchController = TextEditingController();
  Timer? searchDelay;
  int loadGeneration = 0;
  bool openingGalaxy = false;

  static const kinds = <String, String>{
    'all': '全部',
    'user_profile': '用户资料',
    'shared_experience': '共同经历',
    'ai_self': 'AI Self',
    'preference': '偏好/边界',
  };

  static String semanticLabel(MemoryItem item) {
    if (!item.sourceValid) return '来源已撤销，不参与记忆检索';
    if (item.pinned && item.evidenceCount == 0) return '原依据已撤销，锁定保留';
    if (item.status == 'superseded') return switch (item.supersessionReason) {
      'correction' => '已纠正的旧说法',
      'change' => '后来改变的历史版本',
      'confirmation' => '已被澄清的旧推断',
      _ => '历史版本（原因未知）',
    };
    return switch (item.semanticType) {
      'inference' => '不确定推断',
      'shared_experience' => '共同经历',
      _ => '当前事实',
    };
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    searchDelay?.cancel();
    searchController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (!mounted) return;
    searchDelay?.cancel();
    final generation = ++loadGeneration;
    setState(() {
      loading = true;
      loadingMore = false;
      loadFailed = false;
      loadMoreFailed = false;
      nextCursor = null;
    });
    try {
      final page = await browser.page(
        kind: kind,
        status: status,
        query: searchController.text,
      );
      final loadedAge = await db.relationshipAge();
      if (!mounted || generation != loadGeneration) return;
      setState(() {
        items = page.items;
        nextCursor = page.nextCursor;
        relationshipAge = loadedAge;
        loading = false;
      });
    } catch (_) {
      if (!mounted || generation != loadGeneration) return;
      setState(() {
        loading = false;
        loadFailed = true;
      });
    }
  }

  Future<void> _loadMore() async {
    final cursor = nextCursor;
    if (loading || loadingMore || cursor == null) return;
    final generation = loadGeneration;
    setState(() {
      loadingMore = true;
      loadMoreFailed = false;
    });
    try {
      final page = await browser.page(
        kind: kind,
        status: status,
        query: searchController.text,
        after: cursor,
      );
      if (!mounted || generation != loadGeneration) return;
      setState(() {
        // A background edit may move an already-visible row past the cursor.
        final existingIds = items.map((item) => item.id).toSet();
        items = [...items, ...page.items.where((item) => existingIds.add(item.id))];
        nextCursor = page.nextCursor;
        loadingMore = false;
      });
    } catch (_) {
      if (!mounted || generation != loadGeneration) return;
      setState(() {
        loadingMore = false;
        loadMoreFailed = true;
      });
    }
  }

  String _date(DateTime value) {
    final local = value.toLocal();
    return '${local.year.toString().padLeft(4, '0')}-'
        '${local.month.toString().padLeft(2, '0')}-'
        '${local.day.toString().padLeft(2, '0')}';
  }

  Future<void> _edit(MemoryItem item) async {
    final evidence = await db.memoryEvidenceFor(item.id, limit: 8, withStatus: true);
    final related = await MemoryBrowseRepository(db).sameTopic(item);
    if (!mounted) return;
    final content = TextEditingController(text: item.content);
    final tags = TextEditingController(text: item.tags.join('、'));
    var importance = item.importance;
    var confidence = item.confidence;
    var pinned = item.pinned;
    final unsupported = !item.sourceValid || item.evidenceCount == 0;
    var confirmAsNew = false;
    final subject = TextEditingController(text: item.subjectKey);
    final saved = await showDialog<bool>(
          context: context,
          builder: (context) => StatefulBuilder(
            builder: (context, setLocal) => AlertDialog(
              title: Text(kinds[item.kind] ?? item.kind),
              content: SizedBox(
                width: 520,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      TextField(
                        controller: content,
                        minLines: 3,
                        maxLines: 8,
                        decoration: const InputDecoration(
                          labelText: '记忆内容',
                        ),
                      ),
                      const SizedBox(height: 12),
                      if (unsupported && item.status == 'active')
                        CheckboxListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('确认为新记忆'),
                          subtitle: const Text('仅用上面的文字建立独立依据。旧记录归档，原标签、事实键和来源不转入。'),
                          value: confirmAsNew,
                          onChanged: (v) => setLocal(() {
                            confirmAsNew = v ?? false;
                            if (!confirmAsNew && !item.sourceValid) pinned = false;
                          }),
                        ),
                      if (!confirmAsNew) ...[
                        TextField(
                          controller: tags,
                          decoration: const InputDecoration(
                            labelText: '标签（顿号/逗号分隔）',
                          ),
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: subject,
                          decoration: const InputDecoration(
                            labelText: '事实键（可空）',
                            helperText: '同一事实改变时用于替换旧版本，例如 user.sleep_schedule',
                          ),
                        ),
                      ],
                      const SizedBox(height: 10),
                      Text(
                        '语义：${semanticLabel(item)} · 版本 v${item.factVersion} · 证据 ${item.evidenceCount} 次',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                      ExpansionTile(
                        tilePadding: EdgeInsets.zero,
                        title: const Text('发生时的形态与来源'),
                        children: [Text(item.source.startsWith('manual_confirm:')
                            ? '用户于${_date(item.createdAt)}手动确认，未继承原聊天的时间和形态。'
                            : MemorySourceContext.format(item.sourceContextJson))],
                      ),
                      if (evidence.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        ExpansionTile(
                          tilePadding: EdgeInsets.zero,
                          title: const Text('最近证据'),
                          subtitle: const Text('同一来源只计一次，撤销后保留记录。'),
                          children: evidence.map((row) {
                            final text = row['evidence_text'] as String? ?? '';
                            final state = row['evidence_state'];
                            final label = switch (state) {
                              'withdrawn' => '已撤销',
                              'manual' => '手动编辑 · 有效',
                              'confirmed' => '手动确认 · 有效',
                              'history' => '手动编辑 · 仅历史',
                              'previous' => '编辑前记录 · 不计票',
                              'revision' => '版本变更 · 不计票',
                              'repeat' => '同一来源 · 不重复计票',
                              'valid' => '有效依据',
                              _ => '状态未知',
                            };
                            return ListTile(
                              dense: true,
                              contentPadding: const EdgeInsets.only(left: 8, right: 4),
                              title: Text(text),
                              subtitle: Text(state == 'manual' || state == 'history' || state == 'confirmed'
                                  ? label : '$label · 来源：${row['source']}\n'
                                      '${MemorySourceContext.format(row['source_context_json'] as String? ?? '')}'),
                            );
                          }).toList(),
                        ),
                      ],
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('锁定这条记忆'),
                        subtitle: Text(unsupported && !confirmAsNew
                            ? item.pinned && item.sourceValid
                                ? '解锁后只保留历史，停止召回。'
                                : '仅修改历史不会恢复召回。'
                            : '锁定后自动记忆整理不能用同一事实键覆盖它。'),
                        value: pinned,
                        onChanged: unsupported && !confirmAsNew && !item.sourceValid
                            ? null : (v) => setLocal(() => pinned = v ?? false),
                      ),
                      const SizedBox(height: 6),
                      Text('重要度 ${importance.toStringAsFixed(2)}'),
                      Slider(
                        value: importance,
                        onChanged: (v) => setLocal(() => importance = v),
                      ),
                      Text('可信度 ${confidence.toStringAsFixed(2)}'),
                      Slider(
                        value: confidence,
                        onChanged: (v) => setLocal(() => confidence = v),
                      ),
                      if (related.isNotEmpty)
                        ExpansionTile(
                          tilePadding: EdgeInsets.zero,
                          title: const Text('同话题记忆'),
                          children: related
                              .map(
                                (relatedItem) => ListTile(
                                  dense: true,
                                  contentPadding: const EdgeInsets.only(
                                    left: 8,
                                    right: 4,
                                  ),
                                  title: Text(
                                    relatedItem.content,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: Text(_date(relatedItem.createdAt)),
                                  onTap: () => showDialog<void>(
                                    context: context,
                                    builder: (_) => _RelatedMemoryDialog(
                                      item: relatedItem,
                                      repository: MemoryBrowseRepository(db),
                                    ),
                                  ),
                                ),
                              )
                              .toList(),
                        ),
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(context, true),
                  child: Text(confirmAsNew ? '保存为新记忆'
                      : unsupported && !pinned ? '仅保存历史' : '保存'),
                ),
              ],
            ),
          ),
        ) ??
        false;
    if (!saved) {
      content.dispose();
      tags.dispose();
      subject.dispose();
      return;
    }
    final parsedTags = tags.text
        .split(RegExp(r'[、,，|]'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    try {
      await db.updateMemoryItem(
        id: item.id,
        content: content.text,
        importance: importance,
        confidence: confidence,
        tags: parsedTags,
        subjectKey: subject.text,
        pinned: pinned,
        confirmAsNew: confirmAsNew,
        expected: MemoryRevisionSnapshot.capture(item),
      );
      await _load();
    } on StateError catch (error) {
      if (mounted && error.message == 'memory_changed') {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('记忆已变化，请重新打开后确认。')),
        );
        await _load();
      } else if (mounted && error.message == 'manual_memory_duplicate') {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('已有相同内容的有效记忆，未重复添加。')),
        );
      } else if (mounted && error.message == 'current_fact_subject_conflict') {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('已有同一事实键的当前版本，请先归档当前版本再修改。')),
        );
      } else {
        rethrow;
      }
    } finally {
      content.dispose();
      tags.dispose();
      subject.dispose();
    }
  }

  Future<void> _toggleArchive(MemoryItem item) async {
    final next = item.status == 'active' ? 'archived' : 'active';
    try {
      await db.setMemoryStatus(item.id, next);
      await _load();
    } on StateError catch (error) {
      if (mounted && error.message == 'current_fact_subject_conflict') {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('已有同一事实键的当前版本，不能同时恢复两个当前事实。')),
        );
      } else {
        rethrow;
      }
    }
  }

  Future<void> _openGalaxy() async {
    if (openingGalaxy) return;
    setState(() => openingGalaxy = true);
    try {
      await MemoryGalaxyLauncher.open();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('记忆星谷暂时无法打开，请稍后再试。')));
      }
    } finally {
      if (mounted) setState(() => openingGalaxy = false);
    }
  }


  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('本地记忆库'),
        actions: [
          IconButton(tooltip:'原话检索设置',icon:const Icon(Icons.tune),
            onPressed:()=>Navigator.of(context).push(MaterialPageRoute<void>(
              builder:(_)=>const RecallSettingsPage()))),
          TextButton(
            onPressed: openingGalaxy ? null : _openGalaxy,
            child: const Text('记忆星谷'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => const RememberedUserFactsPage(),
              ),
            ),
            child: const Text('记住事项'),
          ),
        ],
      ),
      body: Column(
        children: [
          if (relationshipAge != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: Card(
                margin: EdgeInsets.zero,
                child: ListTile(
                  leading: Icon(Icons.calendar_month_outlined, color: Theme.of(context).colorScheme.primary),
                  title: Text('认识第 ${relationshipAge!.dayNumber} 天'),
                  subtitle: Text(
                    '从 ${_date(relationshipAge!.startedAt)} 开始记录'
                    ' · 已跨过 ${relationshipAge!.elapsedCalendarDays} 个自然日',
                  ),
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final typePicker = DropdownButtonFormField<String>(
                  isExpanded: true,
                  value: kind,
                  decoration: const InputDecoration(
                    labelText: '类型',
                    isDense: true,
                  ),
                  items: kinds.entries
                      .map((e) => DropdownMenuItem(value: e.key, child: Text(e.value)))
                      .toList(),
                  onChanged: (v) {
                    kind = v ?? 'all';
                    _load();
                  },
                );
                final statusPicker = SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(value: 'active', label: Text('有效')),
                    ButtonSegment(value: 'archived', label: Text('归档')),
                    ButtonSegment(value: 'superseded', label: Text('旧版本')),
                  ],
                  selected: {status},
                  onSelectionChanged: (v) {
                    status = v.first;
                    _load();
                  },
                );
                if (constraints.maxWidth < 470) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      typePicker,
                      const SizedBox(height: 8),
                      Align(alignment: Alignment.centerLeft, child: statusPicker),
                    ],
                  );
                }
                return Row(
                  children: [
                    Expanded(child: typePicker),
                    const SizedBox(width: 10),
                    statusPicker,
                  ],
                );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
            child: TextField(
              controller: searchController,
              decoration: InputDecoration(
                hintText: '搜索记忆内容、标签或事实键',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: searchController.text.isEmpty
                    ? null
                    : IconButton(
                        tooltip: '清空搜索',
                        onPressed: () {
                          searchController.clear();
                          _load();
                        },
                        icon: const Icon(Icons.close),
                      ),
                isDense: true,
              ),
              onChanged: (_) {
                searchDelay?.cancel();
                // Invalidate in-flight pages immediately, including the debounce
                // interval before the next query actually starts.
                ++loadGeneration;
                setState(() {
                  loading = true;
                  loadingMore = false;
                });
                searchDelay = Timer(const Duration(milliseconds: 220), _load);
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                'SQLite 是记忆真源。当前事实、历史版本、不确定推断和共同经历会分开保存；重复证据会强化同一条记忆。低价值记忆只会归档，不会删除原始聊天。',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          ),
          Expanded(
            child: loading
                ? const Center(child: CircularProgressIndicator())
                : loadFailed
                    ? Center(
                        child: TextButton(
                          onPressed: _load,
                          child: const Text('记忆读取失败，点击重试'),
                        ),
                      )
                : items.isEmpty
                    ? const Center(child: Text('当前没有对应记忆。'))
                    : RefreshIndicator(
                        onRefresh: _load,
                        child: ListView.separated(
                          padding: const EdgeInsets.fromLTRB(12, 4, 12, 20),
                          itemCount: items.length + 1,
                          separatorBuilder: (_, __) => const Divider(height: 1),
                          itemBuilder: (context, index) {
                            if (index == items.length) {
                              return Padding(
                                padding: const EdgeInsets.symmetric(vertical: 12),
                                child: Column(
                                  children: [
                                    Text(nextCursor == null
                                        ? '已显示全部 ${items.length} 条记忆'
                                        : '已加载 ${items.length} 条记忆'),
                                    if (nextCursor != null)
                                      TextButton(
                                        onPressed: loadingMore ? null : _loadMore,
                                        child: Text(loadingMore
                                            ? '正在加载…'
                                            : loadMoreFailed
                                                ? '加载失败，点击重试'
                                                : '加载更多'),
                                      ),
                                  ],
                                ),
                              );
                            }
                            final item = items[index];
                            return ListTile(
                              contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                              title: Text(item.content),
                              subtitle: Text(
                                '${kinds[item.kind] ?? item.kind} · ${semanticLabel(item)} · 证据 ${item.evidenceCount} 次'
                                '${item.factVersion > 1 ? ' · v${item.factVersion}' : ''}'
                                '${item.pinned ? ' · 已锁定' : ''}'
                                '\n重要 ${item.importance.toStringAsFixed(2)} · 可信 ${item.confidence.toStringAsFixed(2)} · 保留 ${item.retentionScore.toStringAsFixed(2)}'
                                '${item.subjectKey.isEmpty ? '' : '\n事实键：${item.subjectKey}'}'
                                '${item.tags.isEmpty ? '' : '\n${item.tags.join(' · ')}'}',
                              ),
                              onTap: () => _edit(item),
                              trailing: item.status == 'superseded'
                                  ? const Icon(Icons.history)
                                  : IconButton(
                                      tooltip: item.status == 'active' ? '归档' : '恢复',
                                      onPressed: () => _toggleArchive(item),
                                      icon: Icon(item.status == 'active'
                                          ? Icons.archive_outlined
                                          : Icons.unarchive_outlined),
                                    ),
                            );
                          },
                        ),
                      ),
          ),
        ],
      ),
    );
  }
}

/// Related memories share one read-only dialog. Choosing another item updates
/// this view instead of recursively opening more dialogs or an edit form.
class _RelatedMemoryDialog extends StatefulWidget {
  const _RelatedMemoryDialog({required this.item, required this.repository});

  final MemoryItem item;
  final MemoryBrowseRepository repository;

  @override
  State<_RelatedMemoryDialog> createState() => _RelatedMemoryDialogState();
}

class _RelatedMemoryDialogState extends State<_RelatedMemoryDialog> {
  late MemoryItem item;
  List<MemoryItem> related = const [];
  bool loading = true;
  bool loadFailed = false;
  int loadGeneration = 0;

  @override
  void initState() {
    super.initState();
    item = widget.item;
    _loadRelated(item);
  }

  Future<void> _loadRelated(MemoryItem next) async {
    final generation = ++loadGeneration;
    setState(() {
      item = next;
      related = const [];
      loading = true;
      loadFailed = false;
    });
    try {
      final loaded = await widget.repository.sameTopic(next);
      if (!mounted || generation != loadGeneration) return;
      setState(() {
        related = loaded;
        loading = false;
      });
    } catch (_) {
      if (!mounted || generation != loadGeneration) return;
      setState(() {
        loading = false;
        loadFailed = true;
      });
    }
  }

  String _date(DateTime value) {
    final local = value.toLocal();
    return '${local.year}-${local.month.toString().padLeft(2, '0')}-'
        '${local.day.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('查看记忆'),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SelectableText(item.content),
              const SizedBox(height: 12),
              Text(
                '${_MemoryPageState.kinds[item.kind] ?? item.kind} · '
                '${_MemoryPageState.semanticLabel(item)} · 版本 v${item.factVersion}'
                '\n记录于 ${_date(item.createdAt)} · 证据 ${item.evidenceCount} 次',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              if (item.tags.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  item.tags.join(' · '),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
              if (loading) ...[
                const SizedBox(height: 12),
                const LinearProgressIndicator(),
              ] else if (loadFailed) ...[
                const SizedBox(height: 12),
                const Text('同话题记忆暂时无法读取。'),
                TextButton(
                  onPressed: () => _loadRelated(item),
                  child: const Text('重试'),
                ),
              ] else if (related.isNotEmpty)
                ExpansionTile(
                  key: ValueKey(item.id),
                  tilePadding: EdgeInsets.zero,
                  title: const Text('同话题记忆'),
                  children: related
                      .map(
                        (next) => ListTile(
                          dense: true,
                          contentPadding: const EdgeInsets.only(
                            left: 8,
                            right: 4,
                          ),
                          title: Text(
                            next.content,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(_date(next.createdAt)),
                          onTap: () => _loadRelated(next),
                        ),
                      )
                      .toList(),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}
