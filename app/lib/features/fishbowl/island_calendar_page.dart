import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/fishbowl/island_calendar.dart';

class IslandCalendarPage extends StatefulWidget {
  const IslandCalendarPage({super.key, required this.calendar, required this.current});
  final IslandCalendar calendar;
  final Future<bool> Function() current;
  @override
  State<IslandCalendarPage> createState() => _CalendarState();
}

class _CalendarState extends State<IslandCalendarPage> {
  String? raw, error;
  List<IslandEvent> items = [];
  bool busy = false;
  Timer? timer;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    if (busy) return;
    busy = true;
    try {
      if (!await widget.current()) throw StateError('binding');
      final data = await widget.calendar.read(DateTime.now());
      raw = data.raw;
      items = data.items;
      error = null;
    } catch (_) {
      raw = null;
      error = '活动读取失败，请检查当前鱼号后重试。';
    } finally {
      busy = false;
      if (mounted) {
        setState(() {});
        timer?.cancel();
        if (items.isNotEmpty && raw != null) {
          final now = DateTime.now();
          final next = items.expand((e) => [e.start, e.expires])
              .where((t) => t.isAfter(now)).fold(now.add(const Duration(hours: 1)),
                  (a,b) => a.isBefore(b) ? a : b);
          timer = Timer(next.difference(now) + const Duration(milliseconds: 100), _load);
        }
      }
    }
  }

  Future<void> _change([IslandEvent? old, bool remove = false]) async {
    if (busy || raw == null) return;
    final expected = raw!;
    final updated = [...items]..remove(old);
    if (remove) {
      final yes = await showDialog<bool>(context: context, builder: (ctx) =>
        AlertDialog(title: const Text('删除活动？'),
          content: const Text('下次决策不再提示。已安排的出行不会取消。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx,true), child: const Text('删除')),
          ]));
      if (yes != true) return;
    } else {
      final e = await Navigator.of(context).push<IslandEvent>(
          MaterialPageRoute(builder: (_) => _Editor(old)));
      if (e == null) return;
      updated.add(e);
    }
    if (!mounted || busy) return;
    setState(() => busy = true);
    try {
      final now = DateTime.now();
      updated.removeWhere((e) => !now.isBefore(e.expires));
      if (!await widget.current() || !await widget.calendar.save(expected, updated)) {
        throw StateError('changed');
      }
    } catch (_) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('未保存。请核对鱼号与最新活动后重试。')));
    } finally {
      busy = false;
      if (mounted) await _load();
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('岛上活动')),
    floatingActionButton: FloatingActionButton.extended(
      onPressed: busy || raw == null ? null : () => _change(),
      icon: const Icon(Icons.add), label: const Text('添加活动')),
    body: SafeArea(child: ListView(
      padding: const EdgeInsets.fromLTRB(16,12,16,106),
      children: [
        const Text('按北京时间，提前 24 小时加入岛上守则，结束后自动移除。由她决定是否参加，不会唤醒她或预约出行。'),
        const SizedBox(height: 16),
        if (error != null) TextButton(onPressed: _load, child: Text(error!))
        else if (raw == null) const LinearProgressIndicator()
        else if (items.isEmpty) const Center(child: Text('暂时没有活动')),
        for (final e in items)
          Card(child: ListTile(
            onTap: busy ? null : () => _change(e),
            title: Text(e.name),
            subtitle: Text([
              '${e.active(DateTime.now()) ? "进行中" : "未开始"} · ${e.place}',
              e.interval, if (e.note.isNotEmpty) e.note,
            ].join('\n')),
            trailing: PopupMenuButton<String>(
              enabled: !busy,
              onSelected: (v) => _change(e,v == 'delete'),
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'edit',child: Text('编辑')),
                PopupMenuItem(value: 'delete',child: Text('删除')),
              ],
            ),
          )),
      ],
    )),
  );
}

class _Editor extends StatefulWidget {
  const _Editor(this.event);
  final IslandEvent? event;
  @override
  State<_Editor> createState() => _EditorState();
}

class _EditorState extends State<_Editor> {
  late final name = TextEditingController(text: widget.event?.name);
  late final place = TextEditingController(text: widget.event?.place);
  late final note = TextEditingController(text: widget.event?.note);
  late DateTime start = widget.event?.start ??
      DateTime.fromMillisecondsSinceEpoch((DateTime.now().millisecondsSinceEpoch ~/ 60000)*60000, isUtc:true);
  late DateTime end = widget.event?.end ?? start.add(const Duration(hours: 1));
  String? error;

  @override
  void dispose() {
    name.dispose();
    place.dispose();
    note.dispose();
    super.dispose();
  }

  Future<void> _pick(bool first) async {
    final local = (first ? start : end).toUtc().add(IslandEvent.zone);
    final day = await showDatePicker(context: context, initialDate: local,
      firstDate: DateTime(2000), lastDate: DateTime(2100,12,31),
      helpText: first ? '开始日期 · 北京时间' : '结束日期 · 北京时间');
    if (!mounted || day == null) return;
    final time = await showTimePicker(context: context,
      helpText: first ? '开始时间 · 北京时间' : '结束时间 · 北京时间',
      initialTime: TimeOfDay(hour: local.hour, minute: local.minute),
      builder: (ctx,child) => MediaQuery(
        data: MediaQuery.of(ctx).copyWith(alwaysUse24HourFormat: true),child: child!));
    if (!mounted || time == null) return;
    final value = DateTime.utc(day.year,day.month,day.day,time.hour,time.minute)
        .subtract(IslandEvent.zone);
    setState(() {
      if (first) {
        start = value;
        if (!end.isAfter(start)) end = start.add(const Duration(hours:1));
      } else {
        end = value;
      }
      error = null;
    });
  }

  void _save() {
    final e = IslandEvent(name.text.trim(),place.text.trim(),note.text.trim(),start,end);
    if (!e.valid || !DateTime.now().isBefore(e.expires)) {
      setState(() => error = !end.isAfter(start) ? '结束时间应晚于开始时间。'
          : !DateTime.now().isBefore(e.expires) ? '活动已经过期。' : '请填写活动名称和地点，并检查字数。');
      return;
    }
    Navigator.pop(context,e);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(widget.event == null ? '添加活动' : '编辑活动')),
    body: SafeArea(child: ListView(padding: const EdgeInsets.all(16),children: [
      TextField(controller: name,maxLength: 40,decoration: const InputDecoration(labelText:'活动名称')),
      TextField(controller: place,maxLength: 60,decoration: const InputDecoration(labelText:'地点')),
      for (final first in [true,false])
        ListTile(contentPadding: EdgeInsets.zero,
          title: Text(first ? '开始 · 北京时间' : '结束 · 北京时间'),
          subtitle: Text(IslandEvent.display(first ? start : end)),
          trailing: const Icon(Icons.calendar_today_outlined),
          onTap: () => _pick(first)),
      TextField(controller: note,maxLength: 180,minLines: 2,maxLines: 5,
          decoration: const InputDecoration(labelText:'补充说明（选填）')),
      if (error != null) Text(error!,style: TextStyle(color: Theme.of(context).colorScheme.error)),
      FilledButton(onPressed: _save,child: const Text('保存')),
    ])),
  );
}
