import '../../core/database/cedar_media_schema.dart';
import '../cedar/game_notebook.dart';
import '../../core/storage/media_blob_storage.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../core/database/app_database.dart';
import '../../core/mcp/cedar_toy_activity.dart';
import '../../core/mcp/cedar_toy_client.dart';
import '../../core/mcp/cedar_task_presentation.dart';
import '../../core/platform/android_bridge.dart';
import '../../core/storage/message_attachment_storage.dart';

/// Optional presentation shell for Cedar Toy activity state. The MCP runner
/// and durable session do not depend on this widget, so the experiment can be
/// removed without changing game behavior or saved progress.
class CedarToyActivityWindow extends StatefulWidget {
  const CedarToyActivityWindow({super.key, required this.onClose});

  final VoidCallback onClose;

  @override
  State<CedarToyActivityWindow> createState() =>
      _CedarToyActivityWindowState();
}

class _CedarToyActivityWindowState extends State<CedarToyActivityWindow> {
  final store = CedarToyActivityStore(AppDatabase.instance);
  Timer? _refreshTimer;
  CedarToyActivityState? _state;
  CedarGameSession? _session;
  CedarTaskPresentation? _task;
  String _viewingGameId = '';
  bool _loading = true;
  CedarViewingPace _pace = CedarViewingPace.leisure;
  bool _minimized = false;
  Offset _offset = const Offset(16, 72);
  double _width = 350;
  double _height = 430;

  @override
  void initState() {
    super.initState();
    unawaited(_beginViewing());
    _refreshTimer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => unawaited(_refresh()),
    );
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    unawaited(store.endViewing());
    super.dispose();
  }

  Future<void> _beginViewing() async {
    await AppDatabase.instance
        .setSetting('cedar_room_last_final_provider_notice', '');
    await store.beginViewing();
    await _refresh();
  }

  Future<void> _refresh() async {
    await store.touchViewer();
    final state = await store.loadState();
    final pace = await store.currentViewingPace();
    final recentSessions = state.sessions.values.toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    final selected = state.sessions[_viewingGameId] ??
        state.activeSession ??
        (recentSessions.isEmpty ? null : recentSessions.first);
    final task = selected == null ? null :
        await CedarTaskPresentation.load(AppDatabase.instance, selected);
    if (!mounted) return;
    setState(() {
      _state = state;
      _session = selected;
      _task = task;
      _viewingGameId = selected?.gameId ?? '';
      _loading = false;
      _pace = pace;
    });
  }

  Future<void> _selectPace(CedarViewingPace pace) async {
    await store.setViewingPace(pace);
    await AndroidBridge.instance.wakeBackgroundBrain(
      reason: 'cedar_viewing_pace_${pace.key}',
    );
    await _refresh();
  }

  void _close() {
    unawaited(store.endViewing());
    widget.onClose();
  }

  Future<void> _changePlayMode(CedarGameSession session, [String? selection]) async {
    final ok = await store.selectPlayMode(session, preference: selection);
    if (ok) {
      await AndroidBridge.instance.wakeBackgroundBrain(reason: 'cedar_play_mode');
    } else if (mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('当前动作或回合已变化，请查看最新进度')));
    }
    await _refresh();
  }

  Future<void> _togglePaused(CedarGameSession session) async {
    if (session.phase == CedarActivityPhase.paused) {
      await store.resume();
    } else {
      await store.pause();
    }
    await _refresh();
  }

  Future<void> _resumeViewed(CedarGameSession session) async {
    await store.resumeGame(session.gameId);
    await AndroidBridge.instance.wakeBackgroundBrain(
      reason: 'cedar_session_resumed',
    );
    await _refresh();
  }

  Future<void> _showEventDetails(CedarGameSession session, CedarGameEvent event) => showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('活动记录详情'),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '${session.displayName} · ${_formatEventTime(event.createdAt)}',
                    style: Theme.of(dialogContext).textTheme.bodySmall,
                  ),
                  if (event.action.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Text(
                      '动作',
                      style: Theme.of(dialogContext).textTheme.labelLarge,
                    ),
                    const SizedBox(height: 3),
                    SelectableText(event.action),
                  ],
                  const SizedBox(height: 12),
                  Text(
                    '完整内容',
                    style: Theme.of(dialogContext).textTheme.labelLarge,
                  ),
                  const SizedBox(height: 3),
                  SelectableText(event.summary),
                  if (event.imageReference.isNotEmpty ||
                      event.imageData.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    _activityImage(event),
                  ],
                  if (event.viewerUrl.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    OutlinedButton.icon(
                      onPressed: () => AndroidBridge.instance
                          .openExternalHttpsUrl(event.viewerUrl),
                      icon: const Icon(Icons.open_in_browser_rounded),
                      label: const Text('打开这条记录的查看页'),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('关闭'),
            ),
          ],
        ),
      );

  String _formatEventTime(DateTime value) {
    final local = value.toLocal();
    String two(int number) => number.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
  }

  void _move(DragUpdateDetails details, Size area) {
    final height = _minimized ? 58.0 : _height;
    setState(() {
      _offset = Offset(
        (_offset.dx + details.delta.dx)
            .clamp(0.0, (area.width - _width).clamp(0.0, area.width))
            .toDouble(),
        (_offset.dy + details.delta.dy)
            .clamp(0.0, (area.height - height).clamp(0.0, area.height))
            .toDouble(),
      );
    });
  }

  void _resize(DragUpdateDetails details, Size area) {
    setState(() {
      _width = (_width + details.delta.dx)
          .clamp(270.0, (area.width - _offset.dx).clamp(270.0, 520.0))
          .toDouble();
      _height = (_height + details.delta.dy)
          .clamp(260.0, (area.height - _offset.dy).clamp(260.0, 680.0))
          .toDouble();
    });
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, constraints) {
          final area = constraints.biggest;
          _width = _width
              .clamp(270.0, area.width.clamp(270.0, 520.0))
              .toDouble();
          _height = _height
              .clamp(260.0, area.height.clamp(260.0, 680.0))
              .toDouble();
          final visibleHeight = _minimized ? 58.0 : _height;
          final safeOffset = Offset(
            _offset.dx
                .clamp(0.0, (area.width - _width).clamp(0.0, area.width))
                .toDouble(),
            _offset.dy
                .clamp(0.0, (area.height - visibleHeight).clamp(0.0, area.height))
                .toDouble(),
          );
          _offset = safeOffset;
          return Stack(
            children: [
              Positioned(
                left: safeOffset.dx,
                top: safeOffset.dy,
                width: _width,
                height: visibleHeight,
                child: Material(
                  elevation: 14,
                  shadowColor: const Color(0xb00c0918),
                  clipBehavior: Clip.antiAlias,
                  color: Theme.of(context).colorScheme.surface,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(22),
                    side: BorderSide(
                      color: Theme.of(context).colorScheme.primary.withValues(alpha: .22),
                    ),
                  ),
                  child: Column(
                    children: [
                      GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onPanUpdate: (details) => _move(details, area),
                        child: Container(
                          height: 58,
                          decoration: BoxDecoration(
                            gradient: LinearGradient(colors: [
                              Theme.of(context).colorScheme.primary.withValues(alpha: .16),
                              Theme.of(context).colorScheme.primary.withValues(alpha: .03),
                            ]),
                          ),
                          child: Row(
                            children: [
                              const SizedBox(width: 14),
                              Icon(Icons.sports_esports_rounded,
                                  color: Theme.of(context).colorScheme.primary),
                              const SizedBox(width: 9),
                              Expanded(
                                child: Text(
                                  _session == null
                                      ? 'Cedar Toy 游戏厅'
                                      : _session!.displayName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context)
                                      .textTheme
                                      .titleMedium
                                      ?.copyWith(fontWeight: FontWeight.w700),
                                ),
                              ),
                              IconButton(
                                tooltip: _minimized ? '展开' : '最小化',
                                onPressed: () =>
                                    setState(() => _minimized = !_minimized),
                                icon: Icon(_minimized
                                    ? Icons.open_in_full_rounded
                                    : Icons.minimize_rounded),
                              ),
                              IconButton(
                                tooltip: '关闭活动窗',
                                onPressed: _close,
                                icon: const Icon(Icons.close_rounded),
                              ),
                            ],
                          ),
                        ),
                      ),
                      if (!_minimized) ...[
                        const Divider(height: 1),
                        Expanded(child: _body(context)),
                        Align(
                          alignment: Alignment.bottomRight,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onPanUpdate: (details) => _resize(details, area),
                            child: const SizedBox(
                              width: 42,
                              height: 32,
                              child: Icon(Icons.drag_handle_rounded, size: 21),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      );

  Widget _body(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    final session = _session;
    final state = _state;
    if (session == null) {
      return ListView(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 16),
        children: const [
          GameNotebook(),
          Padding(
            padding: EdgeInsets.all(12),
            child: Text('还没有正在进行的游戏。\n在聊天里说“去游戏厅看看”就可以开始。', textAlign: TextAlign.center),
          ),
        ],
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 0),
      children: [
        if (state != null && state.sessions.isNotEmpty) ...[
          Card(
            margin: EdgeInsets.zero,
            child: ExpansionTile(
              leading: const Icon(Icons.view_list_rounded),
              title: Text('游戏活动（${state.sessions.length}）'),
              subtitle: Text(
                state.activeSession == null
                    ? '当前已暂离；可从旧存档恢复'
                    : state.activeGameId == session.gameId ? '正在玩：${session.displayName}'
                    : '正在玩：${state.activeSession!.displayName} · 正在查看：${session.displayName}',
                maxLines: state.activeGameId == session.gameId ? 1 : 2,
                overflow: TextOverflow.ellipsis,
              ),
              children: [
                for (final item in (state.sessions.values.toList()
                  ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt))))
                  Container(
                    margin: const EdgeInsets.fromLTRB(8, 0, 8, 7),
                    decoration: BoxDecoration(
                      color: item.gameId == session.gameId
                          ? Theme.of(context).colorScheme.secondaryContainer
                          : null,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: item.gameId == state.activeGameId
                            ? Theme.of(context).colorScheme.primary.withValues(alpha: .75)
                            : Theme.of(context).colorScheme.outlineVariant.withValues(alpha: .5),
                      ),
                    ),
                    child: ListTile(
                      dense: true,
                      selected: item.gameId == session.gameId,
                      leading: Icon(item.gameId == state.activeGameId
                          ? Icons.play_circle_fill_rounded
                          : Icons.save_outlined),
                      title: Text(
                        item.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(item.phase.label),
                      trailing: item.gameId == state.activeGameId
                          ? const Icon(Icons.check_rounded, semanticLabel: '当前活动')
                          : item.gameId == session.gameId
                              ? const Text('查看中')
                              : null,
                      onTap: () => setState(() {
                        _viewingGameId = item.gameId;
                        _session = item;
                        _task = null;
                        unawaited(_refresh());
                      }),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 8),
        ],
        GameNotebook(viewingGame: session.gameId),
        if (state?.execution != null) ...[
          Card(
            child: ListTile(
              leading: const SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(strokeWidth: 2.4),
              ),
              title: Text('正在执行 ${state!.execution!.action}'),
              subtitle: Text(state.execution!.gameId),
            ),
          ),
        ],
        if (state?.queuedSwitches.isNotEmpty == true) ...[
          Card(
            child: ListTile(
              leading: const Icon(Icons.queue_play_next_rounded),
              title: Text('接下来切换到 ${state!.queuedSwitches.first.targetGameId}'),
              subtitle: const Text('当前原子动作完成后读取目标游戏指南'),
            ),
          ),
        ],
        if (_task != null && !_task!.historical) Card(
          child: ListTile(
            leading: const Icon(Icons.timer_outlined),
            title: Text(_task!.label),
            subtitle: Text(_task!.detail),
          ),
        ),
        if (_task == null || _task!.historical)
          const Text('当前没有已登记的时长任务'),
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('游玩方式'),
          trailing: DropdownButton<String>(
            value: session.puzzle.preference,
            items: [
              for (final item in {'auto':session.puzzle.preference == 'auto' ? '自动（${session.mode.label}）' : '自动判断','solo':'她自己玩','co_play':'一起玩','puzzle':'解谜模式'}.entries)
                DropdownMenuItem(value:item.key, child:Text(item.value)),
            ],
            onChanged: state?.execution != null ? null : (value) { if (value != null) _changePlayMode(session, value); },
          ),
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('当前进度'),
          subtitle: Text(!session.guideComplete ? '等待重新取得完整游戏指南' : session.phase == CedarActivityPhase.waitingUser && session.puzzle.questionId.isNotEmpty
              ? '等待你的提示' : session.waitingReason.isNotEmpty ? session.waitingReason :
              session.mode == CedarParticipationMode.puzzle && session.phase == CedarActivityPhase.active ? '正在解谜' : session.phase.label),
          trailing: state?.activeGameId == session.gameId && session.canRecheckTurn
              ? TextButton(onPressed: state?.execution != null ? null : () => _changePlayMode(session),child: const Text('让她继续')) : null,
        ),
        const SizedBox(height: 10),
        Text('分享间隔', style: Theme.of(context).textTheme.labelLarge),
        const SizedBox(height: 6),
        Row(
          children: [
            for (final pace in const [CedarViewingPace.spectate,
                CedarViewingPace.leisure, CedarViewingPace.fast])
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 3),
                  child: ChoiceChip(
                    showCheckmark: false,
                    selected: pace == _pace,
                    label: SizedBox(width: double.infinity,
                        child: Text(pace.label, textAlign: TextAlign.center)),
                    onSelected: (_) => _selectPace(pace),
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 5),
        Text(
          '${session.mode == CedarParticipationMode.puzzle ? '同一调查目标可连续取证；' : '单人自主游戏每轮至少 2 分钟；'}有值得分享的进展才回复，'
          '两次过程分享最少间隔 ${_pace.shareRounds} 轮，可合并这段时间的重要发现。',
          style: Theme.of(context).textTheme.bodySmall,
        ),

        if (session.companionCanObserve) ...[
          const SizedBox(height: 8),
          const Text('已挂等房间事件；你在网页落子或发言后，她会自动接收。'),
        ],
        if (session.pendingRoomMessage.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text('待回复房间消息：${session.pendingRoomMessage}'),
        ],
        if (session.lastOutcome.isNotEmpty) ...[
          const SizedBox(height: 12),
          Text('最近进展', style: Theme.of(context).textTheme.labelLarge?.copyWith(
            color: Theme.of(context).colorScheme.primary, fontWeight: FontWeight.w600,
          )),
          Text('${session.displayName} · ${session.progressAt == null ? '时间未记录' : _formatEventTime(session.progressAt!)}',
            style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: 5),
          Align(
            alignment: Alignment.center,
            child: FractionallySizedBox(
              widthFactor: 0.84,
              child: Card(
                key: const ValueKey('cedar_recent_progress_narrow_card'),
                margin: EdgeInsets.zero,
                child: Padding(
                  padding: const EdgeInsets.all(13),
                  child: SelectableText(
                    session.lastOutcome,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      height: 1.55, color: Theme.of(context).colorScheme.onSurface),
                    maxLines: 12,
                  ),
                ),
              ),
            ),
          ),
        ],
        if (session.events.isNotEmpty &&
            (session.events.last.imageReference.isNotEmpty ||
                session.events.last.imageData.isNotEmpty)) ...[
          const SizedBox(height: 10),
          _activityImage(session.events.last),
        ],
        if (session.viewerUrl.isNotEmpty) ...[
          const SizedBox(height: 10),
          OutlinedButton.icon(
            onPressed: () => AndroidBridge.instance
                .openExternalHttpsUrl(session.viewerUrl),
            icon: const Icon(Icons.open_in_browser_rounded),
            label: const Text('打开游戏返回的查看页'),
          ),
        ],
        const SizedBox(height: 10),
        OutlinedButton.icon(
          onPressed: () => AndroidBridge.instance
              .openExternalHttpsUrl(CedarToyClient.baseUrl),
          icon: const Icon(Icons.sports_esports_rounded),
          label: const Text('打开 Cedar 官方游戏厅'),
        ),
        if (state?.activeGameId == session.gameId &&
            session.phase.continuable &&
            session.phase != CedarActivityPhase.awaitingInvitation) ...[
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: () => _togglePaused(session),
            icon: Icon(session.phase == CedarActivityPhase.paused
                ? Icons.play_arrow_rounded
                : Icons.pause_rounded),
            label: Text(session.phase == CedarActivityPhase.paused
                ? '继续游戏活动'
                : '暂停自主游戏'),
          ),
        ],
        if (state?.activeGameId != session.gameId && session.continuable) ...[
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: () => _resumeViewed(session),
            icon: const Icon(Icons.restore_rounded),
            label: const Text('恢复这个游戏存档'),
          ),
        ],
        if (_task?.historical == true) ExpansionTile(
          key:const ValueKey('cedar_previous_timed_task'),
          title:Text(_task!.label),children:[Padding(
            padding:const EdgeInsets.all(12),child:Text(_task!.detail))],
        ),
        if (session.events.isNotEmpty) ...[
          const SizedBox(height: 10),
          Text('活动记录', style: Theme.of(context).textTheme.labelLarge),
          for (final event in session.events.reversed.take(8))
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: Icon(
                event.contentKinds.contains('image')
                    ? Icons.image_rounded
                    : Icons.bolt_rounded,
                size: 19,
              ),
              title: Text(
                event.summary,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text('${session.displayName} · ${_formatEventTime(event.createdAt)}${event.action.isEmpty ? '' : '\n${event.action}'}'),
              trailing: const Icon(Icons.chevron_right_rounded, size: 19),
              onTap: () => _showEventDetails(session, event),
            ),
        ],
        if (state?.notices.isNotEmpty == true) ...[
          const SizedBox(height: 10),
          Text('跨游戏提醒', style: Theme.of(context).textTheme.labelLarge),
          for (final notice in state!.notices.reversed.take(5))
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.notifications_active_outlined, size: 19),
              title: Text('${notice.sourceGameId} → ${notice.targetGameId}'),
              subtitle: Text('建议动作：${notice.suggestedAction}'),
            ),
        ],
      ],
    );
  }

  Future<List<File>> _activityImageFiles(CedarGameEvent event) async {
    final refs=<String>{};final session=_session;
    if(session!=null) {
      final rows=await (await store.db.database).query(CedarMediaSchema.table,
        where:'game_id=? AND session_id=? AND event_id=?',whereArgs:[session.gameId,session.id,event.id],orderBy:'ordinal',limit:4);
      for(final row in rows) {
        final blob=await store.db.mediaBlobById(row['blob_id'] as String);
        if(blob!=null)refs.add(MediaBlobStorage.toReferencePath(blob.originalPath));
      }
    }
    if(refs.isEmpty && event.imageReference.isNotEmpty)refs.add(event.imageReference);
    final files=<File>[];
    for(final ref in refs) {final file=await MessageAttachmentStorage().fileFor(ref);if(await file.exists())files.add(file);}
    return files;
  }

  Widget _activityImage(CedarGameEvent event) {
    if (event.imageReference.isNotEmpty) {
      return FutureBuilder<List<File>>(
        future:_activityImageFiles(event),builder:(context,snapshot) {
          final files=snapshot.data??const <File>[];
          return Column(children:[for(final file in files)Padding(padding:const EdgeInsets.only(bottom:6),
            child:ClipRRect(borderRadius:BorderRadius.circular(12),child:Image.file(file,fit:BoxFit.contain,
              errorBuilder:(_,_,_)=>const SizedBox.shrink())))]);
        },
      );
    }
    try {
      return ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Image.memory(
          base64Decode(event.imageData),
          fit: BoxFit.contain,
          errorBuilder: (_, _, _) => const SizedBox.shrink(),
        ),
      );
    } catch (_) {
      return const SizedBox.shrink();
    }
  }
}
