import '../../widgets/immersive_room_app_bar.dart';
import '../../widgets/whale_chat_controls.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/services.dart';

import '../../core/ai/message_language_variant_service.dart';
import '../../core/fate_wheel/fate_wheel_catalog.dart';
import '../../core/ai/reasoning_translation_service.dart';
import '../../core/database/app_database.dart';
import '../../core/immersive/immersive_room_controller.dart';
import '../../core/immersive/immersive_room_repository.dart';
import '../../core/immersive/immersive_model_selection.dart';
import '../../core/immersive/immersive_archive_worker.dart';
import '../../core/immersive/immersive_scene_advance.dart';
import '../../core/models/chat_language_variant.dart';
import '../../core/models/chat_segment.dart';
import '../../core/models/immersive_room.dart';
import '../../core/models/personality_trial.dart';
import '../../core/personality/personality_catalog.dart';
import '../../core/platform/android_bridge.dart';
import '../../core/presentation/generation_presentation_policy.dart';
import '../../core/tts/tts_playback_queue.dart';
import '../../core/storage/secure_config.dart';
import '../../widgets/action_tint_text.dart';
import '../../widgets/active_trial_capsule.dart';
import '../../widgets/room_image_background.dart';
import '../../widgets/room_background_editor.dart';
import '../../widgets/immersive_lobby_controls.dart';
import '../../core/storage/room_background_storage.dart';
import '../../widgets/reasoning_panel.dart';
import '../../widgets/companion_bottom_navigation.dart';
import '../chat/chat_timestamp_formatter.dart';
import '../../core/immersive/room_art_service.dart';
import '../../core/immersive/room_art_license.dart';
import 'room_art_view.dart';

const immersiveRailPink = Color(0xFFF472B6);

class ImmersiveRoomLobbyPage extends StatefulWidget {
  const ImmersiveRoomLobbyPage({super.key, this.onSelectMainTab, this.repository, this.secureConfig});

  final ValueChanged<int>? onSelectMainTab;
  final ImmersiveRoomRepository? repository;
  final SecureConfig? secureConfig;

  @override
  State<ImmersiveRoomLobbyPage> createState() =>
      _ImmersiveRoomLobbyPageState();
}

class _ImmersiveRoomLobbyPageState extends State<ImmersiveRoomLobbyPage> {
  static const _fateWheelChannel = MethodChannel('ai_companion/fate_wheel_native');
  late final ImmersiveRoomRepository repository =
      widget.repository ?? ImmersiveRoomRepository(AppDatabase.instance);
  List<ImmersiveRoom> rooms = const [];
  bool loading = true;
  List<ImmersiveModelChoice> _modelChoices = const [];
  String _modelSource = ImmersiveModelSource.first.key;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final next = await repository.listRooms();
    final choices = await ImmersiveModelSelection.options(repository.db, secureConfig: widget.secureConfig);
    final source = await repository.db.getSetting(ImmersiveModelSelection.settingKey)
        ?? ImmersiveModelSource.first.key;
    if (!mounted) return;
    setState(() {
      rooms = next;
      _modelChoices = choices;
      _modelSource = source;
      loading = false;
    });
    unawaited(_retryArchive());
  }

  Future<void> _chooseModel() async {
    final choices = await ImmersiveModelSelection.options(repository.db, secureConfig: widget.secureConfig);
    final source = await repository.db.getSetting(ImmersiveModelSelection.settingKey)
        ?? ImmersiveModelSource.first.key;
    if (!mounted) return;
    // Refresh on opening, including when a disabled source is still selected.
    // Dismissing the sheet must never select a different channel.
    setState(() {
      _modelChoices = choices;
      _modelSource = source;
    });
    final selected = await showModalBottomSheet<String>(context: context,
      isScrollControlled: true, useSafeArea: true,
      builder: (context) => SafeArea(top: false, child: SingleChildScrollView(
        child: Padding(padding: const EdgeInsets.symmetric(vertical: 12), child: Column(
          mainAxisSize: MainAxisSize.min, children: [
            const ListTile(title: Text('沉浸房间模型'),
              subtitle: Text('下一条回复只用所选模型，失败时不切换。第二通道可单独使用，第三通道需在设置中配置并启用。')),
            if (!choices.any((c) => c.source.key == source))
              const ListTile(title: Text('原选择已失效，请重新选择。')),
            for (final choice in choices) _modelOption(context, choice, source),
          ])))));
    if (!mounted || selected == null || selected == source) return;
    await repository.db.setSetting(ImmersiveModelSelection.settingKey, selected);
    if (mounted) setState(() => _modelSource = selected);
  }

  Widget _modelOption(BuildContext context, ImmersiveModelChoice choice, String source) {
    final current = choice.source.key == source;
    final model = choice.model.trim();
    return ListTile(
      key: ValueKey('immersive-model-${choice.source.key}'),
      enabled: choice.available,
      selected: current && choice.available,
      title: Text(choice.source.label),
      subtitle: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (model.isNotEmpty) Text(model, maxLines: 2, overflow: TextOverflow.ellipsis),
          if (choice.available && choice.source == ImmersiveModelSource.work)
            const Text('这里使用第一通道，请确认它支持此作品模型 ID。'),
          if (!choice.available) Text(choice.unavailableReason),
        ],
      ),
      trailing: current
          ? choice.available
              ? const Icon(Icons.check, semanticLabel: '当前选中')
              : const Icon(Icons.warning_amber_rounded, semanticLabel: '当前选项不可用')
          : null,
      onTap: choice.available ? () => Navigator.pop(context, choice.source.key) : null,
    );
  }

  Widget _modelButton() {
    final selected = _modelChoices.where((c) => c.source.key == _modelSource).firstOrNull;
    final unavailable = !loading && selected?.available != true;
    final model = selected?.model.trim() ?? '';
    return TextButton(
      key: const ValueKey('immersive-model-picker'),
      style: TextButton.styleFrom(
        foregroundColor: unavailable ? Theme.of(context).colorScheme.error : null,
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      ),
      onPressed: loading ? null : _chooseModel,
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Flexible(child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (selected != null)
            Text(selected.source.label, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 11)),
          Text(unavailable ? '所选不可用' : model.isEmpty ? '选择模型' : model,
            maxLines: 1, overflow: TextOverflow.ellipsis),
        ])),
        const Icon(Icons.expand_more, size: 18),
      ]),
    );
  }

  Future<void> _editBackground() async {
    final storage = RoomBackgroundStorage(repository.db);
    final initial = await storage.load();
    if (!mounted) return;
    await showDialog<bool>(context: context, barrierDismissible: false,
      builder: (_) => RoomBackgroundEditor(storage: storage, initial: initial));
  }

  Future<void> _retryArchive() async {
    try {
      await ImmersiveArchiveWorker(repository.db).drainOne();
      final next = await repository.listRooms();
      if (mounted) setState(() => rooms = next);
    } catch (_) {
      // Original text and the pending archive remain available to the user.
    }
  }

  Future<void> _createRoom({String fateWheelEntry = ''}) async {
    final title = TextEditingController(text: '新的沉浸房间');
    final scene = TextEditingController();
    var inherit = false;
    try {
      final approved = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => StatefulBuilder(
          builder: (context, setDialogState) => AlertDialog(
            title: const Text('新建沉浸房间'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    controller: title,
                    maxLength: 40,
                    decoration: const InputDecoration(
                      labelText: '房间标题',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: scene,
                    minLines: 4,
                    maxLines: 8,
                    decoration: const InputDecoration(
                      labelText: '开场、世界观或当前场景（可选）',
                      hintText: '例如地点、时间、人物身份、最初姿势或玩法背景。',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 6),
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    value: inherit,
                    onChanged: (value) =>
                        setDialogState(() => inherit = value ?? false),
                    title: const Text('承接当前普通聊天入场'),
                    subtitle: const Text(
                      '只复制最近少量聊天作为开场背景；创建后两边继续独立。',
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: const Text('创建'),
              ),
            ],
          ),
        ),
      );
      if (approved != true || !mounted) return;
      final room = await repository.createRoom(
        title: title.text,
        openingScene: scene.text,
        inheritCurrentChat: inherit,
        fateWheelEntry: fateWheelEntry,
      );
      if (!mounted) return;
      await _openRoom(room);
    } finally {
      title.dispose();
      scene.dispose();
    }
  }

  Future<void> _openFateWheel() async {
    String? message;
    try {
      message = await _fateWheelChannel.invokeMethod<String>('open');
    } on PlatformException {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('命运之轮暂时无法打开。')),
        );
      }
      return;
    }
    if (message == null || !mounted) return;
    final dimensions = await FateWheelCatalog.load();
    if (!mounted) return;
    final result = FateWheelResult.fromBridgeMessage(message, dimensions);
    if (result == null) return;
    await _createRoom(fateWheelEntry: result.toEntryContext(dimensions));
  }

  Future<void> _openRoom(ImmersiveRoom room) async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ImmersiveRoomPage(
          roomId: room.id,
          onSelectMainTab: widget.onSelectMainTab,
        ),
      ),
    );
    if (mounted) await _load();
  }

  Future<void> _renameRoom(ImmersiveRoom room) async {
    final title = TextEditingController(text: room.title);
    try {
      final approved = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('修改房间名称'),
          content: TextField(
            controller: title,
            autofocus: true,
            maxLength: 40,
            decoration: const InputDecoration(
              labelText: '房间名称',
              border: OutlineInputBorder(),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('保存'),
            ),
          ],
        ),
      );
      if (approved != true) return;
      await repository.renameRoom(room.id, title.text);
      await _load();
    } finally {
      title.dispose();
    }
  }

  Future<void> _deleteRoom(ImmersiveRoom room) async {
    final approved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除这个房间？'),
        content: Text(_deleteRoomWarning(room)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (approved != true) return;
    await repository.deleteRoom(room.id);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('沉浸房间')),
      bottomNavigationBar: CompanionBottomNavigation(
        selectedIndex: 1,
        immersive: true,
        onDestinationSelected: (value) {
          if (value == 1) return;
          Navigator.of(context).popUntil((route) => route.isFirst);
          widget.onSelectMainTab?.call(value);
        },
      ),
      floatingActionButton: SizedBox(width: MediaQuery.sizeOf(context).width - 32,
        child: ImmersiveLobbyControls(model: _modelButton(),
          onBackground: loading ? null : _editBackground,
          onCreate: loading ? null : _createRoom)),
      body: loading
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: _load,
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: EdgeInsets.fromLTRB(14, 14, 14,
                  ImmersiveLobbyControls.compact(context, MediaQuery.sizeOf(context).width - 32) ? 160 : 96),
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(4, 0, 4, 12),
                    child: Text(
                      '同一个她会带着正式性格、关系与重要记忆进入房间。每个房间的现场、长篇原文和详细玩法独立保存。暂离后可继续，正式结束后默认新开故事。',
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(height: 1.65),
                    ),
                  ),
                  Card(
                    clipBehavior: Clip.antiAlias,
                    child: Ink(
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          colors: [Color(0xff432c4b), Color(0xff282235)],
                        ),
                      ),
                      child: ListTile(
                        contentPadding: const EdgeInsets.symmetric(horizontal: 15, vertical: 9),
                        horizontalTitleGap: 12,
                        leading: const CircleAvatar(
                          backgroundColor: Color(0x1fffc574),
                          foregroundColor: Color(0xffffd69c),
                          child: Icon(Icons.casino_rounded),
                        ),
                        title: const Text('命运之轮',
                            style: TextStyle(color: Color(0xffffe2b4), fontWeight: FontWeight.w600)),
                        subtitle: const Text('转动七轮幻想装置，确认结果后新开沉浸房间。',
                            style: TextStyle(color: Color(0xffd3c7dc), height: 1.5)),
                        trailing: const Icon(Icons.chevron_right_rounded, color: Color(0xffdbb8de)),
                        onTap: _openFateWheel,
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  if (rooms.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 48),
                      child: Center(child: Text('还没有房间。')),
                    )
                  else
                    ...rooms.map(
                      (room) => Card(
                        clipBehavior: Clip.antiAlias,
                        child: ListTile(
                          contentPadding: const EdgeInsets.fromLTRB(16, 6, 6, 6),
                          horizontalTitleGap: 12,
                          leading: Icon(
                            room.isEnded
                                ? Icons.inventory_2_outlined
                                : room.isPaused
                                    ? Icons.pause_circle_outline_rounded
                                    : Icons.auto_stories_rounded,
                            color: room.isEnded ? null : immersiveRailPink,
                          ),
                          title: Text(room.title),
                          subtitle: Text(
                            '${_statusLabel(room)} · ${_roomTime(room.updatedAt)}'
                            '${room.rollingSummary.trim().isEmpty ? '' : '\n${room.rollingSummary.trim()}'}',
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                          ),
                          isThreeLine: room.rollingSummary.trim().isNotEmpty,
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              PopupMenuButton<String>(
                                tooltip: '房间操作',
                                onSelected: (value) async {
                                  if (value == 'rename') {
                                    await _renameRoom(room);
                                  } else if (value == 'delete') {
                                    await _deleteRoom(room);
                                  }
                                },
                                itemBuilder: (_) => const [
                                  PopupMenuItem(
                                    value: 'rename',
                                    child: Text('修改名称'),
                                  ),
                                  PopupMenuItem(
                                    value: 'delete',
                                    child: Text('删除房间'),
                                  ),
                                ],
                              ),
                              const Icon(Icons.chevron_right_rounded),
                            ],
                          ),
                          onTap: () => _openRoom(room),
                        ),
                      ),
                    ),
                ],
              ),
            ),
    );
  }

  static String _statusLabel(ImmersiveRoom room) {
    if (room.isEnded) return room.archivePending ? '已结束 · 待整理' : '已结束 · 已归档';
    if (room.isPaused) return '暂离中';
    return '进行中';
  }

  static String _roomTime(DateTime time) =>
      '${time.month.toString().padLeft(2, '0')}-${time.day.toString().padLeft(2, '0')} '
      '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';

  static String _deleteRoomWarning(ImmersiveRoom room) => room.isEnded
      ? '“${room.title}”的完整原文、现场和归档都会永久删除。待整理的归档将取消，已经筛选进长期记忆的条目不会随房间删除。此操作无法撤销。'
      : '“${room.title}”的完整原文和现场都会永久删除。直接删除不会执行“整理并结束”，也不会新增长期记忆。此操作无法撤销。';
}

class ImmersiveRoomPage extends StatefulWidget {
  const ImmersiveRoomPage({super.key, required this.roomId,
      this.onSelectMainTab, this.controller});

  final String roomId;
  final ImmersiveRoomController? controller;
  final ValueChanged<int>? onSelectMainTab;

  @override
  State<ImmersiveRoomPage> createState() => _ImmersiveRoomPageState();
}

class _ImmersiveRoomPageState extends State<ImmersiveRoomPage> {
  late final ImmersiveRoomController controller =
      widget.controller ?? ImmersiveRoomController(roomId: widget.roomId);
  final input = TextEditingController();
  final inputFocus = FocusNode();
  final scroll = ScrollController();
  bool _visualStageEnabled = true;
  bool _visualSettingsLoaded = false;
  RoomBackgroundSnapshot? _background;
  ChatDialogueColorOption _dialogueColor = ChatDialogueColorOption.purple;
  double _panelOpacity = 0.75;
  double _panelFraction = 0.62;
  bool _followLatest = true;
  bool _advancing = false;
  bool _submitting = false;
  int _inputRevision = 0;

  bool get _canSend => controller.canSubmit && !_advancing && !_submitting;
  bool _programmaticScroll = false;
  bool _scrollFrameScheduled = false;
  bool _showForeignReplies = false;
  ChatLanguage _selectedLanguage = ChatLanguage.chinese;
  Timer? _trialTimer;
  PersonalityTrial? _personalityTrial;
  SpecialStyleTrial? _activeSpecialTrial;

  @override
  void initState() {
    super.initState();
    unawaited(AndroidBridge.instance.setImmersiveChatPageVisible(true));
    controller.addListener(_onChanged);
    unawaited(controller.initialize());
    unawaited(_loadVisualSettings());
    unawaited(_refreshTrials());
    _trialTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => unawaited(_refreshTrials()),
    );
  }

  @override
  void dispose() {
    unawaited(AndroidBridge.instance.setImmersiveChatPageVisible(false));
    controller.removeListener(_onChanged);
    _trialTimer?.cancel();
    controller.dispose();
    input.dispose();
    inputFocus.dispose();
    scroll.dispose();
    super.dispose();
  }

  Future<void> _refreshTrials() async {
    final profile = await controller.db.activePersonalityTrial();
    final special = await controller.db.activeSpecialStyleTrial();
    if (!mounted) return;
    setState(() {
      _personalityTrial = profile;
      _activeSpecialTrial = special;
    });
  }

  void _onChanged() {
    if (!mounted) return;
    setState(() {});
    _scheduleFollowLatest();
  }

  void _scheduleFollowLatest() {
    if (!_followLatest || _scrollFrameScheduled) return;
    _scrollFrameScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollFrameScheduled = false;
      if (!mounted || !_followLatest || !scroll.hasClients) return;
      _programmaticScroll = true;
      scroll.jumpTo(scroll.position.maxScrollExtent);
      _programmaticScroll = false;
    });
  }

  bool _onUserScroll(UserScrollNotification notification) {
    if (_programmaticScroll || !scroll.hasClients) return false;
    final distance = scroll.position.maxScrollExtent - scroll.offset;
    if (notification.direction == ScrollDirection.forward) {
      _followLatest = false;
    } else if (distance < 8) {
      _followLatest = true;
    }
    return false;
  }

  Future<void> _loadVisualSettings() async {
    final db = controller.db;
    final background = await RoomBackgroundStorage(db).load();
    final visualStageEnabled =
        (await db.getSetting('chat_visual_stage_enabled')) != '0';
    final showForeignReplies =
        (await db.getSetting('show_foreign_replies')) == '1';
    final selectedLanguage =
        ChatLanguage.tryParse(await db.getSetting('tts_language')) ??
            ChatLanguage.chinese;
    final panelOpacity = (double.tryParse(
              await db.getSetting('chat_panel_opacity') ?? '',
            ) ??
            0.75)
        .clamp(0.45, 0.95)
        .toDouble();
    final panelFraction = (double.tryParse(
              await db.getSetting('immersive_panel_fraction') ?? '',
            ) ??
            0.62)
        .clamp(0.42, 0.94)
        .toDouble();
    final dialogueColor = ChatDialogueColorOption.fromSetting(
      await db.getSetting(ChatDialogueColorOption.settingKey),
    );
    if (!mounted) return;
    setState(() {
      _background = background;
      _visualStageEnabled = visualStageEnabled;
      _showForeignReplies = showForeignReplies;
      _selectedLanguage = selectedLanguage;
      _panelOpacity = panelOpacity;
      _panelFraction = panelFraction;
      _dialogueColor = dialogueColor;
      _visualSettingsLoaded = true;
    });
    _scheduleFollowLatest();
  }


  Future<bool> _leave() async {
    if (controller.sending || controller.ending) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先停止或等待当前操作结束。')),
      );
      return false;
    }
    if (controller.room?.isEnded != true) await controller.pause();
    return true;
  }

  Future<void> _selectMainTab(int value) async {
    if (value == 1) return;
    if (!await _leave() || !mounted) return;
    Navigator.of(context).popUntil((route) => route.isFirst);
    widget.onSelectMainTab?.call(value);
  }

  Future<void> _advance() async {
    if (!_canSend) return;
    _followLatest = true;
    setState(() => _advancing = true);
    try {
      await controller.advanceScene();
    } finally {
      if (mounted) setState(() => _advancing = false);
    }
  }

  Future<void> _send() async {
    final text = input.text.trim();
    if (text.isEmpty || !_canSend) return;
    final revision = _inputRevision;
    final original = input.text;
    _followLatest = true;
    setState(() => _submitting = true);
    try {
      await controller.send(text, onAccepted: () {
        if (mounted && revision == _inputRevision && input.text == original) input.clear();
      });
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Future<void> _speakMessageSafely(ImmersiveMessage message) async {
    try {
      await controller.speakMessage(
        message,
        language: _selectedLanguage,
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('语音准备失败：$error')),
      );
    }
  }

  Future<void> _confirmRegenerateIncompleteReply() async {
    final draft = controller.incompleteReplyDraft;
    final approved = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('重新生成这条回复？'),
            content: const Text('当前截断文字会被丢弃并重新请求。它尚未进入房间上下文或摘要。'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: const Text('重新生成'),
              ),
            ],
          ),
        ) ??
        false;
    if (approved && mounted && identical(draft, controller.incompleteReplyDraft)) {
      await controller.regenerateIncompleteReply();
    }
  }

  Future<void> _confirmRegenerateLatestReply(ImmersiveMessage message) async {
    final approved = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('重新生成最新回复？'),
            content: const Text('使用原消息重新生成。新回复成功保存后才会替换当前回复。'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: const Text('重新生成'),
              ),
            ],
          ),
        ) ??
        false;
    if (approved) await controller.regenerateLatestReply(message);
  }

  Future<void> _confirmKeepOriginal(ImmersiveMessage draft) async {
    final approved = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        scrollable: true,
        title: const Text('保留原回复？'),
        content: const Text('丢弃本次截断稿，保留原回复和插图。不会再次请求模型。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('保留原回复')),
        ],
      ),
    );
    if (approved == true && mounted) await controller.keepOriginalReply(draft);
  }

  Future<void> _confirmAcceptIncompleteReply() async {
    final draft = controller.incompleteReplyDraft;
    final approved = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('回复已截断，仍确认保留？'),
            content: const Text('确认后，当前可见的这段文字会成为正式房间回复，并进入后续上下文与摘要。'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: const Text('保留这段回复'),
              ),
            ],
          ),
        ) ??
        false;
    if (approved && mounted && identical(draft, controller.incompleteReplyDraft)) {
      await controller.confirmIncompleteReply();
    }
  }

  Widget _languageSelector() => SpeechLanguageRail(
    children: [
      for (final language in ChatLanguage.values)
        _ImmersiveLanguageButton(
          language: language,
          selected: _selectedLanguage == language,
          onPressed: () async {
            await controller.stopSpeech();
            if (!mounted) return;
            setState(() => _selectedLanguage = language);
            await controller.db.setSetting('tts_language', language.key);
          },
        ),
    ],
  );

  Future<void> _renameRoom() async {
    final room = controller.room;
    if (room == null || controller.sending || controller.ending) return;
    final title = TextEditingController(text: room.title);
    try {
      final approved = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('修改房间名称'),
          content: TextField(
            controller: title,
            autofocus: true,
            maxLength: 40,
            decoration: const InputDecoration(
              labelText: '房间名称',
              border: OutlineInputBorder(),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('保存'),
            ),
          ],
        ),
      );
      if (approved == true) await controller.rename(title.text);
    } finally {
      title.dispose();
    }
  }

  Future<void> _deleteRoom() async {
    final room = controller.room;
    if (room == null || controller.sending || controller.ending) return;
    final approved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除这个房间？'),
        content: Text(room.isEnded
            ? '“${room.title}”的完整原文、现场和归档都会永久删除。待整理的归档将取消，已筛选进长期记忆的条目不会随房间删除。此操作无法撤销。'
            : '“${room.title}”的完整原文和现场都会永久删除。直接删除不会执行“整理并结束”，也不会新增长期记忆。此操作无法撤销。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (approved != true) return;
    if (await controller.deleteRoom() && mounted) Navigator.pop(context);
  }

  Future<void> _editRoom() async {
    final room = controller.room;
    if (room == null || room.isEnded) return;
    final title = TextEditingController(text: room.title);
    final entry = TextEditingController(text: room.entryContext);
    final rules = TextEditingController(text: room.novelRules);
    try {
      final saved = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => Dialog.fullscreen(
          child: Scaffold(
            appBar: AppBar(
              title: const Text('房间设定与小说规则'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialogContext, true),
                  child: const Text('保存'),
                ),
              ],
            ),
            body: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                TextField(
                  controller: title,
                  maxLength: 40,
                  decoration: const InputDecoration(
                    labelText: '房间标题',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: entry,
                  minLines: 5,
                  maxLines: 12,
                  decoration: const InputDecoration(
                    labelText: '入场背景',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: rules,
                  minLines: 16,
                  maxLines: null,
                  decoration: const InputDecoration(
                    labelText: '只对本房间生效的小说规则',
                    alignLabelWithHint: true,
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      if (saved == true) {
        await controller.updateDetails(
          title: title.text,
          entryContext: entry.text,
          novelRules: rules.text,
        );
      }
    } finally {
      title.dispose();
      entry.dispose();
      rules.dispose();
    }
  }

  Future<void> _endRoom() async {
    final approved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('结束这个房间？'),
        content: const Text(
          '立即结束并保留完整原文，结束后只能回看。归档摘要与重要共同经历会在网络可用后整理；整理失败也不会丢失原文。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('结束房间'),
          ),
        ],
      ),
    );
    if (approved != true) return;
    final ended = await controller.endRoom();
    if (ended && mounted) Navigator.pop(context);
  }

  Widget _fateWheelPanel(ImmersiveRoom room) => Container(
        width: double.infinity,
        color: const Color(0xA6392635),
        padding: const EdgeInsets.fromLTRB(12, 7, 12, 9),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('✦ 命运之轮 · 已确认的虚构设定',
                style: TextStyle(color: Color(0xFFE9BA70), fontSize: 12)),
            const SizedBox(height: 4),
            Text(
              FateWheelResult.preview(room.entryContext).join('   /   '),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Color(0xFFFFE2B4), fontSize: 12),
            ),
          ],
        ),
      );

  Widget _conversationPanel(ImmersiveRoom? room) => Column(
        children: [
          if (controller.temporaryHint case final hint?)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              child: Text(hint, style: Theme.of(context).textTheme.bodySmall),
            ),
          if (controller.error != null)
            MaterialBanner(
              content: Text(
                controller.error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
              actions: [
                TextButton(
                  onPressed: () => setState(() => controller.error = null),
                  child: const Text('知道了'),
                ),
              ],
            ),
          if (controller.notice != null)
            Builder(builder: (context) {
              final isErrorNotice = GenerationPresentationPolicy.isErrorNotice(
                controller.notice,
              );
              final color = isErrorNotice
                  ? Theme.of(context).colorScheme.error
                  : Theme.of(context).colorScheme.onSurfaceVariant;
              return Container(
                width: double.infinity,
                color: isErrorNotice
                    ? Theme.of(context)
                        .colorScheme
                        .errorContainer
                        .withValues(alpha: 0.18)
                    : Theme.of(context).colorScheme.surfaceContainerHigh,
                padding: const EdgeInsets.fromLTRB(14, 8, 6, 8),
                child: Row(
                  children: [
                    Icon(
                      isErrorNotice
                          ? Icons.error_outline_rounded
                          : Icons.info_outline_rounded,
                      size: 17,
                      color: color,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        controller.notice!,
                        style: Theme.of(context)
                            .textTheme
                            .bodySmall
                            ?.copyWith(color: color),
                      ),
                    ),
                    IconButton(
                      tooltip: '关闭提示',
                      visualDensity: VisualDensity.compact,
                      onPressed: controller.dismissNotice,
                      icon: const Icon(Icons.close_rounded, size: 18),
                    ),
                  ],
                ),
              );
            }),
          if (room?.isEnded == true)
            Container(
              width: double.infinity,
              color: Theme.of(context).colorScheme.surfaceContainerHigh,
              padding: const EdgeInsets.all(12),
              child: Text(room!.archivePending
                  ? '房间已结束，原文完整保留。归档待整理，网络可用后会自动重试。'
                  : '这个房间已归档，下面保留完整原文供回看。'),
            ),
          Expanded(
            child: NotificationListener<UserScrollNotification>(
              onNotification: _onUserScroll,
              child: ListView.builder(
                controller: scroll,
                padding: const EdgeInsets.fromLTRB(10, 10, 10, 16),
                itemCount: controller.timelineItems.length +
                    (controller.showStreamingDraft ? 1 : 0),
                itemBuilder: (context, index) {
                  final timeline = controller.timelineItems;
                  if (index < timeline.length) {
                    final item = timeline[index];
                    final previous = index == 0
                        ? null
                        : timeline[index - 1];
                    return Column(
                      children: [
                        if (ChatTimestampFormatter.shouldShowDateSeparator(
                          item.createdAt,
                          previous?.createdAt,
                        ))
                          _ImmersiveDateSeparator(
                            createdAt: item.createdAt,
                          ),
                        if (item.isInterruption)
                          _ImmersiveInterruptedTurn(
                            content: item.interruption!.userContent,
                            onReedit: () {
                              input.text = item.interruption!.userContent;
                              input.selection = TextSelection.collapsed(
                                offset: input.text.length,
                              );
                              inputFocus.requestFocus();
                            },
                          )
                        else
                          _ImmersiveMessageView(
                            key: ValueKey(item.message!.id),
                            message: item.message!,
                            art: controller.art,
                            allowDrawing: room?.isEnded == false &&
                                !controller.ending && !controller.art.isSmallForm() &&
                                item.message!.formContext.form != 'q',
                            showForeignReplies: _showForeignReplies,
                            selectedLanguage: _selectedLanguage,
                            bubbleOpacity:
                                _visualStageEnabled ? _panelOpacity : 1.0,
                            ttsPhase:
                                controller.ttsPhaseForMessage(item.message!.id),
                            onSpeechAction: item.message!.isAssistant
                                ? () {
                                    if (controller.ttsPhaseForMessage(item.message!.id) !=
                                        TtsPlaybackPhase.idle) {
                                      controller.stopSpeech();
                                    } else {
                                      _speakMessageSafely(item.message!);
                                    }
                                  }
                                : null,
                            onRegenerate: item.message!.id ==
                                    controller.incompleteReplyDraft?.id
                                ? _confirmRegenerateIncompleteReply
                                : item.message!.isAssistant &&
                                        item.message!.id ==
                                            controller.latestAssistantMessageId &&
                                        !controller.sending &&
                                        controller.room?.isEnded != true
                                    ? () => _confirmRegenerateLatestReply(
                                          item.message!,
                                        )
                                    : null,
                            onKeepOriginal: controller.canKeepOriginalReply &&
                                    identical(item.message, controller.incompleteReplyDraft)
                                ? () => _confirmKeepOriginal(item.message!)
                                : null,
                            onConfirmIncomplete: item.message!.id ==
                                    controller.incompleteReplyDraft?.id
                                ? _confirmAcceptIncompleteReply
                                : null,
                          ),
                      ],
                    );
                  }
                  return _ImmersiveStreamingView(
                    reasoning: controller.streamingReasoning,
                    content: controller.streamingContent,
                  );
                },
              ),
            ),
          ),
          if (controller.ending) const LinearProgressIndicator(),
          if (room?.isEnded != true) _inputBar(),
        ],
      );

  Widget _nsfwButton(ImmersiveRoom room) {
    final active = room.nsfwActive;
    final manualPending = room.nsfwManualOverride.isNotEmpty;
    final tooltip = controller.nsfwRouting
        ? '正在根据当前房间剧情判定本轮是否需要成人小说规则'
        : manualPending
            ? '已手动${active ? '开启' : '关闭'}；下一轮使用后恢复自动判定'
            : '自动判定当前${active ? '已开启' : '未开启'}；点击后下一轮强制${active ? '关闭' : '开启'}';
    return ChatHeaderToggle(
      roomAccent: immersiveRailPink,
      message: tooltip,
      active: active,
      onPressed: controller.sending ||
              controller.ending ||
              controller.nsfwRouting ||
              room.isEnded
          ? null
          : () => controller.setNsfwActive(!active),
      child: const Text('NSFW'),
    );
  }

  @override
  Widget build(BuildContext context) {
    final room = controller.room;
    return ChatDialogueColorScope(
      option: _dialogueColor,
      child: WillPopScope(
        onWillPop: _leave,
        child: Scaffold(
        bottomNavigationBar: CompanionBottomNavigation(
          selectedIndex: 1,
          immersive: true,
          onDestinationSelected: (value) => unawaited(_selectMainTab(value)),
        ),
        appBar: ImmersiveRoomAppBar(
          controls: [_languageSelector(), if (room != null) _nsfwButton(room)],
          actions: [
            if (room != null)
              PopupMenuButton<String>(
                onSelected: (value) async {
                  if (value == 'rename') await _renameRoom();
                  if (value == 'edit') await _editRoom();
                  if (value == 'illustrations') {
                    RoomArtLicense.register();
                    final art = controller.art;
                    await Navigator.of(context).push(MaterialPageRoute<void>(
                      builder: (_) => RoomArtSettingsPage(
                        settings: art.settings,
                        smallForm: art.isSmallForm(),
                        save: art.saveSettings,
                        translate: art.translateTags,
                      ),
                    ));
                  }
                  if (value == 'leave' && await _leave() && mounted) {
                    Navigator.pop(context);
                  }
                  if (value == 'end') await _endRoom();
                  if (value == 'delete') await _deleteRoom();
                  if (value == 'special_pin') {
                    await controller.pinCurrentSpecialStyle();
                    await _refreshTrials();
                  }
                  if (value == 'special_disable') {
                    await controller.disableSpecialStyle();
                  }
                },
                itemBuilder: (_) => [
                  const PopupMenuItem(
                    value: 'rename',
                    child: Text('修改名称'),
                  ),
                  if (!room.isEnded)
                    const PopupMenuItem(
                      value: 'edit',
                      child: Text('房间设定与小说规则'),
                    ),
                  if (!room.isEnded && !controller.loading)
                    const PopupMenuItem(
                      value: 'illustrations',
                      child: Text('插图设置'),
                    ),
                  if (!room.isEnded)
                    const PopupMenuItem(
                      value: 'leave',
                      child: Text('暂时离开'),
                    ),
                  if (!room.isEnded)
                    const PopupMenuItem(
                      value: 'end',
                      child: Text('结束房间'),
                    ),
                  if (!room.isEnded &&
                      _activeSpecialTrial != null &&
                      PersonalityCatalog.isKnownSpecial(
                        _activeSpecialTrial!.styleKey,
                      ) &&
                      room.specialStyleKey != _activeSpecialTrial!.styleKey)
                    PopupMenuItem(
                      value: 'special_pin',
                      child: Text(
                        '改用 ${PersonalityCatalog.special(_activeSpecialTrial!.styleKey).label}',
                      ),
                    ),
                  if (!room.isEnded && room.specialStyleKey.isNotEmpty)
                    PopupMenuItem(
                      value: 'special_disable',
                      child: Text(
                        '解除 ${PersonalityCatalog.special(room.specialStyleKey).label}',
                      ),
                    ),
                  const PopupMenuItem(
                    value: 'delete',
                    child: Text('删除房间'),
                  ),
                ],
              ),
          ],
        ),
        body: controller.loading || !_visualSettingsLoaded
            ? const Center(child: CircularProgressIndicator())
            : LayoutBuilder(
                builder: (context, constraints) {
                  final fraction =
                      _visualStageEnabled ? _panelFraction : 1.0;
                  final panelHeight = constraints.maxHeight * fraction;
                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      if (_visualStageEnabled) RoomImageBackground(
                        config:_background!.config,imageFile:_background!.file,
                        aspectRatio:_background!.aspectRatio),
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 0,
                        height: panelHeight,
                        child: ClipRRect(
                          borderRadius: _visualStageEnabled
                              ? const BorderRadius.vertical(top: Radius.circular(22))
                              : BorderRadius.zero,
                          child: Column(
                            children: [
                              if (room != null &&
                                  FateWheelResult.preview(room.entryContext)
                                      .isNotEmpty)
                                _fateWheelPanel(room),
                              Expanded(
                                child: ColoredBox(
                                  color: Theme.of(context)
                                      .colorScheme
                                      .surface
                                      .withValues(
                                        alpha: _visualStageEnabled
                                            ? _panelOpacity
                                            : 1.0,
                                      ),
                                  child: _conversationPanel(room),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      if (_visualStageEnabled)
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: panelHeight - ChatPanelGrip.inset,
                          child: Center(
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onVerticalDragUpdate: (details) {
                                final next = (_panelFraction -
                                        details.delta.dy /
                                            constraints.maxHeight)
                                    .clamp(0.42, 0.94)
                                    .toDouble();
                                setState(() => _panelFraction = next);
                              },
                              onVerticalDragEnd: (_) =>
                                  controller.db.setSetting(
                                'immersive_panel_fraction',
                                _panelFraction.toStringAsFixed(3),
                              ),
                              child: const ChatPanelGrip(),
                            ),
                          ),
                        ),
                      if (activeTrialCapsuleLabels(
                        personalityBaseKey: _personalityTrial?.baseKey ?? '',
                        specialStyleKey: room?.specialStyleKey ?? '',
                      ).isNotEmpty)
                        Positioned(
                          top: 8,
                          right: 12,
                          child: ActiveTrialCapsule(
                            labels: activeTrialCapsuleLabels(
                              personalityBaseKey:
                                  _personalityTrial?.baseKey ?? '',
                              specialStyleKey:
                                  room?.specialStyleKey ?? '',
                            ),
                          ),
                        ),
                    ],
                  );
                },
              ),
        ),
      ),
    );
  }

  Widget _inputBar() => SafeArea(
        top: false,
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Theme.of(context).colorScheme.surface.withValues(alpha: 0),
                Theme.of(context).colorScheme.surface.withValues(alpha: .84),
              ],
            ),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Padding(
                padding: const EdgeInsets.only(right: 7, bottom: 2),
                child: Tooltip(
                  message: '按当前房间上下文自然推进一步，不替你说话或行动',
                  child: OutlinedButton(
                    onPressed: _canSend ? _advance : null,
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(54, 46),
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      visualDensity: VisualDensity.compact,
                    ),
                    child: const Text('推进'),
                  ),
                ),
              ),
              Expanded(
                child: TextField(
                  controller: input,
                  onChanged: (_) => _inputRevision++,
                  focusNode: inputFocus,
                  enabled: !controller.ending,
                  minLines: 1,
                  maxLines: 6,
                  style: const TextStyle(color: Colors.white),
                  decoration: InputDecoration(
                    hintText: '继续这个房间…',
                    contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                    isDense: true,
                    filled: true,
                    fillColor: const Color(0x152a253a),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(22),
                      borderSide: const BorderSide(color: Colors.white24),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(22),
                      borderSide: BorderSide(color: Theme.of(context).colorScheme.primary),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 7),
              IconButton.filled(
                tooltip: controller.sending ? '停止' : '发送',
                onPressed: controller.ending
                    ? null
                    : controller.sending
                        ? controller.stop
                        : _canSend ? _send : null,
                icon: Icon(
                  controller.sending ? Icons.stop_rounded : Icons.send_rounded,
                ),
              ),
            ],
          ),
        ),
      );
}

class _ImmersiveInterruptedTurn extends StatelessWidget {
  const _ImmersiveInterruptedTurn({
    required this.content,
    required this.onReedit,
  });

  final String content;
  final VoidCallback onReedit;

  @override
  Widget build(BuildContext context) {
    if (ImmersiveSceneAdvance.isMarker(content)) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 9),
          child: Text('已停止推进',
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant)),
        ),
      );
    }
    return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Align(
            alignment: Alignment.centerRight,
            child: _ImmersiveUserBubbleSurface(
              color: Theme.of(context).colorScheme.primaryContainer,
              opacity: 1,
              child: SelectableText(
                content,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      height: 1.45,
                    ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(bottom: 7),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  '已停止生成',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                ),
                const SizedBox(width: 8),
                TextButton(
                  onPressed: onReedit,
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    minimumSize: Size.zero,
                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                  ),
                  child: const Text('重新编辑'),
                ),
              ],
            ),
          ),
        ],
      );
  }
}

class _ImmersiveLanguageButton extends SpeechLanguageOption {
  _ImmersiveLanguageButton({
    required super.language,
    required super.selected,
    required super.onPressed,
  }) : super(
          roomAccent: immersiveRailPink,
          description: (languageName) => '选择$languageName作为沉浸房间朗读语言',
        );
}

class _ImmersiveMessageView extends StatelessWidget {
  const _ImmersiveMessageView({
    super.key,
    required this.message,
    required this.art,
    required this.allowDrawing,
    required this.showForeignReplies,
    required this.selectedLanguage,
    required this.bubbleOpacity,
    required this.ttsPhase,
    this.onSpeechAction,
    this.onRegenerate,
    this.onConfirmIncomplete,
    this.onKeepOriginal,
  });

  final ImmersiveMessage message;
  final RoomArtService art;
  final bool allowDrawing;
  final bool showForeignReplies;
  final ChatLanguage selectedLanguage;
  final double bubbleOpacity;
  final TtsPlaybackPhase ttsPhase;
  final VoidCallback? onSpeechAction;
  final VoidCallback? onRegenerate;
  final VoidCallback? onConfirmIncomplete;
  final VoidCallback? onKeepOriginal;

  @override
  Widget build(BuildContext context) {
    if (message.isUser) {
      if (ImmersiveSceneAdvance.isMarker(message.content)) {
        return Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 9),
            child: Text('推进剧情 · ${ChatTimestampFormatter.time(message.createdAt)}',
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant)),
          ),
        );
      }
      return _ImmersiveUserBubbleSurface(
        color: Theme.of(context).colorScheme.primaryContainer,
        opacity: bubbleOpacity,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SelectableText(
              message.content,
              style: const TextStyle(color: Colors.white, height: 1.45),
            ),
            const SizedBox(height: 4),
            Align(
              alignment: Alignment.centerRight,
              child: Text(
                ChatTimestampFormatter.time(message.createdAt),
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                      fontSize: 10.5,
                    ),
              ),
            ),
          ],
        ),
      );
    }
    final selectedVariant = message.languageVariants[selectedLanguage];
    final displayLanguage = showForeignReplies &&
            selectedLanguage != ChatLanguage.chinese &&
            selectedVariant != null &&
            MessageLanguageVariantDecoder.isPlausibleVariant(
              selectedVariant,
              selectedLanguage,
            )
        ? selectedLanguage
        : ChatLanguage.chinese;
    final segments = message.segmentsFor(displayLanguage);
    final displayedContent = segments.isNotEmpty
        ? ChatSegmentCodec.immersiveDisplayText(segments)
        : message.contentFor(displayLanguage);
    return Padding(
      padding: const EdgeInsets.only(bottom: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (message.reasoningContent.trim().isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(left: 7, right: 4, bottom: 7),
              child: ReasoningPanel(
                reasoning: message.reasoningContent,
                messageId: message.id,
                translationScope: ReasoningTranslationScope.immersive,
              ),
            ),
          _ImmersiveAssistantRail(
            content: displayedContent,
            body: displayLanguage == ChatLanguage.chinese
                ? RoomArtBody(
                    art: art,
                    messageId: message.id,
                    source: message.content,
                    display: displayedContent,
                    interactive: allowDrawing,
                  )
                : _ImmersiveForeignProjection(
                    language: displayLanguage,
                    foreignText: displayedContent,
                    chineseText: message.content,
                    art: art,
                    messageId: message.id,
                    allowDrawing: allowDrawing,
                  ),
            footer: SizedBox(
              width: double.infinity,
              child: Wrap(
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    ChatTimestampFormatter.time(message.createdAt),
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                          fontSize: 10.5,
                        ),
                  ),
                  if (onSpeechAction != null) ...[
                    if (onKeepOriginal != null)
                      TextButton(
                        onPressed: onKeepOriginal,
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          minimumSize: const Size(0, 30),
                          padding: const EdgeInsets.symmetric(horizontal: 5),
                        ),
                        child: const Text('保留原回复'),
                      ),
                    if (onConfirmIncomplete != null)
                      TextButton(
                        onPressed: onConfirmIncomplete,
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          minimumSize: const Size(0, 30),
                          padding: const EdgeInsets.symmetric(horizontal: 5),
                        ),
                        child: Text(onKeepOriginal == null ? '保留这段回复' : '保留截断稿'),
                      ),
                    if (onRegenerate != null)
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        constraints:
                            const BoxConstraints(minWidth: 30, minHeight: 30),
                        padding: EdgeInsets.zero,
                        iconSize: 18,
                        tooltip: '重新生成这条回复',
                        onPressed: onRegenerate,
                        icon: const Icon(Icons.refresh_rounded),
                      ),
                    _ImmersiveSpeechActionButton(
                      phase: ttsPhase,
                      onPressed: onSpeechAction!,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ImmersiveStreamingView extends StatelessWidget {
  const _ImmersiveStreamingView({
    required this.reasoning,
    required this.content,
  });

  final String reasoning;
  final String content;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (reasoning.trim().isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(left: 7, right: 4, bottom: 7),
                child: ReasoningPanel(reasoning: reasoning, streaming: true),
              ),
            if (content.isNotEmpty)
              _ImmersiveAssistantRail(content: content)
            else if (reasoning.isEmpty)
              const Padding(
                padding: EdgeInsets.all(10),
                child: Text(
                  '她正在进入这个场景…',
                  style: TextStyle(color: Colors.white),
                ),
              ),
          ],
        ),
      );
}

class _ImmersiveForeignProjection extends StatelessWidget {
  const _ImmersiveForeignProjection({
    required this.language,
    required this.foreignText,
    required this.chineseText,
    required this.art,
    required this.messageId,
    required this.allowDrawing,
  });

  final RoomArtService art;
  final String messageId;
  final bool allowDrawing;
  final ChatLanguage language;
  final String foreignText;
  final String chineseText;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: 0.48),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            language == ChatLanguage.japanese ? '日本語' : 'ENGLISH',
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: scheme.primary.withValues(alpha: 0.82),
                  letterSpacing: 0.8,
                ),
          ),
          const SizedBox(height: 5),
          NovelTintText(
            text: foreignText,
            style: const TextStyle(height: 1.62),
          ),
          const SizedBox(height: 8),
          Divider(
            height: 1,
            color: scheme.outlineVariant.withValues(alpha: 0.34),
          ),
          const SizedBox(height: 6),
          Text(
            '中文对照',
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant.withValues(alpha: 0.62),
                  fontSize: 9.5,
                ),
          ),
          const SizedBox(height: 2),
          RoomArtBody(
            art: art,
            messageId: messageId,
            source: chineseText,
            display: chineseText,
            interactive: allowDrawing,
            style: TextStyle(
              height: 1.45,
              fontSize: 11.5,
              color: scheme.onSurfaceVariant.withValues(alpha: 0.68),
            ),
          ),
        ],
      ),
    );
  }
}

class _ImmersiveAssistantRail extends StatelessWidget {
  const _ImmersiveAssistantRail({
    required this.content,
    this.body,
    this.footer,
  });

  final String content;
  final Widget? body;
  final Widget? footer;

  @override
  Widget build(BuildContext context) => Container(
        width: double.infinity,
        margin: const EdgeInsets.symmetric(vertical: 5, horizontal: 5),
        padding: const EdgeInsets.fromLTRB(13, 7, 5, 7),
        decoration: BoxDecoration(
          border: Border(
            left: BorderSide(
              color: immersiveRailPink.withValues(alpha: 0.82),
              width: 2,
            ),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            body ??
                NovelTintText(
                  text: content,
                  style: const TextStyle(height: 1.62),
                ),
            if (footer != null) ...[
              const SizedBox(height: 4),
              footer!,
            ],
          ],
        ),
      );
}

class _ImmersiveUserBubbleSurface extends StatelessWidget {
  const _ImmersiveUserBubbleSurface({
    required this.color,
    required this.child,
    required this.opacity,
  });

  final Color color;
  final Widget child;
  final double opacity;

  @override
  Widget build(BuildContext context) {
    final maxWidth =
        MediaQuery.sizeOf(context).width.clamp(260, 560).toDouble() * 0.84;
    return Align(
      alignment: Alignment.centerRight,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: IntrinsicWidth(
          child: Container(
            constraints: BoxConstraints(maxWidth: maxWidth),
            margin: const EdgeInsets.symmetric(vertical: 5, horizontal: 5),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
            decoration: BoxDecoration(
              color: color.withValues(
                alpha: opacity.clamp(0.18, 1).toDouble(),
              ),
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(17),
                topRight: Radius.circular(17),
                bottomLeft: Radius.circular(17),
                bottomRight: Radius.circular(4),
              ),
            ),
            child: child,
          ),
        ),
      ),
    );
  }
}

class _ImmersiveDateSeparator extends StatelessWidget {
  const _ImmersiveDateSeparator({required this.createdAt});

  final DateTime createdAt;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(0, 10, 0, 4),
        child: Center(
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              child: Text(
                ChatTimestampFormatter.dateSeparator(createdAt),
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
              ),
            ),
          ),
        ),
      );
}

class _ImmersiveSpeechActionButton extends StatelessWidget {
  const _ImmersiveSpeechActionButton({
    required this.phase,
    required this.onPressed,
  });

  final TtsPlaybackPhase phase;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final synthesizing = phase == TtsPlaybackPhase.synthesizing;
    final playing = phase == TtsPlaybackPhase.playing;
    return IconButton(
      visualDensity: VisualDensity.compact,
      constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
      padding: EdgeInsets.zero,
      iconSize: 18,
      onPressed: onPressed,
      icon: synthesizing
          ? const Text('…', style: TextStyle(fontSize: 20, height: 0.8))
          : playing
              ? const Text('■', style: TextStyle(fontSize: 15, height: 1))
              : const Icon(Icons.volume_up_outlined),
      tooltip: synthesizing
          ? '停止生成语音'
          : playing
              ? '停止播放'
              : '朗读这条回复',
    );
  }
}
