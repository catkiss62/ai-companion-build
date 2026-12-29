import 'dart:async';

import 'package:flutter/material.dart';
import '../../core/database/app_database.dart';
import '../../core/memory/monthly_rest_days.dart';

class MonthlyRestDaysCard extends StatefulWidget {
  const MonthlyRestDaysCard(this.db, {super.key, this.now = DateTime.now});
  final AppDatabase db;
  final DateTime Function() now;
  @override
  State<MonthlyRestDaysCard> createState() => _MonthlyRestDaysCardState();
}

class _MonthEdit {
  _MonthEdit(this.saved) : draft = {...?saved.days};

  final MonthlyRestDays saved;
  final Set<int> draft;
  bool get changed => saved.days == null
      ? draft.isNotEmpty
      : draft.length != saved.days!.length || !draft.containsAll(saved.days!);
}

class _MonthlyRestDaysCardState extends State<MonthlyRestDaysCard>
    with WidgetsBindingObserver {
  late DateTime current;
  late DateTime month;
  DateTime get next => DateTime(current.year, current.month + 1);
  final edits = <DateTime, _MonthEdit>{};
  Timer? rollover;
  bool busy = false;
  bool? shareRoster;
  bool switchBusy = false;
  String? switchError;
  String? error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _syncMonth(first: true);
    _updateSwitch();
  }

  Future<void> _updateSwitch([bool? value]) async {
    if (switchBusy) return;
    setState(() => switchBusy = true);
    try {
      if (value != null) await MonthlyRestDays.setEnabled(widget.db, value);
      final actual = value ?? await MonthlyRestDays.enabled(widget.db);
      if (mounted) {
        setState(() {
          shareRoster = actual;
          switchError = null;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() => switchError = value == null ? '开关读取失败' : '开关保存失败，请重试');
      }
    } finally {
      if (mounted) setState(() => switchBusy = false);
    }
  }

  void _syncMonth({bool first = false}) {
    final now = widget.now().toLocal();
    final anchor = DateTime(now.year, now.month);
    rollover?.cancel();
    rollover = Timer(
      DateTime(now.year, now.month + 1).difference(now),
      _syncMonth,
    );
    if (!first && current == anchor) return;
    setState(() {
      current = anchor;
      month = current;
      // A next-month draft becomes this month's draft, never the new next one.
      edits.removeWhere((key, _) => key != current && key != next);
      error = null;
    });
    _loadWindow();
  }

  Future<void> _loadWindow() async {
    final anchor = current;
    final targets = [current, next];
    try {
      final db = widget.db;
      await MonthlyRestDays.retainWindow(db, widget.now);
      final records = await Future.wait(
        targets.map((target) => MonthlyRestDays.read(db, target)),
      );
      if (!mounted || current != anchor) return;
      setState(() {
        for (final record in records) {
          edits.putIfAbsent(record.month, () => _MonthEdit(record));
        }
        error = null;
      });
    } catch (_) {
      if (mounted && current == anchor) setState(() => error = '排班读取失败');
    }
  }

  void _select(DateTime target) {
    final anchor = current;
    _syncMonth();
    if (anchor != current || month == target || busy) return;
    setState(() {
      month = target;
      // A failed window read still needs its retry button on the other tab.
      if (edits.length == 2) error = null;
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _syncMonth();
  }

  @override
  void dispose() {
    rollover?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> _save({bool clear = false}) async {
    final target = month;
    _syncMonth();
    final edit = edits[target];
    if (month != target || busy || edit == null) return;
    final record = MonthlyRestDays(target, clear ? null : edit.draft);
    setState(() => busy = true);
    try {
      await record.save(widget.db, clock: widget.now);
      if (mounted && month == target) {
        setState(() {
          edits[target] = _MonthEdit(record);
          error = null;
        });
      }
    } catch (_) {
      if (mounted && month == target) setState(() => error = '保存失败，请重试');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final edit = edits[month];
    final record = edit?.saved;
    final label = month == current ? '本月' : '下月';
    final colors = Theme.of(context).colorScheme;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(
                '${label}休息日 · ${month.year}年${month.month}月',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              subtitle: Text(
                shareRoster == false ? '聊天不使用排班，已选日期保留。' : '让她在聊天时参考我的排班',
              ),
              value: shareRoster ?? false,
              onChanged: shareRoster == null || switchBusy
                  ? null
                  : _updateSwitch,
            ),
            if (switchError != null)
              Row(
                children: [
                  Expanded(
                    child: Text(
                      switchError!,
                      style: TextStyle(color: colors.error),
                    ),
                  ),
                  if (shareRoster == null)
                    TextButton(
                      onPressed: _updateSwitch,
                      child: const Text('重试'),
                    ),
                ],
              ),
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<DateTime>(
                showSelectedIcon: false,
                segments: [
                  ButtonSegment(value: current, label: const Text('这个月')),
                  ButtonSegment(value: next, label: const Text('下个月')),
                ],
                selected: {month},
                onSelectionChanged: busy ? null : (value) => _select(value.single),
              ),
            ),
            const SizedBox(height: 8),
            if (error != null)
              Text(error!, style: TextStyle(color: colors.error)),
            if (record == null && error != null)
              TextButton(onPressed: _loadWindow, child: const Text('重试'))
            else if (record == null || edit == null)
              const LinearProgressIndicator()
            else ...[
              Text(
                edit.changed
                    ? '${label}有未保存的修改'
                    : record.days == null
                    ? '排班未知。请选好${label}休息日后保存。'
                    : '排班已确认 · ${edit.draft.length} 天休息',
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  for (final d in '一二三四五六日'.split(''))
                    Expanded(child: Center(child: Text(d))),
                ],
              ),
              for (
                var week = 0;
                week * 7 < month.weekday - 1 + record.length;
                week++
              )
                Row(
                  children: [
                    for (var col = 0; col < 7; col++)
                      Expanded(
                        child: _day(
                          week * 7 + col + 2 - month.weekday,
                          edit,
                          colors,
                        ),
                      ),
                  ],
                ),
              Wrap(
                spacing: 8,
                children: [
                  FilledButton(
                    onPressed: busy || (record.days != null && !edit.changed)
                        ? null : () => _save(),
                    child: Text(edit.draft.isEmpty ? '确认${label}无休息日' : '保存${label}排班'),
                  ),
                  if (record.days != null)
                    TextButton(
                      onPressed: busy ? null : () => _save(clear: true),
                      child: const Text('恢复为排班未知'),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _day(int day, _MonthEdit edit, ColorScheme colors) {
    if (day < 1 || day > edit.saved.length) return const SizedBox.shrink();
    final selected = edit.draft.contains(day);
    return Semantics(
      selected: selected,
      button: true,
      label: '${month.month}月$day日',
      child: InkWell(
        onTap: busy
            ? null
            : () {
                _syncMonth();
                if (edits[month] != edit) return;
                setState(() {
                  if (!edit.draft.remove(day)) edit.draft.add(day);
                });
              },
        child: Container(
          alignment: Alignment.center,
          constraints: const BoxConstraints(minHeight: 44),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: selected ? colors.primaryContainer : null,
            border: selected ? Border.all(color: colors.primary.withAlpha(116)) : null,
          ),
          child: Text(
            '$day',
            style: TextStyle(
              color: selected ? colors.onPrimaryContainer : null,
            ),
          ),
        ),
      ),
    );
  }
}
