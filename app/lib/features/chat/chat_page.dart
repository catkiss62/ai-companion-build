import '../../widgets/whale_chat_controls.dart';
import '../singing/singing_request.dart';
import '../singing/singing_request_panel.dart';
import '../singing/singing_records_page.dart';
import '../singing/singing_service.dart';
import '../video/video_records.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import '../video/video_records_page.dart';
import '../../core/tts/speech_action_button.dart';
import 'work_conversation.dart';
import 'work_mode_view.dart';
import 'work_model_settings.dart';
import '../../core/agent/commission_workspace.dart';
import '../more/commission_workspace_page.dart';
import 'word_slice_bridge.dart';
import '../../core/illustration/illustration_job.dart';
import '../illustration/illustration_result_view.dart';
import '../creative/creative_pages.dart';
import '../creative/balance_with_spend.dart';
import 'chat_tail_follower.dart';
import 'chat_composer_tools.dart';
import 'relationship_horizon.dart';
import '../../core/presentation/whale_motion.dart';
import 'chat_attachment_gallery.dart';
import 'chat_attachment_thumbnail.dart';
import 'chat_image_send_dialog.dart';
import 'chat_appearance_settings.dart';
import '../../widgets/caicai_stage_viewport.dart';
import '../../widgets/room_depth_background.dart';
import '../../widgets/caicai_stage_editor.dart';
import '../../widgets/deepseek_speech_preview.dart';
import '../singing/singing_backdrop.dart';
import 'dart:async';
import '../../core/models/desire_state.dart' show DriveKey;
import '../lens/lens_page.dart';
import '../video/shared_video_panel.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel, PlatformException;
import '../../widgets/thinking_icon.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:image_picker/image_picker.dart';

import '../../core/ai/message_language_variant_service.dart';
import '../../core/ai/live2d_chat_motion.dart';
import '../../core/ai/deepseek_balance.dart';
import '../../core/ai/reasoning_translation_service.dart';
import '../../core/agent/agent_tool.dart';
import '../../core/agent/agent_tool_registry.dart';
import '../../core/models/chat_message.dart';
import '../../core/models/chat_language_variant.dart';
import '../../core/models/chat_segment.dart';
import '../../core/database/app_database.dart';
import '../../core/diagnostics/attachment_pipeline_telemetry.dart';
import '../../core/models/message_attachment.dart';
import '../../core/platform/android_bridge.dart';
import '../../core/platform/notification_reply_inbox.dart';
import '../../core/personality/playful_form_state.dart';
import '../../core/storage/message_attachment_storage.dart';
import '../../core/stickers/sticker_pack_storage.dart';
import 'sticker_picker_sheet.dart';
import '../../core/models/proactive_intent.dart';
import '../../core/models/proactive_frequency.dart';
import '../../core/models/proactive_notification_settings.dart';
import '../../core/presentation/chat_visuals.dart';
import '../../core/presentation/generation_presentation_policy.dart';
import '../../core/presentation/chat_route_observer.dart';
import '../../core/relationship/relationship_age.dart';
import '../../core/tts/tts_playback_queue.dart';
import '../../core/tts/tts_text_processor.dart';
import '../../widgets/reasoning_panel.dart';
import '../../widgets/action_tint_text.dart';
import '../../widgets/chat_portrait_stage.dart';
import '../../widgets/chat_emotion_effect_layer.dart';
import '../../widgets/caicai_live2d_stage.dart';
import '../../widgets/playful_heat_gauge.dart';
import 'chat_controller.dart';
import 'chat_form_presentation.dart';
import 'manual_ds_reply_button.dart';
import 'live2d_settings_page.dart';
import 'chat_timestamp_formatter.dart';
import '../reference/reference_library_page.dart';
import '../phone/simulated_phone_page.dart';
import '../phone/calendar_reminder_page.dart';
import '../memory/remembered_user_facts_page.dart';
import '../../core/phone/calendar_reminder_followup.dart';
import '../immersive/immersive_room_page.dart';
import '../model_dialogue/model_dialogue_page.dart';
import 'chat_quick_settings_pages.dart';
import 'cedar_toy_activity_window.dart';
import '../fishbowl/fishbowl_page.dart';

/// Selection-only focus changes are harmless, but typing the same caption
/// again after a dialog opened is a new edit and must not be cleared.
class ChatInputController extends TextEditingController {
  int revision = 0;

  @override
  set value(TextEditingValue next) {
    if (next.text != text || next.composing != value.composing) revision++;
    super.value = next;
  }

  void clearSubmitted(int submittedRevision) {
    if (revision == submittedRevision) clear();
  }

  bool reedit(String content) {
    if (text.isNotEmpty && content != text) return false;
    if (content != text) value = TextEditingValue(text: content,
        selection: TextSelection.collapsed(offset: content.length));
    return true;
  }
}

typedef _HeldImages = ({List<PreparedImageAttachment> images, String caption, int revision});

/// A built ListView row can be cached above or below the actual viewport.
class ChatReadWindow {
  static bool atTail({required bool visible, required bool following,
      required bool covered, required ScrollController scroll}) =>
      visible && following && !covered && scroll.hasClients &&
      scroll.positions.length == 1 && scroll.position.hasContentDimensions &&
      scroll.position.extentAfter < 8 && scroll.position.viewportDimension > 0;

  static List<String> visibleRows(GlobalKey viewport, Map<String, GlobalKey> rows) {
    final box = viewport.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize || box.size.isEmpty) return const [];
    final bounds = box.localToGlobal(Offset.zero) & box.size;
    return [
      for (final row in rows.entries)
        if (row.value.currentContext?.findRenderObject() case final RenderBox child)
          if (child.attached && child.hasSize && !child.size.isEmpty &&
              bounds.overlaps(child.localToGlobal(Offset.zero) & child.size)) row.key,
    ];
  }
}

class ChatPage extends StatefulWidget {
  const ChatPage({super.key, this.active = false, this.onOpenMore,
      this.onSelectMainTab});

  final bool active;
  final VoidCallback? onOpenMore;
  final ValueChanged<int>? onSelectMainTab;

  @override
  State<ChatPage> createState() => ChatPageState();
}

class ChatPageState extends State<ChatPage> with WidgetsBindingObserver, RouteAware {
  final _sharedVideoTask = SharedVideoTask.instance;
  VideoCardHistory _savedVideos = const VideoCardHistory.empty();
  int _videoRead = 0;
  String _videoScope = '';
  Future<void> _refreshVideoHistory() async {
    if (!mounted || defaultTargetPlatform != TargetPlatform.android) return;
    final ticket = ++_videoRead;
    if (_sharedVideoTask.archiveScope != _videoScope) {
      _videoScope = _sharedVideoTask.archiveScope;
      setState(() => _savedVideos = const VideoCardHistory.empty());
    }
    try {
      final rows = await _sharedVideoTask.records.chatHistory();
      if (mounted && ticket == _videoRead) {
        setState(() => _savedVideos = rows.withFirstMessage(controller.messages.firstOrNull?.id));
      }
    } catch (_) {
      // Chat remains available during a transient storage failure.
    }
  }
  final ChatController controller = ChatController();
  final input = ChatInputController();
  _HeldImages? _heldImages;
  final FocusNode inputFocus = FocusNode();
  final ScrollController scroll = ScrollController();
  final ImagePicker _imagePicker = ImagePicker();
  final AndroidBridge _android = AndroidBridge.instance;
  late final StickerPackStorage _stickerStorage =
      StickerPackStorage(db: AppDatabase.instance);
  final LayerLink _composerToolsLink = LayerLink();
  final GlobalKey _composerToolsAnchor = GlobalKey();
  final _workFocus = FocusNode();
  final _workInput = TextEditingController();
  late final _work = WorkConversation(controller.db, controller.secureConfig,
    () => controller.generationActive);
  bool _showWork = false, _orbEnabled = false;
  bool closeWorkPanel() {
    if (!_showWork) return false;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _showWork = false);
    unawaited(_onChatOpened());
    return true;
  }

  void _openWork() {
    _closeComposerTools();
    FocusManager.instance.primaryFocus?.unfocus();
    _wordSlice.hide();
    unawaited(_caicaiMotion.stop());
    setState(() => _showWork = true);
  }

  Future<void> _restoreWorkOrb() async {
    final enabled = await controller.db.getSetting('work_mode_orb') == '1';
    if (mounted) setState(() => _orbEnabled = enabled);
  }

  Future<void> _chooseWork() async {
    final file = await Navigator.push<String>(context, MaterialPageRoute(
      builder: (_) => CommissionWorkspacePage(selectTask: !_work.busy)));
    if (!mounted || file == null || _work.busy) return;
    try {
      await _work.open(await CommissionWorkspace.open(), file);
      if (!mounted) return;
      _workInput.clear();
      _openWork();
    } catch (error) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('打开工作记录失败 · $error')));
    }
  }

  Future<void> _workSettings() async {
    final browse = await Navigator.push<bool>(context, MaterialPageRoute(
      builder: (ctx) => StatefulBuilder(builder: (ctx, refresh) => Scaffold(
        appBar: AppBar(title:const Text('工作模式')),
        body:ListView(children:[
          SwitchListTile(title:const Text('开启工作模式'),subtitle:const Text('在聊天页显示鲸尾悬浮球'),
            value:_orbEnabled,onChanged:(value) async {
              await controller.db.setSetting('work_mode_orb',value?'1':'0');
              if (!mounted) return;
              setState(() { _orbEnabled=value; if(!value) _showWork=false; });
              if(ctx.mounted) refresh(() {});
            }),
          WorkModelSettings(controller.db),
          ListTile(leading:const Icon(Icons.folder_open_outlined),title:const Text('工作区'),
            trailing:const Icon(Icons.chevron_right),onTap:()=>Navigator.pop(ctx,true)),
        ])))));
    if(mounted && browse==true) await _chooseWork();
  }

  OverlayEntry? _composerToolsOverlay;
  SelectedUserSticker? _selectedUserSticker;
  Timer? _externalSyncTimer;
  int _externalSyncTicks = 0;
  bool _refreshingPlayfulForm = false;
  int _playfulWriteRevision = 0;
  bool _appResumed = WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
  ModalRoute<dynamic>? _observedRoute;
  bool _wordSlicePlaying = false;
  late final _wordSlice = WordSliceBridge(onPlaying: (value) {
    if (mounted && value != _wordSlicePlaying) setState(() => _wordSlicePlaying = value);
  });
  bool _routeVisible = true;
  int _chatOpenEpoch = 0;
  bool get _chatForeground => widget.active && _appResumed && _routeVisible;
  bool get _chatVisible => _chatForeground && !_showWork;
  final _timelineViewport = GlobalKey();
  final _assistantRows = <String, GlobalKey>{};
  late final StreamSubscription<void> _attentionChanges;
  bool _checkingRead = false;
  int _attentionRevision = 0;
  (String, int)? _lastRead;

  bool get _readingTail => mounted && !_initializingMessages &&
      ChatReadWindow.atTail(visible: _chatVisible, following: _mayFollowTimeline,
        covered: singingBackdrop.value || _wordSlicePlaying || _composerToolsOverlay != null ||
            CaicaiLive2DService.editor.value != null || _showCedarActivityWindow ||
            !(_observedRoute?.secondaryAnimation?.isDismissed ?? true), scroll: scroll);

  // Check after a real frame, never from a visibility guess in a controller
  // callback. A late notification triggers another pass even with no new row.
  void _scheduleReadCheck() {
    if (!mounted || _checkingRead || !_chatVisible || _initializingMessages) return;
    _checkingRead = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkingRead = false;
      if (_readingTail) _acknowledgeRendered().ignore();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _acknowledgeRendered() async {
    final latest = controller.messages.reversed.where((m) => m.isAssistant).firstOrNull;
    if (latest == null) return;
    final stamp = (latest.id, _attentionRevision);
    if (stamp == _lastRead) return;
    final ids = ChatReadWindow.visibleRows(_timelineViewport, _assistantRows);
    if (!ids.contains(latest.id)) return;
    final scope = await controller.db.notificationReplyScope(latest.id);
    if (!_readingTail || stamp.$2 != _attentionRevision ||
        controller.messages.reversed.where((m) => m.isAssistant).firstOrNull?.id != latest.id) return;
    final visible = ChatReadWindow.visibleRows(_timelineViewport, _assistantRows);
    if (!visible.contains(latest.id)) return;
    await _android.acknowledgePresentedChat(visible, scope);
    _lastRead = stamp;
  }
  bool _pickingImage = false;
  bool _visualStageEnabled = true;
  bool _emotionAnimationEnabled = true;
  bool _emotionSoundEnabled = false;
  double _emotionSoundVolume = 0.15;
  bool _showEmotionLabel = true;
  bool _typewriterEnabled = true;
  ChatDialogueColorOption _dialogueColor = ChatDialogueColorOption.purple;
  RelationshipAge? _relationshipAge;
  bool _ttsEnabled = false;
  bool _showForeignReplies = false;
  ChatLanguage _selectedLanguage = ChatLanguage.chinese;
  int _languageEdit = 0;
  int _languageRead = 0;

  Future<ChatLanguage?> _refreshLanguage() async {
    final edit = _languageEdit;
    final read = ++_languageRead;
    final language = await controller.sharedSpeechLanguage();
    if (!mounted || !_chatVisible || edit != _languageEdit || read != _languageRead) return null;
    if (_selectedLanguage != language) setState(() => _selectedLanguage = language);
    return language;
  }
  double _panelOpacity = 0.75;
  double _panelFraction = 0.62;
  ChatPortraitSet _portraitSet = ChatPortraitSet.largeWhale;
  double? _caicaiStableHeight;
  final _caicaiViewport = CaicaiStageViewport();
  bool _caicaiEnabled = false;
  final _caicaiMotion = Live2dChatMotion();
  final _formPresentation = ChatFormPresentation();
  PlayfulFormState get _playfulForm => _formPresentation.state;
  double _portraitScale = ChatPortraitTransform.defaults.scale;
  Offset _portraitOffset = ChatPortraitTransform.defaults.offset;
  int _typewriterMs = 48;
  String _backgroundMode = 'auto';
  bool _backgroundDepth = false;
  double _backgroundDepthStrength = .55;
  ChatEmotionVisual _currentEmotion = ChatVisualResolver.normal;
  String _currentEmotionLabel = '正常';
  bool _followLatest = true;
  bool _draggingPanel = false;
  bool _draggingTimeline = false;
  double? _lastTimelineViewport;
  Timer? _viewportSettleTimer;

  bool get _mayFollowTimeline => mounted && widget.active && _followLatest &&
      !_draggingPanel && !_draggingTimeline && _viewportSettleTimer == null;

  late final _tailFollower = ChatTailFollower(
    controller: scroll,
    canFollow: () => _mayFollowTimeline,
    onProgrammaticChange: (value) {
      _programmaticScroll = value;
      controller.displayTrace.scroll(value);
    },
  );
  bool _programmaticScroll = false;
  bool _avatarTired = false;
  int _fatigueRead = 0;
  Future<void> _refreshAvatarFatigue() async {
    final request = ++_fatigueRead;
    try {
      final state = await controller.db.loadDesire();
      final tired = (state.drives[DriveKey.fatigue] ?? 0) >= .66;
      if (mounted && request == _fatigueRead && tired != _avatarTired) {
        setState(() => _avatarTired = tired);
      }
    } catch (_) { /* A missing snapshot does not imply fatigue. */ }
  }

  bool _lastGenerationActive = false;
  String _lastStreamingReasoning = '';
  String _lastStreamingContent = '';
  GlobalKey? _pendingTailAnchor;
  static const _streamingBubbleKey = ValueKey('streaming-reply');
  final GlobalKey _timelineTailKey = GlobalKey();
  final GlobalKey _streamingBodyTailKey = GlobalKey();
  ProactiveNotificationSound _notificationSound =
      ProactiveNotificationSound.chime;
  ProactiveFrequencyMode _proactiveFrequency =
      ProactiveFrequencyPolicy.defaultMode;
  TtsReadingScope _ttsReadingScope = TtsReadingScope.dialogueOnly;
  final Set<String> _knownMessageIds = <String>{};
  String? _caicaiPresentationKey;
  String? _animatedMessageId;
  bool _initializingMessages = true;
  String _lastPresentedAssistantId = '';
  bool _showCedarActivityWindow = false;

  void _videoCardChanged() {
    if (!mounted) return;
    setState(() {});
    if (_mayFollowTimeline) _anchorTimelineTail();
  }

  @override
  void initState() {
    super.initState();
    unawaited(_refreshAvatarFatigue());
    if (defaultTargetPlatform == TargetPlatform.android) {
      unawaited(SingingService.instance.initialize().catchError((Object _) {}));
    }
    _sharedVideoTask.cardTime.addListener(_videoCardChanged);
    _sharedVideoTask.receiptWriter.addListener(_videoCardChanged);
    _sharedVideoTask.archiveRevision.addListener(_refreshVideoHistory);
    unawaited(_sharedVideoTask.initialize().then((_) async {if(mounted) await _refreshVideoHistory();}));
    WidgetsBinding.instance.addObserver(this);
    inputFocus.addListener(_onComposerFocusChanged);
    controller.addListener(_onChanged);
    controller.draftProgress.addListener(_onDraftProgress);
    _attentionChanges = _android.chatAttentionChanged.listen((_) {
      _attentionRevision++;
      _scheduleReadCheck();
    });
    _notificationChanges = AndroidBridge.instance.notificationRepliesChanged.listen(
      (_) => unawaited(_checkNotificationReplies()),
    );
    _initializeController();
  }


  Future<void> _initializeController() async {
    await controller.initialize();
    if (mounted) unawaited(_restoreWorkOrb());
    unawaited(CalendarReminderFollowup(AppDatabase.instance).deliverOne());
    await _loadVisualSettings();
    await _refreshPlayfulForm();
    await _restorePresentationCursor();
    if (!mounted) return;
    _initializingMessages = false;
    _onChanged();
    unawaited(_onChatOpened());
    _scrollToLatest();
    await _recoverLostImage();
    if (!mounted) return;
    _externalSyncTimer = Timer.periodic(const Duration(milliseconds: 400), (_) {
      if (_chatForeground &&
          !controller.analyzingImage) {
        // Work mode still needs generation state from the other engine.
        // Transfer lives on a separate route, so the chat tab can remain
        // mounted and active while a backup replaces its saved form.
        if (++_externalSyncTicks % 5 == 0) unawaited(_refreshPlayfulForm());
        unawaited(controller.syncExternalMessages());
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (route == _observedRoute) return;
    chatRouteObserver.unsubscribe(this);
    _observedRoute?.secondaryAnimation?.removeStatusListener(_wordSliceRouteStatus);
    _observedRoute = route;
    route?.secondaryAnimation?.addStatusListener(_wordSliceRouteStatus);
    _routeVisible = route?.isCurrent ?? true;
    if (route != null) chatRouteObserver.subscribe(this, route);
  }

  // RouteAware is notified before the previous route finishes sliding back.
  // Native coordinates must come from the settled Flutter frame.
  void _wordSliceRouteStatus(AnimationStatus status) {
    if (mounted && _routeVisible && status == AnimationStatus.dismissed) {
      setState(() {});
    }
  }

  @override
  void didPushNext() {
    setState(() => _routeVisible = false);
    final preview = CaicaiLive2DService.editor.value;
    if (preview?['mode'] == 'speechPreview') {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (identical(preview, CaicaiLive2DService.editor.value)) {
          CaicaiLive2DService.editor.value = null;
        }
      });
    }
    controller.displayTrace.close();
    _wordSlice.hide();
    _chatOpenEpoch++;
    unawaited(_caicaiMotion.stop());
  }

  @override
  void didPop() {
    _routeVisible = false;
    controller.displayTrace.close();
    _wordSlice.hide();
    _chatOpenEpoch++;
    unawaited(_caicaiMotion.stop());
  }

  @override
  void didPopNext() {
    setState(() => _routeVisible = true);
    unawaited(_onChatOpened());
  }

  late final StreamSubscription<void> _notificationChanges;
  List<NotificationDraft> _notificationDrafts = const [];
  bool _checkingReplies = false, _checkAgain = false, _editingReply = false;

  Future<void> _checkNotificationReplies() async {
    bool active() => mounted && _chatVisible && !_initializingMessages;
    if (!active() || _editingReply) return;
    if (_checkingReplies) {
      _checkAgain = true;
      return;
    }
    _checkingReplies = true;
    try {
      do {
        _checkAgain = false;
        final drafts = await NotificationDraft.collect(controller, visible: active);
        if (active() && (drafts.isNotEmpty || _notificationDrafts.isNotEmpty)) {
          setState(() => _notificationDrafts = drafts);
        }
      } while (_checkAgain && active());
    } catch (_) {
      // A missing host or temporarily unavailable database is not a receipt.
      // Retry reading native storage the next time the chat becomes visible.
    } finally {
      _checkingReplies = false;
    }
  }

  Future<void> _reviewNotificationReply(NotificationDraft draft) async {
    if (_editingReply || _checkingReplies || !_chatVisible) return;
    _editingReply = true;
    try {
      if (!await draft.stillPending(controller.db) || !mounted || !_chatVisible) return;
      var edited = draft.text;
      final send = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('待发送的通知回复'),
          scrollable: true,
          content: TextFormField(
            initialValue: draft.text, minLines: 2, maxLines: 6,
            onChanged: (value) => edited = value,
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('丢弃')),
            TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('稍后')),
            FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('发送')),
          ],
        ),
      );
      if (send == false) {
        if (!await draft.finish('retired') && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('未能确认丢弃，请重新核对。')));
        }
      } else if (send == null && edited.trim().isNotEmpty && edited.trim() != draft.text) {
        if (!await draft.keep(controller.db, edited) && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('未能保存这次编辑，请重新核对。')));
        }
      } else if (send == true && mounted && edited.trim().isNotEmpty) {
        if (!await draft.send(controller, edited) && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('本次未发送，请核对通知回复。')));
        }
      }
    } catch (_) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('暂时无法处理通知回复，请稍后重试。')));
    } finally {
      _editingReply = false;
      unawaited(_checkNotificationReplies());
    }
  }

  Future<void> _onChatOpened() async {
    final epoch = ++_chatOpenEpoch;
    if (_initializingMessages || !_chatVisible) return;
    controller.invalidateExternalReplyControls();
    unawaited(_checkNotificationReplies());
    _refreshLanguage().ignore();
    try {
      await controller.refreshDeepThinking();
      await controller.syncExternalMessages();
      if (!mounted || !_chatVisible || epoch != _chatOpenEpoch) return;
      _scheduleReadCheck();
      await controller.onChatOpened(canStart: () => mounted && _chatVisible && epoch == _chatOpenEpoch);
    } catch (_) {
      // Opening a page must not fail when optional speech is unavailable.
    }
  }

  Future<void> _restorePresentationCursor() async {
    final storedValue = await AppDatabase.instance.getSetting(
      'chat_last_presented_assistant_id',
    );
    final stored = storedValue ?? '';
    ChatMessage? unseenAssistant;
    if (stored.isNotEmpty) {
      final cursor = controller.messages.indexWhere(
        (message) => message.id == stored,
      );
      if (cursor >= 0) {
        for (final message in controller.messages.skip(cursor + 1)) {
          if (message.isAssistant) {
            unseenAssistant = message;
          }
        }
      }
    }
    _knownMessageIds.addAll(controller.messages.map((message) => message.id));
    for (final message in controller.messages.reversed) {
      if (message.isAssistant) {
        _caicaiPresentationKey = '${message.id}:${message.sourceRevision}:${message.content.hashCode}';
        break;
      }
    }
    if (_typewriterEnabled && unseenAssistant != null) {
      // A non-empty cursor proves this answer was committed after the last
      // completed App presentation. Resume it once, including ordinary turns
      // interrupted while post-turn work was still active.
      _animatedMessageId = unseenAssistant.id;
    } else {
      // A fresh install/upgrade with no cursor must not replay arbitrary chat
      // history. Seed the cursor only when no interrupted presentation exists.
      await _markLatestAssistantPresented();
    }
  }

  Future<void> _markLatestAssistantPresented() async {
    String latest = '';
    for (final message in controller.messages.reversed) {
      if (message.isAssistant) {
        latest = message.id;
        break;
      }
    }
    if (latest.isEmpty || latest == _lastPresentedAssistantId) return;
    _lastPresentedAssistantId = latest;
    await AppDatabase.instance.setSetting(
      'chat_last_presented_assistant_id',
      latest,
    );
  }

  @override
  void didUpdateWidget(covariant ChatPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active && !widget.active) {
      controller.displayTrace.close();
      _wordSlice.hide();
      _chatOpenEpoch++;
      unawaited(_caicaiMotion.stop());
    }
    if (!oldWidget.active && widget.active) {
      if (!_initializingMessages && _appearanceVisit != ChatAppearanceSettings.editorVisit) {
        _loadVisualSettings().ignore();
      }
      // A backup can replace the persisted form while this tab stays mounted.
      // Refresh it when the user returns, even if no new chat turn was added.
      unawaited(_refreshPlayfulForm());
      _scrollToLatest();
      if (!controller.analyzingImage) {
        unawaited(_onChatOpened());
      }
    }
  }

  // A text delta changes only the draft. Committed messages, tools, TTS,
  // form changes and generation boundaries still use _onChanged.
  void _onDraftProgress() {
    if (!mounted || _initializingMessages) return;
    _lastStreamingReasoning = controller.streamingReasoning;
    final content = controller.streamingContent;
    if (_lastStreamingContent != content && content.trim().isNotEmpty) {
      final emotion = ChatVisualResolver.resolve(content);
      if (emotion.key != _currentEmotion.key) {
        setState(() => _currentEmotion = emotion);
      }
    }
    _lastStreamingContent = content;
    if (!_chatVisible || !_mayFollowTimeline || !controller.generationActive) return;
    if (content.trim().isNotEmpty) {
      _anchorStreamingBody();
    } else {
      _scrollToLatest();
    }
  }

  void _onChanged() {
    if (!mounted || _initializingMessages) return;
    _savedVideos = _savedVideos.withFirstMessage(controller.messages.firstOrNull?.id);
    final generationEnded =
        _lastGenerationActive && !controller.generationActive;
    final generationStarted = !_lastGenerationActive && controller.generationActive;
    _lastGenerationActive = controller.generationActive;
    if (generationEnded && _caicaiEnabled) unawaited(_refreshAvatarFatigue());
    final streamChanged =
        _lastStreamingReasoning != controller.streamingReasoning ||
            _lastStreamingContent != controller.streamingContent;
    _lastStreamingReasoning = controller.streamingReasoning;
    _lastStreamingContent = controller.streamingContent;
    // Rerolls reuse the reply ID. Once its old row is gone, the replacement
    // should get the same typewriter presentation as any other new answer.
    final activeId = controller.activeGenerationAssistantMessageId;
    if (activeId != null && controller.generationActive &&
        _knownMessageIds.contains(activeId) &&
        !controller.messages.any((message) => message.id == activeId)) {
      _knownMessageIds.remove(activeId);
      if (_animatedMessageId == activeId) _animatedMessageId = null;
    }
    var discoveredUser = false;
    var discoveredAssistant = false;
    for (final message in controller.messages) {
      if (!_knownMessageIds.add(message.id)) continue;
      if (message.isUser) {
        discoveredUser = true;
      } else if (message.isAssistant) {
        // Keep a pending presentation even for a static bubble discovered
        // behind another tab, a route or the work panel.
        _animatedMessageId = _typewriterEnabled || !_chatVisible ? message.id : null;
        discoveredAssistant = true;
      }
    }
    if (_chatVisible) {
      if (generationStarted || (discoveredAssistant &&
          !controller.generationActive && !generationEnded)) controller.displayTrace.generation();
      if (discoveredAssistant) controller.displayTrace.reply();
      controller.displayTrace.speech(controller.ttsState.running,
        playing: controller.ttsState.phase == TtsPlaybackPhase.playing);
      if ((generationEnded || discoveredAssistant) &&
          !controller.generationActive &&
          (!_typewriterEnabled || _animatedMessageId == null)) controller.displayTrace.settle();
    }
    if (discoveredAssistant &&
        GenerationPresentationPolicy.markPresentedOnDiscovery(
          typewriterEnabled: _typewriterEnabled,
          chatVisible: _chatVisible,
        )) {
      unawaited(_markLatestAssistantPresented());
    }
    if (controller.streamingContent.trim().isNotEmpty) {
      // Streaming may preview a portrait, but the header label only changes
      // after the final DeepSeek 19-label envelope has been persisted.
      _currentEmotion =
          ChatVisualResolver.resolve(controller.streamingContent);
    } else {
      for (final message in controller.messages.reversed) {
        if (!message.isAssistant) continue;
        if (message.emotionKey.isNotEmpty) {
          _currentEmotion =
              ChatVisualResolver.resolveEmotionKey(message.emotionKey);
          _currentEmotionLabel = message.emotionLabel.isEmpty
              ? _currentEmotion.zhLabel
              : message.emotionLabel;
        } else {
          _currentEmotion = ChatVisualResolver.resolve(message.content);
          _currentEmotionLabel = _currentEmotion.zhLabel;
        }
        break;
      }
    }
    if (discoveredUser) unawaited(_caicaiMotion.stop());
    _caicaiMotion.playbackChanged(ownerId: controller.ttsState.ownerId,
      running: controller.ttsState.running);
    final latestDialogue = controller.latestDialogueMessage;
    if (!_caicaiEnabled || !_visualStageEnabled || !_chatVisible ||
        latestDialogue == null || !latestDialogue.isAssistant) {
      unawaited(_caicaiMotion.stop());
    } else if (!discoveredUser) {
      final reply = latestDialogue;
      bool current() => mounted && _chatVisible && _caicaiEnabled && _visualStageEnabled &&
          controller.latestDialogueMessage?.id == reply.id &&
          controller.latestDialogueMessage?.sourceRevision == reply.sourceRevision &&
          controller.latestDialogueMessage?.content == reply.content;
      final key = '${reply.id}:${reply.sourceRevision}:${reply.content.hashCode}';
      if (discoveredAssistant || key != _caicaiPresentationKey) {
        _caicaiPresentationKey = key;
        unawaited(_caicaiMotion.present(db: controller.db, message: reply,
          emotion: _currentEmotion.key, canContinue: current));
      } else if (controller.ttsState.running && controller.ttsState.ownerId == reply.id) {
        unawaited(_caicaiMotion.resume(id: reply.id, reply: reply.content, revision: reply.sourceRevision,
          canContinue: current));
      }
    }
    setState(() {});
    if (discoveredUser || discoveredAssistant || generationEnded) {
      unawaited(_refreshPlayfulForm());
    }
    if (GenerationPresentationPolicy.shouldFollowChatNotification(
      followLatest: _followLatest,
      generationActive: controller.generationActive,
      generationEnded: generationEnded,
      streamChanged: streamChanged,
      discoveredUser: discoveredUser,
      discoveredAssistant: discoveredAssistant,
    )) {
      if (discoveredUser) {
        // Sending from this page or the native overlay must immediately show
        // the newly committed user bubble, even if the user had scrolled up.
        _followLatest = true;
        _anchorTimelineTail();
      } else if (controller.generationActive &&
          controller.streamingContent.trim().isNotEmpty) {
        // Follow the actual visible answer tail. A long reasoning panel above
        // it may change height dramatically while streaming/collapsing, so the
        // ListView's old max extent is not a stable anchor.
        _anchorStreamingBody();
      } else if (generationEnded || discoveredAssistant) {
        _anchorTimelineTail();
      } else if (controller.generationActive && streamChanged) {
        // Reasoning deltas arrive faster than a 180 ms animation can finish.
        // Jumping here prevents queued animations from lagging behind the
        // provider stream and later winning against the final collapse anchor.
        _scrollToLatest();
      }
    }
    if (discoveredAssistant || generationEnded) _scheduleReadCheck();
  }

  void _applyPlayfulForm(PlayfulFormState next) {
    setState(() => _formPresentation.update(
          next,
          activeReplyId: controller.localFormReplyId,
        ));
  }

  Future<void> _refreshPlayfulForm() async {
    if (_refreshingPlayfulForm) return;
    _refreshingPlayfulForm = true;
    final revision = _playfulWriteRevision;
    try {
      final state = await PlayfulFormStore(AppDatabase.instance).load();
      if (mounted && revision == _playfulWriteRevision &&
          (state.manualRevision != _playfulForm.manualRevision || state.heat != _playfulForm.heat ||
          state.qForm != _playfulForm.qForm || state.locked != _playfulForm.locked)) {
        _applyPlayfulForm(state);
      }
    } finally {
      _refreshingPlayfulForm = false;
    }
  }

  Future<void> _onPlayfulFormAction(String action) async {
    final store = PlayfulFormStore(AppDatabase.instance);
    final revision = ++_playfulWriteRevision;
    try {
      final next = await (switch (action) {
        'lock' => store.lock(true),
        'unlock' => store.lock(false),
        'kindle' => store.interact(true),
        'comfort' => store.interact(false),
        _ => throw ArgumentError.value(action),
      });
      if (mounted && revision == _playfulWriteRevision) {
        // A read started while this write was pending can still return the old state.
        _playfulWriteRevision++;
        _applyPlayfulForm(next);
      }
    } catch (_) {
      if (mounted && revision == _playfulWriteRevision) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('形态状态未能更新，请重试')));
      }
    }
  }

  bool _onUserScroll(UserScrollNotification notification) {
    if (notification.depth != 0 || _programmaticScroll || !scroll.hasClients) return false;
    final distance = scroll.position.maxScrollExtent - scroll.offset;
    if (notification.direction == ScrollDirection.forward) {
      // Only an actual upward user gesture disables follow mode. Content-size
      // changes from a growing/collapsing reasoning panel are not user scrolls.
      _followLatest = false;
    } else if (distance < 8) {
      _followLatest = true;
    }
    return false;
  }

  int _visualSettingsRevision = 0;
  int _appearanceVisit = 0;

  void refreshRestoredAppearance() {
    // Display refresh cannot change the outcome of an already committed
    // restore. A subsequent settings visit can retry a transient read error.
    if (mounted) _loadVisualSettings().ignore();
  }

  Future<void> _loadVisualSettings() async {
    final db = AppDatabase.instance;
    final revision = ++_visualSettingsRevision;
    final visit = ChatAppearanceSettings.editorVisit;
    final languageEdit = _languageEdit;
    final languageRead = _languageRead;
    final age = await db.relationshipAge();
    final prefs = await ChatAppearanceSettings.read(db);
    if (!mounted || revision != _visualSettingsRevision) return;
    _visualStageEnabled =
        prefs['chat_visual_stage_enabled'] != '0';
    _emotionAnimationEnabled =
        prefs['emotion_animation_enabled'] != '0';
    _emotionSoundEnabled =
        prefs['emotion_sound_enabled'] == '1';
    _emotionSoundVolume = (double.tryParse(
              prefs['emotion_sound_volume'] ?? '',
            ) ??
            0.15)
        .clamp(0.0, 1.0)
        .toDouble();
    _showEmotionLabel =
        prefs['show_emotion_label'] != '0';
    _typewriterEnabled =
        prefs['chat_typewriter_enabled'] != '0';
    _dialogueColor = ChatDialogueColorOption.fromSetting(
      prefs[ChatDialogueColorOption.settingKey],
    );
    _appearanceVisit = visit;
    _relationshipAge = age;
    _ttsEnabled = prefs['tts_enabled'] == '1';
    _showForeignReplies =
        prefs['show_foreign_replies'] == '1';
    if (languageEdit == _languageEdit && languageRead == _languageRead) {
      _selectedLanguage = ChatLanguage.tryParse(prefs['tts_language']) ?? ChatLanguage.chinese;
    }
    _notificationSound = ProactiveNotificationSound.fromSetting(
      prefs['proactive_notification_sound'],
    );
    _proactiveFrequency = ProactiveFrequencyMode.fromSetting(
      prefs[ProactiveFrequencyPolicy.settingKey],
    );
    _ttsReadingScope = TtsReadingScope.fromSetting(
      prefs['tts_reading_scope'],
    );
    _panelOpacity = (double.tryParse(
              prefs['chat_panel_opacity'] ?? '',
            ) ??
            0.75)
        .clamp(0.45, 0.95)
        .toDouble();
    _panelFraction = (double.tryParse(
              prefs['chat_panel_fraction'] ?? '',
            ) ??
            0.62)
        .clamp(0.42, 0.94)
        .toDouble();
    _portraitSet = chatPortraitSetFromKey(
      prefs['chat_portrait_set'],
    );
    _caicaiEnabled = prefs['chat_portrait_mode'] == 'caicai_live2d';
    if (!_caicaiEnabled) unawaited(_caicaiMotion.stop());
    _applyPortraitTransform(_portraitSet, prefs);
    _typewriterMs = (int.tryParse(
              prefs['chat_typewriter_ms'] ?? '',
            ) ??
            48)
        .clamp(20, 120)
        .toInt();
    _backgroundMode =
        prefs['chat_background_mode'] ?? 'auto';
    _backgroundDepth = prefs['chat_background_depth'] == '1';
    _backgroundDepthStrength = RoomDepthBackground.parseStrength(
        prefs['chat_background_depth_strength']);
    if (!_initializingMessages) setState(() {});
    await _android.setOverlayDialogueColor(_dialogueColor.key);
  }

  String _portraitSettingKey(String field, ChatPortraitSet set) =>
      'chat_portrait_${field}_${set.key}';

  void _applyPortraitTransform(ChatPortraitSet set, Map<String, String?> prefs) {
    final defaults = ChatPortraitTransform.defaultsFor(set);
    final legacyScale = set == ChatPortraitSet.smallWhale
        ? prefs['chat_portrait_scale']
        : null;
    final legacyX = set == ChatPortraitSet.smallWhale
        ? prefs['chat_portrait_offset_x']
        : null;
    final legacyY = set == ChatPortraitSet.smallWhale
        ? prefs['chat_portrait_offset_y']
        : null;
    _portraitScale = (double.tryParse(
              prefs[_portraitSettingKey('scale', set)] ??
                  legacyScale ??
                  '',
            ) ??
            defaults.scale)
        .clamp(0.85, 1.80)
        .toDouble();
    _portraitOffset = Offset(
      (double.tryParse(
                prefs[_portraitSettingKey('offset_x', set)] ??
                    legacyX ??
                    '',
              ) ??
              defaults.offset.dx)
          .clamp(-0.45, 0.45)
          .toDouble(),
      (double.tryParse(
                prefs[_portraitSettingKey('offset_y', set)] ??
                    legacyY ??
                    '',
              ) ??
              defaults.offset.dy)
          .clamp(-0.35, 0.35)
          .toDouble(),
    );
  }

  Future<void> _selectPortraitSet(ChatPortraitSet set) async {
    if (set == _portraitSet) return;
    final revision = ++_visualSettingsRevision;
    final prefs = await ChatAppearanceSettings.read(AppDatabase.instance);
    if (!mounted || revision != _visualSettingsRevision) return;
    _applyPortraitTransform(set, prefs);
    setState(() => _portraitSet = set);
    await AppDatabase.instance.setSetting('chat_portrait_set', set.key);
  }

  Future<void> _setVisualSetting(String key, String value) async {
    _visualSettingsRevision++;
    await AppDatabase.instance.setSetting(key, value);
    if (mounted) setState(() {});
  }

  Future<void> _openPortraitTransformEditor() async {
    final result = await Navigator.of(context).push<ChatPortraitTransform>(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => ChatPortraitTransformEditor(
          emotion: _currentEmotion,
          portraitSet: _portraitSet,
          initial: ChatPortraitTransform(
            scale: _portraitScale,
            offset: _portraitOffset,
          ),
          backgroundAsset: _useNightBackground
              ? 'assets/lingchat/background/night.webp'
              : 'assets/lingchat/background/day.webp',
        ),
      ),
    );
    if (result == null || !mounted) return;
    setState(() {
      _portraitScale = result.scale;
      _portraitOffset = result.offset;
    });
    await Future.wait([
      _setVisualSetting(
        _portraitSettingKey('scale', _portraitSet),
        result.scale.toStringAsFixed(4),
      ),
      _setVisualSetting(
        _portraitSettingKey('offset_x', _portraitSet),
        result.offset.dx.toStringAsFixed(4),
      ),
      _setVisualSetting(
        _portraitSettingKey('offset_y', _portraitSet),
        result.offset.dy.toStringAsFixed(4),
      ),
    ]);
  }

  // See assets/lingchat/NOTICE.md for the source and license of the upstream
  // LingChat backgrounds, portraits, and sounds used by the chat stage.
  bool get _useNightBackground {
    if (_backgroundMode == 'night') return true;
    if (_backgroundMode == 'day') return false;
    final hour = DateTime.now().hour;
    return hour < 6 || hour >= 18;
  }

  void _scrollToLatest() => _tailFollower.request();

  bool _onTimelineScroll(ScrollNotification notification) {
    if (notification.depth == 0 && notification is ScrollEndNotification) _scheduleReadCheck();
    if (notification.depth != 0 || _programmaticScroll) return false;
    if (notification is ScrollStartNotification &&
        notification.dragDetails != null) {
      _draggingTimeline = true;
    } else if (notification is ScrollEndNotification && _draggingTimeline) {
      _draggingTimeline = false;
      _scrollToLatest();
    }
    return false;
  }

  bool _onTimelineMetrics(ScrollMetricsNotification notification) {
    if (notification.depth != 0) return false;
    final metrics = notification.metrics;
    final previousViewport = _lastTimelineViewport;
    _lastTimelineViewport = metrics.viewportDimension;
    if (previousViewport != null &&
        previousViewport != metrics.viewportDimension) {
      // The viewport changes each frame during keyboard and panel animations.
      // Avoid chasing intermediate scroll extents while it is resizing.
      _viewportSettleTimer?.cancel();
      _viewportSettleTimer = Timer(const Duration(milliseconds: 100), () {
        _viewportSettleTimer = null;
        _scrollToLatest();
        _scheduleReadCheck();
      });
    } else if (metrics.extentAfter > .5) {
      _scrollToLatest();
    }
    return false;
  }

  void _finishPanelDrag() {
    if (!_draggingPanel) return;
    _draggingPanel = false;
    _scrollToLatest();
    unawaited(_setVisualSetting(
      'chat_panel_fraction',
      _panelFraction.toStringAsFixed(3),
    ));
  }

  void _anchorTimelineTail() {
    _scrollToLatest();
    _scheduleTailAnchor(_timelineTailKey);
  }

  void _anchorStreamingBody() => _scheduleTailAnchor(_streamingBodyTailKey);

  void _scheduleTailAnchor(GlobalKey target) {
    if (!_mayFollowTimeline) return;
    final scheduled = _pendingTailAnchor != null;
    _pendingTailAnchor = target;
    if (scheduled) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = _pendingTailAnchor;
      _pendingTailAnchor = null;
      if (!_mayFollowTimeline) return;
      final anchor = target?.currentContext;
      if (anchor == null) {
        _scrollToLatest();
        return;
      }
      _programmaticScroll = true;
      unawaited(
        Scrollable.ensureVisible(
          anchor,
          alignment: 1,
          duration: Duration.zero,
        ).whenComplete(() => _programmaticScroll = false),
      );
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appResumed = state == AppLifecycleState.resumed;
    if (!_appResumed) controller.displayTrace.close();
    if (!_appResumed) _wordSlice.hide();
    if (mounted) setState(() {});
    if (!_appResumed) {
      _chatOpenEpoch++;
      unawaited(_caicaiMotion.stop());
    }
    if (_chatVisible &&
        !controller.analyzingImage) {
      unawaited(_refreshPlayfulForm());
      unawaited(_onChatOpened());
      controller.wakePendingGeneration();
      unawaited(() async {
        await CalendarReminderFollowup(AppDatabase.instance).deliverOne();
        if (mounted) await controller.syncExternalMessages();
      }());
    }
  }

  @override
  void dispose() {
    for (final draft in _heldImages?.images ?? const <PreparedImageAttachment>[]) {
      controller.discardPreparedImage(draft).ignore();
    }
    unawaited(_attentionChanges.cancel());
    unawaited(_notificationChanges.cancel());
    _sharedVideoTask.archiveRevision.removeListener(_refreshVideoHistory);
    _sharedVideoTask.cardTime.removeListener(_videoCardChanged);
    _sharedVideoTask.receiptWriter.removeListener(_videoCardChanged);
    _work.dispose();
    _workFocus.dispose();
    _workInput.dispose();
    _observedRoute?.secondaryAnimation?.removeStatusListener(_wordSliceRouteStatus);
    _wordSlice.dispose();
    _chatOpenEpoch++;
    chatRouteObserver.unsubscribe(this);
    WidgetsBinding.instance.removeObserver(this);
    _externalSyncTimer?.cancel();
    _composerToolsOverlay?.remove();
    _composerToolsOverlay = null;
    controller.draftProgress.removeListener(_onDraftProgress);
    controller.removeListener(_onChanged);
    controller.dispose();
    unawaited(_caicaiMotion.stop());
    input.dispose();
    inputFocus.removeListener(_onComposerFocusChanged);
    inputFocus.dispose();
    _viewportSettleTimer?.cancel();
    _tailFollower.dispose();
    scroll.dispose();
    super.dispose();
  }

  void _onComposerFocusChanged() {
    if (_caicaiEnabled && _visualStageEnabled) {
      unawaited(CaicaiLive2DService.setEditorFocused(inputFocus.hasFocus));
    }
  }

  Future<void> _openWorldBookLibrary() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const ReferenceLibraryPage()),
    );
  }

  Future<void> _send() async {
    final text = input.text;
    final sticker = _selectedUserSticker;
    if ((text.trim().isEmpty && sticker == null) || controller.analyzingImage) {
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    if (!mounted || input.text != text) return;
    _followLatest = true;
    input.clear();
    if (mounted) setState(() => _selectedUserSticker = null);
    if (_chatVisible && !controller.generationActive) controller.displayTrace.submit();
    final accepted = await controller.sendText(
      text,
      userStickerPack: sticker?.pack,
      userSticker: sticker?.record,
      singingRequest: sticker == null && defaultTargetPlatform == TargetPlatform.android
          ? SingingRequest.parse(text) : null,
    );
    if (!accepted && mounted) {
      controller.displayTrace.rejected();
      if (input.text.isEmpty) input.text = text;
      setState(() => _selectedUserSticker ??= sticker);
    }
  }

  bool closeComposerToolsIfOpen() {
    if (_composerToolsOverlay == null) return false;
    _closeComposerTools();
    return true;
  }

  void _closeComposerTools() {
    _composerToolsOverlay?.remove();
    _composerToolsOverlay = null;
    if (mounted) setState(() {});
  }

  void _toggleComposerTools() {
    if (_composerToolsOverlay != null) {
      _closeComposerTools();
      return;
    }
    final overlay = Overlay.of(context, rootOverlay: true);
    _composerToolsOverlay = OverlayEntry(
      builder: (overlayContext) {
        final insets = MediaQuery.of(overlayContext);
        final anchor = _composerToolsAnchor.currentContext?.findRenderObject() as RenderBox?;
        final anchorY = anchor?.localToGlobal(Offset.zero).dy ?? insets.size.height - insets.viewInsets.bottom;
        final availableHeight = (anchorY - insets.padding.top - 8).clamp(0.0, insets.size.height).toDouble();
        return Stack(
          children: [
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onTap: _closeComposerTools,
              ),
            ),
            CompositedTransformFollower(
              link: _composerToolsLink,
              targetAnchor: Alignment.topLeft,
              followerAnchor: Alignment.bottomLeft,
              offset: const Offset(0, -8),
              showWhenUnlinked: false,
              child: ChatComposerTools(
                availableHeight: availableHeight,
                deepThinking: controller.deepThinking,
                singingAvailable: defaultTargetPlatform == TargetPlatform.android,
                onSelected: (action) {
                  _closeComposerTools();
                  switch (action) {
                    case ComposerAction.sticker:
                      unawaited(_openStickerPicker());
                    case ComposerAction.image:
                      unawaited(_chooseImageSource());
                    case ComposerAction.singing:
                      unawaited(showSingingRequestPanel(context, onSubmit: (text, request, accepted) {
                        _followLatest = true;
                        return controller.sendText(text, singingRequest: request, onAccepted: accepted);
                      }));
                    case ComposerAction.video:
                      unawaited(showSharedVideo(context, _sharedVideoTask));
                    case ComposerAction.thinking:
                      unawaited(controller.setDeepThinking(!controller.deepThinking));
                  }
                },
              ),
            ),
          ],
        );
      },
    );
    overlay.insert(_composerToolsOverlay!);
    _wordSlice.hide();
    setState(() {});
  }

  Future<void> _openStickerPicker() async {
    final selected = await showGeneralDialog<SelectedUserSticker>(
      context: context,
      barrierDismissible: false,
      barrierColor: Colors.transparent,
      pageBuilder: (context, _, __) => StickerPickerSheet(
        storage: _stickerStorage,
      ),
    );
    if (selected == null || !mounted) return;
    setState(() => _selectedUserSticker = selected);
    inputFocus.requestFocus();
  }

  Future<void> _recoverLostImage() async {
    try {
      final response = await _imagePicker.retrieveLostData();
      if (!mounted || response.isEmpty) return;
      final files = response.files;
      if (files != null && files.isNotEmpty) {
        await _prepareAndConfirmImages(files, source: 'recovered');
      } else if (response.exception != null) {
        _showMessage('没有恢复刚才选择的图片：${response.exception}');
      }
    } catch (exception) {
      if (mounted) _showMessage('恢复图片选择失败：$exception');
    }
  }

  Future<void> _chooseImageSource() async {
    if (_pickingImage ||
        controller.generationActive ||
        controller.savingImage ||
        controller.analyzingImage) {
      return;
    }
    if (!await controller.canStartTurn() || !mounted) return;
    final held = _heldImages;
    if (held != null) {
      await _resumeImages(held);
      return;
    }
    final source = await showModalBottomSheet<ImageSource>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('从相册选择'),
              subtitle: const Text('使用系统图片选择器'),
              onTap: () => Navigator.pop(context, ImageSource.gallery),
            ),
            ListTile(
              leading: const Icon(Icons.photo_camera_outlined),
              title: const Text('拍照'),
              subtitle: const Text('打开系统相机'),
              onTap: () => Navigator.pop(context, ImageSource.camera),
            ),
          ],
        ),
      ),
    );
    if (source == null || !mounted) return;
    setState(() => _pickingImage = true);
    final sourceKey = source == ImageSource.camera ? 'camera' : 'gallery';
    final pickerStarted = DateTime.now();
    await AttachmentPipelineTelemetry.record(
      AppDatabase.instance,
      stage: 'picker',
      outcome: 'started',
      source: sourceKey,
      now: pickerStarted,
    );
    final guardStarted = DateTime.now();
    var pickerOutcomeRecorded = false;
    var guardOutcomeRecorded = false;
    try {
      await AttachmentPipelineTelemetry.record(
        AppDatabase.instance,
        stage: 'overlay_guard',
        outcome: 'started',
        source: sourceKey,
        now: guardStarted,
      );
      await _android.beginSystemPickerOverlayGuard(
        reason: sourceKey == 'camera'
            ? 'flutter_image_picker_camera'
            : 'flutter_image_picker_gallery',
      );
      List<XFile> images = [];
      try {
        if (source == ImageSource.gallery) {
          images = await _imagePicker.pickMultiImage(requestFullMetadata: false);
        } else {
          final image = await _imagePicker.pickImage(source: source, requestFullMetadata: false);
          if (image != null) images = [image];
        }
        await AttachmentPipelineTelemetry.record(
          AppDatabase.instance,
          stage: 'picker',
          outcome: images.isEmpty ? 'cancelled' : 'completed',
          source: sourceKey,
          duration: DateTime.now().difference(pickerStarted),
        );
        pickerOutcomeRecorded = true;
      } catch (error) {
        await AttachmentPipelineTelemetry.record(
          AppDatabase.instance,
          stage: 'picker',
          outcome: 'failed',
          source: sourceKey,
          duration: DateTime.now().difference(pickerStarted),
          error: error,
        );
        pickerOutcomeRecorded = true;
        rethrow;
      } finally {
        try {
          await _android.endSystemPickerOverlayGuard(
            reason: sourceKey == 'camera'
                ? 'flutter_image_picker_camera_returned'
                : 'flutter_image_picker_gallery_returned',
          );
          await AttachmentPipelineTelemetry.record(
            AppDatabase.instance,
            stage: 'overlay_guard',
            outcome: 'completed',
            source: sourceKey,
            duration: DateTime.now().difference(guardStarted),
          );
          guardOutcomeRecorded = true;
        } catch (error) {
          await AttachmentPipelineTelemetry.record(
            AppDatabase.instance,
            stage: 'overlay_guard',
            outcome: 'failed',
            source: sourceKey,
            duration: DateTime.now().difference(guardStarted),
            error: error,
          );
          guardOutcomeRecorded = true;
          rethrow;
        }
      }
      if (images.isNotEmpty && mounted) {
        await _prepareAndConfirmImages(
          images,
          source: sourceKey,
        );
      }
    } catch (exception) {
      if (!pickerOutcomeRecorded) {
        await AttachmentPipelineTelemetry.record(
          AppDatabase.instance,
          stage: 'picker',
          outcome: 'failed',
          source: sourceKey,
          duration: DateTime.now().difference(pickerStarted),
          error: exception,
        );
      }
      if (!guardOutcomeRecorded) {
        await AttachmentPipelineTelemetry.record(
          AppDatabase.instance,
          stage: 'overlay_guard',
          outcome: 'failed',
          source: sourceKey,
          duration: DateTime.now().difference(guardStarted),
          error: exception,
        );
      }
      if (mounted) _showMessage('无法取得图片：$exception');
    } finally {
      if (mounted) setState(() => _pickingImage = false);
    }
  }

  Future<void> _resumeImages(_HeldImages held) async {
    if (!identical(held.images, _heldImages?.images) || _pickingImage) return;
    setState(() { _heldImages = null; _pickingImage = true; });
    try {
      await _prepareAndConfirmImages(const [], source: 'held', held: held);
    } finally {
      if (mounted) setState(() => _pickingImage = false);
    }
  }

  Future<void> _prepareAndConfirmImages(List<XFile> images,
      {required String source, _HeldImages? held}) async {
    final drafts = <PreparedImageAttachment>[...?held?.images];
    final selected = <PreparedImageAttachment>[];
    var caption = held?.caption ?? input.text;
    final inputRevision = held?.revision ?? input.revision;
    var keep = false;
    try {
      for (final image in images) {
        await AttachmentPipelineTelemetry.record(AppDatabase.instance,
          stage: 'prepare', outcome: 'started', source: source);
        late PreparedImageAttachment draft;
        try {
          draft = await controller.prepareImage(sourcePath: image.path,
            source: source, mimeType: image.mimeType);
        } catch (error) {
          await AttachmentPipelineTelemetry.record(AppDatabase.instance,
            stage: 'prepare', outcome: 'failed', source: source, error: error);
          rethrow;
        }
        drafts.add(draft);
        await AttachmentPipelineTelemetry.record(AppDatabase.instance,
          stage: 'prepare', outcome: 'completed', source: source,
          byteSize: draft.byteSize, width: draft.width, height: draft.height);
      }
      selected.addAll(drafts);
      final qwenKey = await controller.secureConfig.readVisionApiKey();
      final qwenConfigured = qwenKey != null && qwenKey.trim().isNotEmpty;
      if (!mounted) return;
      final accepted = await showDialog<ImageVisionRoute>(
        context: context,
        barrierDismissible: false,
        builder: (_) => ChatImageSendDialog(
          selected: selected,
          caption: caption,
          qwenConfigured: qwenConfigured,
          onCaptionChanged: (value) => caption = value,
        ),
      );
      if (accepted == null || !mounted) return;
      var blocked = false;
      final saved = await controller.sendPreparedImages(selected, caption: caption,
          visionRoute: accepted, keepDrafts: true, onTurnBlocked: () => blocked = true);
      if (mounted && blocked) {
        keep = true;
        setState(() => _heldImages = (images: selected, caption: caption, revision: inputRevision));
      } else if (mounted && saved) {
        input.clearSubmitted(inputRevision);
        _showMessage('图片已保存在本机，正在识别并准备回复…');
      }
    } catch (error) {
      if (mounted) _showMessage('图片准备失败：$error');
    } finally {
      for (final draft in drafts) {
        if (!keep || !selected.contains(draft)) {
          await controller.discardPreparedImage(draft);
        }
      }
    }
  }

  Future<void> _openAttachment(MessageAttachment attachment) async {
    final file = await controller.attachmentStorage.fileFor(attachment.originalPath);
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => Dialog.fullscreen(
        child: Scaffold(
          appBar: AppBar(title: const Text('图片')),
          body: InteractiveViewer(
            minScale: 0.8,
            maxScale: 5,
            child: Center(
              child: Image.file(
                file,
                fit: BoxFit.contain,
                errorBuilder: (_, __, ___) => const MissingChatAttachment(),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _confirmDeleteAttachmentMessage(ChatMessage message) async {
    final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('删除图片消息？'),
            content: const Text('这会同时删除本机保存的原图和缩略图。'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('取消'),
              ),
              FilledButton.tonal(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('删除'),
              ),
            ],
          ),
        ) ??
        false;
    if (!confirmed) return;
    final deleted = await controller.deleteAttachmentMessage(message);
    if (mounted && !deleted) _showMessage('没有删除这条图片消息。');
  }

  Future<void> _retryImageVision(ChatMessage message, String attachmentId) async {
    await controller.retryImageVision(message, attachmentId: attachmentId);
  }

  void _showMessage(String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _confirmRegenerateIncompleteReply() async {
    final approved = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('重新生成这条回复？'),
            content: const Text('当前截断文字会被丢弃，并重新调用最终回复模型。它尚未进入上下文或记忆。'),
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
    if (approved) {
      _followLatest = true;
      _anchorTimelineTail();
      await controller.regenerateIncompleteReply();
      _anchorTimelineTail();
    }
  }

  Future<void> _confirmRegenerateLatestReply(ChatMessage message) async {
    final approved = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('重新生成最新回复？'),
            content: const Text('确认后立即删除这条回复，用原来的消息重新生成。'),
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
    if (approved) {
      _followLatest = true;
      _anchorTimelineTail();
      await controller.regenerateLatestReply(message);
      _anchorTimelineTail();
    }
  }

  Future<void> _confirmAcceptIncompleteReply() async {
    final approved = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('回复已截断，仍确认保留？'),
            content: const Text('确认后，当前可见的这段文字会成为正式回复，并按正常流程进入上下文与后续记忆整理。'),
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
    if (approved) await controller.confirmIncompleteReply();
  }

  static Key _timelineItemKey(ChatTimelineItem item) => ValueKey(
    (item.isInterruption, item.interruption?.jobId ?? item.message!.id),
  );

  @override
  Widget build(BuildContext context) {
    final timeline = controller.timelineItems;
    final ids = controller.messages.where((m) => m.isAssistant).map((m) => m.id).toSet();
    _assistantRows.removeWhere((id, _) => !ids.contains(id));
    if (_chatVisible) _scheduleReadCheck();
    final showReceiptDraft = !controller.showGenerationDraft &&
        _sharedVideoTask.receiptWriter.value != null;
    final showDraft = controller.showGenerationDraft || showReceiptDraft;
    final tailIndex = timeline.length + (showDraft ? 1 : 0);
    final indices = <Key,int>{};
    String? latestAssistantId;
    for (final message in controller.messages.reversed) {
      if (message.isAssistant) {
        latestAssistantId = message.id;
        break;
      }
    }
    final visualQForm = _formPresentation.showSmall(
      activeReplyId: controller.localFormReplyId,
      knownMessageIds: _knownMessageIds,
      holdingReply: controller.holdsSmallForm(
        _playfulForm.manualRevision,
        presentingText: _typewriterEnabled &&
            latestAssistantId != null && _animatedMessageId == latestAssistantId,
      ),
    );
    final active = _sharedVideoTask;
    final videos = _savedVideos.visible(
      oldestAt: timeline.firstOrNull?.createdAt.millisecondsSinceEpoch,
      oldestMessageId: controller.messages.firstOrNull?.id,
      pending: active.pending,
      current: active.showCard ? {
        'id': active.id, 'at': active.sharedAt, 'title': active.displayTitle,
        'source': active.isLocal ? 'local' : 'bili', 'number': active.part?.number,
        'part': active.part?.title, 'note': active.sharedNote, 'current': true,
      } : null,
    );
    final videoRows=<int,Map<String,dynamic>>{};
    final messageAt=<int,int>{};
    var v=0, pos=0;
    for(var i=0;i<=timeline.length;i++){
      while(v<videos.length && (i==timeline.length || (videos[v]['at'] as int)<timeline[i].createdAt.millisecondsSinceEpoch)){
        final row=videos[v++];
        videoRows[pos]=row;
        indices[ValueKey('video-${row['id']}')]=pos++;
      }
      if(i<timeline.length){indices[_timelineItemKey(timeline[i])]=pos;messageAt[pos++]=i;}
    }
    if(showDraft){indices[_streamingBubbleKey]=pos;messageAt[pos++]=timeline.length;}
    indices[_timelineTailKey]=pos;messageAt[pos]=tailIndex;
    final timelineList = controller.loading
        ? const Center(child: CircularProgressIndicator())
        : ListView.builder(
            key: _timelineViewport,
            controller: scroll,
            findChildIndexCallback: (key) => indices[key],
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 14),
            itemCount: pos + 1,
            itemBuilder: (context, position) {
              if (videoRows[position] case final row?) {
                return Card(key:ValueKey('video-${row['id']}'),child:ListTile(leading:const Icon(Icons.video_library_outlined),
                  title:Text(row['title'],maxLines:1,overflow:TextOverflow.ellipsis),
                  subtitle:Text('${VideoRecords.sourceLabel(row)}${row['note']=='' ? "" : "\n${row['note']}"}',maxLines:3,overflow:TextOverflow.ellipsis),
                  onTap:()=>row['current']==true ? showSharedVideo(context,active) : openVideoRecord(context,row)));
              }
              final index = messageAt[position]!;
              if (index < timeline.length) {
                final item = timeline[index];
                final previous = index == 0 ? null : timeline[index - 1];
                final showDate = ChatTimestampFormatter.shouldShowDateSeparator(
                  item.createdAt,
                  previous?.createdAt,
                );
                return Column(
                  key: _timelineItemKey(item),
                  children: [
                    if (showDate) _DateSeparator(createdAt: item.createdAt),
                    if (item.isInterruption)
                      _InterruptionMarker(
                        content: item.interruption!.userContent,
                        notice: item.interruption!.notice,
                        toolOutcomes: controller.toolOutcomesForJob(
                          item.interruption!.jobId,
                        ),
                        onReedit: item.interruption!.hasDisplayOnlyUserContent
                            ? () {
                                if (!input.reedit(item.interruption!.userContent)) {
                                  _showMessage('输入框里还有草稿，请先处理后再重新编辑。');
                                  return;
                                }
                                inputFocus.requestFocus();
                              }
                            : null,
                      )
                    else
                      ChatMessageBubble(
                        key: item.message!.isAssistant && ids.contains(item.message!.id)
                            ? _assistantRows.putIfAbsent(item.message!.id, () => GlobalKey())
                            : ValueKey(item.message!.id),
                        message: item.message!,
                        acceptedTurn: controller.acceptedTurn,
                        toolOutcomes: controller.toolOutcomesForMessage(
                          item.message!.id,
                        ),
                        showForeignReplies: _showForeignReplies,
                        selectedLanguage: _selectedLanguage,
                        bubbleOpacity:
                            _visualStageEnabled ? _panelOpacity : 1.0,
                        ttsPhase:
                            controller.ttsPhaseForMessage(item.message!.id),
                        attachmentStorage: controller.attachmentStorage,
                        animateSegments: _typewriterEnabled &&
                            item.message!.id == latestAssistantId &&
                            item.message!.id == _animatedMessageId,
                        typewriterPlaybackReady:
                            GenerationPresentationPolicy
                                .typewriterPlaybackReady(
                          animateRequested: item.message!.id == latestAssistantId &&
                              item.message!.id == _animatedMessageId,
                          chatVisible: _chatVisible,
                          generationActive: controller.generationActive,
                        ),
                        typewriterMs: _typewriterMs,
                        onAnimationProgress: (divider) {
                          if (!mounted || !_chatVisible) return;
                          if (_animatedMessageId == item.message!.id) {
                            controller.displayTrace.tick(_typewriterMs, divider: divider);
                          }
                          if (_followLatest) {
                            _scrollToLatest();
                          }
                        },
                        onAnimationFinished: () {
                          if (!mounted || !_chatVisible || controller.generationActive) return;
                          if (_animatedMessageId == item.message!.id) {
                            setState(() => _animatedMessageId = null);
                            controller.displayTrace.settle();
                            controller.smallFormTextPresented(item.message!.id);
                            unawaited(_markLatestAssistantPresented());
                          }
                        },
                        onEmotionChanged: (emotion) {
                          if (!mounted || !_chatVisible ||
                              emotion.key == _currentEmotion.key) {
                            return;
                          }
                          setState(() {
                            // Typewriter chunks may animate the portrait only.
                            // Do not replace the persisted 19-label header text
                            // with a legacy visual presentation label.
                            _currentEmotion = emotion;
                          });
                        },
                        onOpenAttachment: _openAttachment,
                        onDelete: item.message!.isUser &&
                                item.message!.hasAttachments
                            ? () => _confirmDeleteAttachmentMessage(item.message!)
                            : null,
                        onRetryVision: item.message!.isUser &&
                                item.message!.attachments.any(
                                  (item) => item.visionFailed,
                                )
                            ? (id) => _retryImageVision(item.message!, id)
                            : null,
                        onRegenerate: item.message!.id ==
                                controller.incompleteReplyDraft?.id
                            ? _confirmRegenerateIncompleteReply
                            : item.message!.isAssistant &&
                                    !item.message!.isProactive &&
                                    item.message!.id == latestAssistantId &&
                                    controller.incompleteReplyDraft == null &&
                                    !controller.generationActive
                                ? () => _confirmRegenerateLatestReply(
                                      item.message!,
                                    )
                                : null,
                        onConfirmIncomplete: item.message!.id ==
                                controller.incompleteReplyDraft?.id
                            ? _confirmAcceptIncompleteReply
                            : null,
                        onSpeechAction: item.message!.isAssistant
                            ? () {
                                if (controller.ttsPhaseForMessage(
                                      item.message!.id,
                                    ) !=
                                    TtsPlaybackPhase.idle) {
                                  controller.stopSpeech();
                                } else {
                                  _speakMessageSafely(item.message!);
                                }
                              }
                            : null,
                      ),
                    if (defaultTargetPlatform == TargetPlatform.android &&
                        (item.message?.isUser == true || item.message?.id.startsWith('singing-result.') == true))
                      SingingChatCard(service: SingingService.instance, messageId: item.message!.id),
                    if (!item.isInterruption && (item.message!.proactiveIntent == 'creative_ready' ||
                        controller.toolOutcomesForMessage(item.message!.id).any((o) => o.toolId == 'creative_work.commission')))
                      CreativeCards(chat: controller, messageId: item.message!.id),
                  ],
                );
              }
              if (showDraft && index == timeline.length) {
                if (showReceiptDraft) {
                  return const _AssistantTranscriptSurface(
                    key: _streamingBubbleKey,
                    child: Text(_preparingReply),
                  );
                }
                return ListenableBuilder(
                  key: _streamingBubbleKey,
                  listenable: controller.draftProgress,
                  builder: (_, _) => _StreamingBubble(
                    controller: controller,
                    bodyTailKey: _streamingBodyTailKey,
                  ),
                );
              }
              return SizedBox(key: _timelineTailKey, height: 1);
            },
          );

    return ChatDialogueColorScope(
      option: _dialogueColor,
      child: Column(children: [
        if (_showWork)
          ListenableBuilder(listenable: _work, builder: (_, _) => WorkHeader(
            work: _work, input: _workInput, close: closeWorkPanel, history: _chooseWork,
            create: () {
              _work.clear();
              _workInput.clear();
              _workFocus.requestFocus();
            },
          ))
        else _topBar(context),
        Expanded(child: Stack(fit: StackFit.expand, children: [
          LayoutBuilder(
            builder: (context, constraints) {
              final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
              _caicaiStableHeight = _caicaiViewport.resolve(width: constraints.maxWidth,
                availableHeight: constraints.maxHeight, keyboardInset: keyboardInset);
              final fraction = _visualStageEnabled ? _panelFraction : 1.0;
              final panelHeight = constraints.maxHeight * fraction;
              final alpha = _visualStageEnabled ? _panelOpacity : 1.0;
              return ValueListenableBuilder<Map<String, Object?>?>(
                valueListenable: CaicaiLive2DService.editor,
                builder: (context, edit, _) {
                  final audition = edit?['mode'] == 'speechPreview' && _caicaiEnabled;
                  _wordSlice.schedule(enabled: !singingBackdrop.value && _chatVisible && _visualStageEnabled &&
                      (_observedRoute?.secondaryAnimation?.isDismissed ?? true) &&
                      keyboardInset == 0 && !_showCedarActivityWindow &&
                      !_showWork && _composerToolsOverlay == null && edit == null,
                      fraction: fraction);
                  return Stack(
                key: _wordSlice.areaKey,
                fit: StackFit.expand,
                children: [
                  if (_visualStageEnabled) ...[
                    Positioned(left:0,right:0,top:0,
                      height:_caicaiEnabled ? _caicaiStableHeight : constraints.maxHeight,
                      child:RoomDepthBackground(
                        enabled: _backgroundDepth, strength: _backgroundDepthStrength,
                        active: widget.active && _appResumed && TickerMode.of(context),
                        asset: _useNightBackground
                            ? 'assets/lingchat/background/night.webp'
                            : 'assets/lingchat/background/day.webp',
                        )),
                    Positioned(
                      left: 0, right: 0, top: 0,
                      // Keep AndroidView and its GL buffer full size under the IME.
                      height: _caicaiEnabled ? _caicaiStableHeight : constraints.maxHeight,
                      child: _caicaiEnabled
                          ? CaicaiLive2DStage(qForm: visualQForm, emotion: _currentEmotion.key,
                              idleContext: (controller.generationActive && controller.streamingContent.isEmpty ? 1 : 0)
                                  | (_avatarTired ? 2 : 0) | (_currentEmotion.key == 'happy' ? 4 : 0),
                              // Android pauses GL in hostPause. Focus changes alone must
                              // not make the visible platform view transparent.
                              active: widget.active && TickerMode.of(context),
                              sceneSize: Size(constraints.maxWidth, _caicaiStableHeight!),
                              depthEnabled: _backgroundDepth, depthStrength: _backgroundDepthStrength,
                              backgroundAsset: _useNightBackground
                                  ? 'assets/lingchat/background/night.webp'
                                  : 'assets/lingchat/background/day.webp')
                          : IgnorePointer(
                        child: ChatPortraitStage(
                          emotion: _currentEmotion,
                          qForm: visualQForm,
                          portraitSet: visualQForm
                              ? ChatPortraitSet.smallWhale
                              : _portraitSet,
                          transform: ChatPortraitTransform(
                            scale: _portraitScale,
                            offset: _portraitOffset,
                          ),
                          animationToken: latestAssistantId,
                          showEffect: _emotionAnimationEnabled,
                        ),
                      ),
                    ),
                    if (_caicaiEnabled)
                      Positioned(left: 0, right: 0, top: 0,
                        height: _caicaiStableHeight,
                        child: ChatEmotionEffectLayer(
                          emotion: _currentEmotion, replyId: latestAssistantId,
                          enabled: _emotionAnimationEnabled,
                          active: widget.active && _appResumed && TickerMode.of(context),
                          generating: controller.generationActive,
                          qForm: visualQForm)),
                    Positioned(
                      top: 10,
                      right: 10,
                      child: PlayfulHeatGauge(
                        key: _wordSlice.gaugeKey,
                        heat: _playfulForm.heat,
                        qForm: visualQForm,
                        locked: _playfulForm.locked,
                        onSelected: _onPlayfulFormAction,
                      ),
                    ),
                  ],
                  if (!_showWork) Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    height: panelHeight,
                    child: Offstage(offstage: audition || (singingBackdrop.value && _visualStageEnabled), child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: _visualStageEnabled
                            ? const BorderRadius.vertical(top: Radius.circular(24))
                            : BorderRadius.zero,
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          stops: const [0, .55, 1],
                          colors: [
                            const Color(0xff191726).withValues(alpha: alpha),
                            const Color(0xff161421).withValues(alpha: alpha + .15 * (1 - alpha)),
                            const Color(0xff15131f).withValues(alpha: alpha + .52 * (1 - alpha)),
                          ],
                        ),
                        border: Border.all(color: const Color(0x22e3d9ff), width: .75),
                      ),
                      child: ChatPanelBody(
                        panelHeight: panelHeight,
                        showGrip: _visualStageEnabled,
                        composer: _composer,
                        timeline: NotificationListener<ScrollNotification>(
                              onNotification: _onTimelineScroll,
                              child: NotificationListener<UserScrollNotification>(
                                onNotification: _onUserScroll,
                                child: NotificationListener<ScrollMetricsNotification>(
                                  onNotification: _onTimelineMetrics,
                                  child: Opacity(opacity: _wordSlicePlaying ? 0 : 1,
                                    child: KeyedSubtree(key: _wordSlice.timelineKey, child: timelineList)),
                                ),
                              ),
                            ),
                        notices: [
                          if (_heldImages case final held?)
                            TextButton.icon(
                              icon: const Icon(Icons.photo_library_outlined, size: 18),
                              onPressed: () => _resumeImages(held),
                              label: Text('已保留 ${held.images.length} 张图片和附言，点此核对'),
                            ),
                          for (final (index, draft) in _notificationDrafts.indexed)
                            TextButton.icon(
                              icon: const Icon(Icons.mark_chat_unread_outlined, size: 18),
                              onPressed: () => _reviewNotificationReply(draft),
                              label: Text(_notificationDrafts.length == 1
                                  ? '有一条通知回复未发出，点此核对'
                                  : '核对未发出的通知回复 ${index + 1}/${_notificationDrafts.length}'),
                            ),
                          if (controller.error case final error?)
                            _chatNotice(context, error, onDismiss: controller.dismissError, error: true),
                          if (controller.temporaryHint case final hint?)
                            Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                              child: Text(hint, style: Theme.of(context).textTheme.bodySmall),
                            ),
                          if (controller.visionFallbackNotice case final notice?)
                            _chatNotice(
                              context,
                              notice,
                              onDismiss: controller.dismissVisionFallbackNotice,
                            ),
                          if (controller.notice case final notice?)
                            _chatNotice(
                              context,
                              notice,
                              onDismiss: controller.dismissNotice,
                            ),
                        ],
                      ),
                    )),
                  ),
                  if (_visualStageEnabled && !_showWork && !singingBackdrop.value && !audition)
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: panelHeight - ChatPanelGrip.inset,
                      child: Center(
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onVerticalDragStart: (_) {
                            _visualSettingsRevision++;
                            _draggingPanel = true;
                          },
                          onVerticalDragUpdate: (details) {
                            final next = (_panelFraction -
                                    details.delta.dy / constraints.maxHeight)
                                .clamp(0.42, 0.94)
                                .toDouble();
                            setState(() => _panelFraction = next);
                          },
                          onVerticalDragEnd: (_) => _finishPanelDrag(),
                          onVerticalDragCancel: _finishPanelDrag,
                          child: const ChatPanelGrip(),
                        ),
                      ),
                    ),
                  if (!_showWork && edit == null)
                    Positioned(
                      top: 5,
                      left: 14,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          SharedVideoProgress(task: _sharedVideoTask),
                          if (defaultTargetPlatform == TargetPlatform.android)
                            SingingProgress(service: SingingService.instance),
                        ],
                      ),
                    ),
                  if (_showCedarActivityWindow)
                    CedarToyActivityWindow(
                      onClose: () =>
                          setState(() => _showCedarActivityWindow = false),
                    ),
                  if (audition)
                    Positioned.fill(child: DeepseekSpeechPreview(key: ObjectKey(edit),
                      visible: _chatVisible && !singingBackdrop.value && !_showWork))
                  else if (edit != null && _caicaiEnabled)
                    Positioned.fill(child: CaicaiStageEditor(
                      key: ValueKey(edit), mode: edit['mode']! as String,
                      initial: edit['state']! as Map<Object?, Object?>)),
                ],
              );
                },
              );
            },
          ),
        if (_showWork) Positioned.fill(child:Offstage(offstage: singingBackdrop.value,child:ListenableBuilder(listenable:_work,builder:(_,_) =>
          WorkPanel(key: ObjectKey(_work),work:_work,input:_workInput,focus:_workFocus,onSend:(){
              final text=_workInput.text.trim();
              if (_work.running) {
                if (text.isNotEmpty && _work.canSupplement) {
                  _work.supplement(text);
                  _workInput.clear();
                }
                return;
              }
              if(text.isEmpty && _work.imageName == null || _work.busy)return;
              _workInput.clear();
              unawaited(_work.send(text));
            })))),
        if (widget.active && _appResumed && _orbEnabled)
          Positioned.fill(child:ListenableBuilder(listenable:_work,builder:(_,_) =>
            Padding(padding: const EdgeInsets.symmetric(horizontal: 6), child: WorkOrb(phase:_work.phase,open:_showWork,toggle:(){if(!closeWorkPanel())_openWork();})))),
        ])),
      ]),
    );
  }

  Future<void> _speakMessageSafely(ChatMessage message) async {
    try {
      final language = await _refreshLanguage();
      if (language == null) return;
      await controller.speakMessage(message, language: language, rememberLanguage: false);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('语音准备失败：$error')),
      );
    }
  }

  Widget _chatNotice(
    BuildContext context,
    String notice, {
    required VoidCallback onDismiss,
    bool error = false,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isError = error || GenerationPresentationPolicy.isErrorNotice(notice);
    final color = isError ? scheme.error : scheme.onSurfaceVariant;
    return Container(
      width: double.infinity,
      color: isError
          ? scheme.errorContainer.withValues(alpha: 0.18)
          : scheme.surfaceContainerHigh,
      padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
      child: Row(
        children: [
          Icon(
            isError ? Icons.error_outline_rounded : Icons.info_outline_rounded,
            size: 17,
            color: color,
          ),
          const SizedBox(width: 7),
          Expanded(
            child: Text(notice, style: theme.textTheme.bodySmall?.copyWith(color: color)),
          ),
          IconButton(
            tooltip: '关闭提示',
            visualDensity: VisualDensity.compact,
            onPressed: onDismiss,
            icon: const Icon(Icons.close_rounded, size: 18),
          ),
        ],
      ),
    );
  }

  Widget _topLanguageSelector() => SpeechLanguageRail(
    children: [
      for (final language in ChatLanguage.values)
        SpeechLanguageOption(
          language: language,
          selected: _selectedLanguage == language,
          description: (languageName) => '选择$languageName作为后续朗读语言',
          onPressed: () async {
            final edit = ++_languageEdit;
            await controller.stopSpeech();
            if (!mounted || edit != _languageEdit || !_chatVisible) return;
            _visualSettingsRevision++;
            _languageRead++;
            setState(() => _selectedLanguage = language);
            await AppDatabase.instance.setSetting('tts_language', language.key);
          },
        ),
    ],
  );

  bool _panelOpen = false;
  Future<void> _openQuickPanel() async {
    if (_panelOpen || !mounted) return;
    _panelOpen = true;
    try {
      inputFocus.unfocus(disposition: UnfocusDisposition.scope);
      controller.displayTrace.panelOpening();
      // Use the values already displayed on the stage. Never put the chain
      // of database reads between the tap and the modal barrier.
      if (Theme.of(context).useMaterial3) {
        await _openQuickPanelV2();
      } else {
        await _openQuickPanelClassic();
      }
    } finally {
      _panelOpen = false;
    }
  }

  // Both drawer layouts use the same destination order and real callbacks.
  List<Widget> _commonPanelEntries(
    BuildContext dialogContext,
    BuildContext pageContext,
    Future<String> balance,
  ) => [
    Row(
      children: [
        Container(
          padding: const EdgeInsets.all(2),
          decoration: const BoxDecoration(
            shape: BoxShape.circle, color: Color(0x34d0b8fb),
          ),
          child: const CircleAvatar(
            radius: 21,
            backgroundImage: AssetImage('assets/appearance/chat_avatar.webp'),
          ),
        ),
        const SizedBox(width: 12),
        const Expanded(
          child: Text('Little Whale', maxLines: 1, overflow: TextOverflow.ellipsis,
            style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w700)),
        ),
        IconButton(
          tooltip: '关闭侧栏',
          onPressed: () => Navigator.pop(dialogContext),
          icon: const Icon(Icons.close_rounded, size: 21),
        ),
      ],
    ),
    Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 12),
      child: DefaultTextStyle.merge(
        style: const TextStyle(color: Color(0xffc6bed6), fontSize: 13),
        child: BalanceWithSpend(balance: balance),
      ),
    ),
    if (_relationshipAge != null)
      _RelationshipDaysCard(age: RelationshipAge(
        startedAt: _relationshipAge!.startedAt, now: DateTime.now(),
      )),
    const _QuickPanelHeading('常用'),
    _QuickPanelTile(
      icon: Icons.phone_iphone_rounded,
      title: '查手机',
      subtitle: '相册、浏览器、心情、塔罗、愿望、日记、随笔与日历。',
      onTap: () async {
        Navigator.pop(dialogContext);
        await Navigator.of(pageContext).push(
          MaterialPageRoute(
            builder: (_) => const SimulatedPhonePage(),
          ),
        );
      },
    ),
    _QuickPanelTile(
      icon: Icons.auto_stories_outlined,
      title: '沉浸房间',
      subtitle: '独立长篇场景、真流式输出与房间记忆。',
      onTap: () async {
        Navigator.pop(dialogContext);
        await Navigator.of(pageContext).push(
          MaterialPageRoute(
            builder: (_) => ImmersiveRoomLobbyPage(
              onSelectMainTab: widget.onSelectMainTab,
            ),
          ),
        );
      },
    ),
    _QuickPanelTile(
      icon: Icons.forum_outlined,
      title: '模型对谈',
      subtitle: '打开模型对谈大厅',
      onTap: () async {
        FocusManager.instance.primaryFocus?.unfocus();
        Navigator.pop(dialogContext);
        await Navigator.of(pageContext).push(
          MaterialPageRoute(builder: (_) => const ModelDialogueLobbyPage()),
        );
      },
    ),
    _QuickPanelTile(
      icon: Icons.water_outlined,
      title: '鱼缸岛活动窗',
      subtitle: '查看岛上行程和约定',
      onTap: () async {
        Navigator.pop(dialogContext);
        setState(() => _showCedarActivityWindow = false);
        await Navigator.of(pageContext).push(MaterialPageRoute(
          builder: (_) => const FishbowlPage()));
      },
    ),
    _QuickPanelTile(
      icon: Icons.sports_esports_outlined,
      title: '游戏厅活动窗',
      subtitle: '查看她正在玩的内容，可拖动、缩放或最小化。',
      onTap: () {
        Navigator.pop(dialogContext);
        setState(() => _showCedarActivityWindow = true);
      },
    ),
    _QuickPanelTile(
      icon: Icons.auto_awesome_outlined, title: '作品集', subtitle: '打开小作品，继续一起玩。',
      onTap: () async { Navigator.pop(dialogContext); await Navigator.of(pageContext).push(MaterialPageRoute(builder: (_) => CreativePortfolioPage(chat: controller))); },
    ),
    _QuickPanelTile(
      icon: Icons.mic_none_rounded,
      title: '唱歌记录',
      subtitle: '查看歌曲、制作进度与群点歌',
      onTap: () {
        Navigator.pop(dialogContext);
        Navigator.of(pageContext).push(
          SingingBackdropRoute(builder: (_) => const SingingRecordsPage()),
        );
      },
    ),
    _QuickPanelTile(
      icon: Icons.view_in_ar_rounded,
      title: '小鲸鱼 AR',
      subtitle: '打开小鲸鱼 AR',
      onTap: () async {
        final theme = Theme.of(pageContext);
        final colors = theme.colorScheme;
        Navigator.pop(dialogContext);
        try {
          await const MethodChannel('ai_companion/whale_ar').invokeMethod<void>('open', {
            'surface': theme.scaffoldBackgroundColor.toARGB32(),
            'text': colors.onSurface.toARGB32(),
            'secondaryText': theme.textTheme.bodyMedium!.color!.toARGB32(),
            'primary': colors.primary.toARGB32(), 'onPrimary': colors.onPrimary.toARGB32(),
            'tonal': colors.secondaryContainer.toARGB32(), 'onTonal': colors.onSecondaryContainer.toARGB32(),
          });
        } on PlatformException catch (e) {
          if (pageContext.mounted) {
            ScaffoldMessenger.of(pageContext).showSnackBar(
              SnackBar(content: Text(e.message ?? '暂时无法打开小鲸鱼 AR')),
            );
          }
        }
      },
    ),
    _QuickPanelTile(
      icon: Icons.camera_alt_outlined,
      title: '镜头模式',
      subtitle: '和小鲸鱼一起看眼前的世界。',
      onTap: () async {
        Navigator.pop(dialogContext);
        await Navigator.of(pageContext).push(MaterialPageRoute<void>(
          builder: (_) => LensMenuPage(onSession: controller.setLensOpen),
        ));
      },
    ),
    _QuickPanelTile(
      leading: const WhaleTail(size: 22),
      title: '工作模式',
      subtitle: '打开工作区与任务设置',
      onTap: () {
        Navigator.pop(dialogContext);
        _workSettings();
      },
    ),
  ];

  Future<void> _openQuickPanelClassic() async {
    final balance = DeepSeekBalance.display();
    if (!mounted) return;
    final pageContext = context;
    await showGeneralDialog<void>(
      context: context,
      barrierDismissible: true,
      barrierLabel: '关闭 Little Whale 面板',
      barrierColor: Colors.black54,
      transitionDuration: WhaleMotion.duration(context, 220),
      pageBuilder: (dialogContext, _, __) => StatefulBuilder(
        builder: (context, setPanelState) {
          Future<void> update(String key, String value) async {
            await _setVisualSetting(key, value);
            setPanelState(() {});
          }

          return SafeArea(
            child: Align(
              alignment: Alignment.centerLeft,
              child: Material(
                elevation: 14,
                color: const Color(0xff1a1824),
                borderRadius: const BorderRadius.horizontal(right: Radius.circular(24)),
                clipBehavior: Clip.antiAlias,
                child: SizedBox(
                  width: (MediaQuery.sizeOf(context).width * 0.84)
                      .clamp(280.0, 358.0)
                      .toDouble(),
                  height: double.infinity,
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(18, 18, 18, 28),
                    children: [
                      ..._commonPanelEntries(dialogContext, pageContext, balance),
                      const SizedBox(height: 14),
                      DropdownButtonFormField<ProactiveFrequencyMode>(
                        value: _proactiveFrequency,
                        decoration: const InputDecoration(
                          labelText: '主动频率',
                          border: OutlineInputBorder(),
                          helperText: '这是成功送达上限；她仍会按自己的欲望和时机决定。',
                          helperMaxLines: 2,
                        ),
                        items: ProactiveFrequencyMode.values
                            .map(
                              (mode) => DropdownMenuItem(
                                value: mode,
                                child: Text(
                                  '${mode.zhLabel} · 白天${mode.dayLimit} + 夜间2次',
                                ),
                              ),
                            )
                            .toList(growable: false),
                        onChanged: (value) async {
                          if (value == null) return;
                          setState(() => _proactiveFrequency = value);
                          await update(
                            ProactiveFrequencyPolicy.settingKey,
                            value.key,
                          );
                        },
                      ),
                      const SizedBox(height: 6),
                      Text(
                        _proactiveFrequency.description,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                      const Divider(height: 24),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('角色聊天舞台'),
                        subtitle: const Text('只影响 App 内聊天；不改悬浮窗结构。'),
                        value: _visualStageEnabled,
                        onChanged: (value) async {
                          setState(() => _visualStageEnabled = value);
                          await update(
                            'chat_visual_stage_enabled',
                            value ? '1' : '0',
                          );
                        },
                      ),
                      if (_visualStageEnabled && !_caicaiEnabled)
                        DropdownButtonFormField<ChatPortraitSet>(
                          value: _portraitSet,
                          decoration: const InputDecoration(
                            labelText: '立绘套装',
                            border: OutlineInputBorder(),
                          ),
                          items: ChatPortraitSet.values
                              .map(
                                (set) => DropdownMenuItem(
                                  value: set,
                                  child: Text(set.label),
                                ),
                              )
                              .toList(growable: false),
                          onChanged: (value) async {
                            if (value == null) return;
                            await _selectPortraitSet(value);
                            setPanelState(() {});
                          },
                        ),
                      if (_visualStageEnabled && !_caicaiEnabled)
                        const SizedBox(height: 10),
                      if (_visualStageEnabled && !_caicaiEnabled)
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: const Icon(Icons.zoom_out_map_rounded),
                          title: const Text('自定义立绘'),
                          subtitle: Text(
                            '${_portraitSet.label} · 当前 ${(100 * _portraitScale).round()}% · 独立保存位置',
                          ),
                          trailing: const Icon(Icons.chevron_right_rounded),
                          onTap: () async {
                            Navigator.pop(dialogContext);
                            await _openPortraitTransformEditor();
                          },
                        ),
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.delete_sweep_outlined),
                        title: const Text('Live2D 设置'),
                        subtitle: const Text(
                          '模型导入、表情动作、Jev 与模型管理。',
                        ),
                        onTap: () async {
                          Navigator.pop(dialogContext);
                          await _openLive2DSettings();
                        },
                      ),
                      DropdownButtonFormField<ProactiveNotificationSound>(
                        value: _notificationSound,
                        decoration: const InputDecoration(
                          labelText: '主动消息提示音',
                          border: OutlineInputBorder(),
                        ),
                        items: ProactiveNotificationSound.values
                            .map(
                              (sound) => DropdownMenuItem(
                                value: sound,
                                child: Text(sound.zhLabel),
                              ),
                            )
                            .toList(growable: false),
                        onChanged: (value) async {
                          if (value == null) return;
                          setState(() => _notificationSound = value);
                          await update(
                            'proactive_notification_sound',
                            value.key,
                          );
                        },
                      ),
                      const Padding(
                        padding: EdgeInsets.only(top: 6, bottom: 10),
                        child: Text(
                          '选择后还需要在系统通知管理中允许对应频道的声音和横幅。',
                        ),
                      ),
                      if (_ttsEnabled)
                        DropdownButtonFormField<TtsReadingScope>(
                          value: _ttsReadingScope,
                          decoration: const InputDecoration(
                            labelText: 'TTS 朗读内容',
                            border: OutlineInputBorder(),
                          ),
                          items: TtsReadingScope.values
                              .map(
                                (scope) => DropdownMenuItem(
                                  value: scope,
                                  child: Text(scope.label),
                                ),
                              )
                              .toList(growable: false),
                          onChanged: (value) async {
                            if (value == null) return;
                            setState(() => _ttsReadingScope = value);
                            await update('tts_reading_scope', value.key);
                          },
                        ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('情绪动画'),
                        subtitle: const Text('按本轮情绪显示独立动画，不改变人物动作。'),
                        value: _emotionAnimationEnabled,
                        onChanged: (value) async {
                          setState(() => _emotionAnimationEnabled = value);
                          await update('emotion_animation_enabled', value ? '1' : '0');
                        },
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('显示当前情绪'),
                        subtitle: const Text('在头像旁显示本轮返回的情绪标签。'),
                        value: _showEmotionLabel,
                        onChanged: (value) async {
                          setState(() => _showEmotionLabel = value);
                          await update(
                            'show_emotion_label',
                            value ? '1' : '0',
                          );
                        },
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('情绪短音效'),
                        subtitle: const Text('默认关闭；自动 TTS 开启时不会叠音。'),
                        value: _emotionSoundEnabled,
                        onChanged: (value) async {
                          setState(() => _emotionSoundEnabled = value);
                          await update(
                            'emotion_sound_enabled',
                            value ? '1' : '0',
                          );
                        },
                      ),
                      if (_emotionSoundEnabled)
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(
                            '情绪音效音量 ${(_emotionSoundVolume * 100).round()}%',
                          ),
                          subtitle: Slider(
                            value: _emotionSoundVolume,
                            min: 0,
                            max: 1,
                            divisions: 20,
                            label:
                                '${(_emotionSoundVolume * 100).round()}%',
                            onChanged: (value) {
                              setState(() => _emotionSoundVolume = value);
                              setPanelState(() {});
                            },
                            onChangeEnd: (value) async {
                              await update(
                                'emotion_sound_volume',
                                value.toStringAsFixed(2),
                              );
                            },
                          ),
                        ),
                      const ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text('外语按需生成'),
                        subtitle: Text(
                          '回复只生成中文；首次点击“日”或“EN”时，关闭思考并只生成所选语言，之后复用缓存。',
                        ),
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('显示外语正文'),
                        subtitle: const Text(
                          '只控制界面显示；关闭后仍可选择并播放已保存的日语或英语。',
                        ),
                        value: _showForeignReplies,
                        onChanged: (value) async {
                          setState(() => _showForeignReplies = value);
                          await update(
                            'show_foreign_replies',
                            value ? '1' : '0',
                          );
                        },
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('本地 TTS'),
                        subtitle: const Text('与设置页使用同一开关。'),
                        value: _ttsEnabled,
                        onChanged: (value) async {
                          setState(() => _ttsEnabled = value);
                          await update('tts_enabled', value ? '1' : '0');
                        },
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('逐段打字演出'),
                        subtitle: const Text('主动消息仍保持一个完整气泡。'),
                        value: _typewriterEnabled,
                        onChanged: (value) async {
                          setState(() => _typewriterEnabled = value);
                          await update(
                            'chat_typewriter_enabled',
                            value ? '1' : '0',
                          );
                        },
                      ),
                      if (_visualStageEnabled) ...[
                        const Divider(height: 28),
                        DropdownButtonFormField<String>(
                          value: _backgroundMode,
                          decoration: const InputDecoration(
                            labelText: '聊天背景',
                            border: OutlineInputBorder(),
                          ),
                          items: const [
                            DropdownMenuItem(value: 'auto', child: Text('跟随昼夜')),
                            DropdownMenuItem(value: 'day', child: Text('固定白天')),
                            DropdownMenuItem(value: 'night', child: Text('固定夜晚')),
                          ],
                          onChanged: (value) async {
                            if (value == null) return;
                            setState(() => _backgroundMode = value);
                            await update('chat_background_mode', value);
                          },
                        ),
                        const SizedBox(height: 14),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('立体背景'),
                          subtitle: const Text('倾斜手机，背景整体移动并呈现远近变化。重新开启可校准握持角度；不支持姿态感应时保持静态。'),
                          value: _backgroundDepth,
                          onChanged: (value) async {
                            setState(() => _backgroundDepth = value);
                            setPanelState(() {});
                            await update('chat_background_depth', value ? '1' : '0');
                          },
                        ),
                        if (_backgroundDepth) ...[
                          Text('立体感强度 ${(_backgroundDepthStrength * 100).round()}%'),
                          Slider(
                            value: _backgroundDepthStrength, min: .2, max: 1, divisions: 16,
                            onChanged: (value) {
                              setState(() => _backgroundDepthStrength = value);
                              setPanelState(() {});
                            },
                            onChangeEnd: (value) => update('chat_background_depth_strength', value.toStringAsFixed(2)),
                          ),
                        ],
                        Text('聊天面板透明度 ${(_panelOpacity * 100).round()}%'),
                        Slider(
                          value: _panelOpacity,
                          min: 0.45,
                          max: 0.95,
                          divisions: 10,
                          onChanged: (value) {
                            setState(() => _panelOpacity = value);
                            setPanelState(() {});
                          },
                          onChangeEnd: (value) => update(
                            'chat_panel_opacity',
                            value.toStringAsFixed(2),
                          ),
                        ),
                      ],
                      if (_typewriterEnabled) ...[
                        Text('每字 ${_typewriterMs}ms'),
                        Slider(
                          value: _typewriterMs.toDouble(),
                          min: 24,
                          max: 104,
                          divisions: 10,
                          onChanged: (value) {
                            setState(() => _typewriterMs = value.round());
                            setPanelState(() {});
                          },
                          onChangeEnd: (value) => update(
                            'chat_typewriter_ms',
                            value.round().toString(),
                          ),
                        ),
                      ],
                      const Divider(height: 28),
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.auto_stories_outlined),
                        title: const Text('世界书'),
                        subtitle: const Text('开关或编辑动作、幽默与表达模块。'),
                        onTap: () async {
                          Navigator.pop(dialogContext);
                          await _openWorldBookLibrary();
                        },
                      ),
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.notifications_outlined),
                        title: const Text('通知管理'),
                        subtitle: const Text('提示音与横幅需在系统通知管理中允许。'),
                        onTap: () async {
                          await _android.openCompanionNotificationSettings(
                            soundKey: _notificationSound.key,
                          );
                        },
                      ),
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.tune_rounded),
                        title: const Text('全部设置'),
                        subtitle: const Text('浏览全部功能分类。'),
                        onTap: () {
                          Navigator.pop(dialogContext);
                          widget.onOpenMore?.call();
                        },
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
      transitionBuilder: (context, animation, _, child) => SlideTransition(
        position: Tween<Offset>(
          begin: const Offset(-1, 0),
          end: Offset.zero,
        ).animate(CurvedAnimation(parent: animation, curve: Curves.easeOutCubic)),
        child: child,
      ),
    );
  }

  Future<void> _openLive2DSettings() async {
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => const Live2DSettingsPage()));
    if (mounted) await _loadVisualSettings();
  }

  Future<void> _openQuickPanelV2() async {
    final balance = DeepSeekBalance.display();
    if (!mounted) return;
    final pageContext = context;
    await showGeneralDialog<void>(
      context: context,
      barrierDismissible: true,
      barrierLabel: '关闭 Little Whale 面板',
      barrierColor: Colors.black54,
      transitionDuration: WhaleMotion.duration(context, 220),
      pageBuilder: (dialogContext, _, __) => SafeArea(
        child: Align(
          alignment: Alignment.centerLeft,
          child: Material(
            elevation: 14,
            color: const Color(0xff1a1824),
            borderRadius: const BorderRadius.horizontal(right: Radius.circular(24)),
            clipBehavior: Clip.antiAlias,
            child: SizedBox(
              width: (MediaQuery.sizeOf(dialogContext).width * 0.84)
                  .clamp(280.0, 358.0)
                  .toDouble(),
              height: double.infinity,
              child: ListView(
                padding: const EdgeInsets.fromLTRB(18, 18, 18, 28),
                children: [
                  ..._commonPanelEntries(dialogContext, pageContext, balance),
                  const Divider(height: 12),
                  const _QuickPanelHeading('日常与记忆'),
                  _QuickPanelTile(
                    icon: Icons.monitor_heart_outlined,
                    title: '她现在的状态',
                    subtitle: '只读查看欲望数值与动态表达倾向。',
                    onTap: () async {
                      Navigator.pop(dialogContext);
                      await Navigator.of(pageContext).push(
                        MaterialPageRoute(
                          builder: (_) => const CompanionStateOverviewPage(),
                        ),
                      );
                    },
                  ),
                  _QuickPanelTile(
                    icon: Icons.bookmark_outline_rounded,
                    title: '记住事项',
                    subtitle: '查看和修改希望她记住的日常事实。',
                    onTap: () async {
                      Navigator.pop(dialogContext);
                      await Navigator.of(pageContext).push(
                        MaterialPageRoute(
                          builder: (_) => const RememberedUserFactsPage(),
                        ),
                      );
                    },
                  ),
                  _QuickPanelTile(
                    icon: Icons.calendar_month_outlined,
                    title: '代办提醒',
                    subtitle: '记下日子，或设置到点响铃。',
                    onTap: () async {
                      Navigator.pop(dialogContext);
                      await Navigator.of(pageContext).push(
                        MaterialPageRoute(
                          builder: (_) => const CalendarReminderPage(),
                        ),
                      );
                    },
                  ),
                  _QuickPanelTile(
                    icon: Icons.auto_stories_outlined,
                    title: '世界书',
                    subtitle: '随时开关动作、幽默、性格与表达模块。',
                    onTap: () async {
                      Navigator.pop(dialogContext);
                      await _openWorldBookLibrary();
                    },
                  ),
                  const Divider(height: 12),
                  const _QuickPanelHeading('聊天偏好'),
                  _QuickPanelTile(
                    icon: Icons.notifications_active_outlined,
                    title: '主动联系',
                    subtitle: '频率、弹窗、隐私、提示音与主动语音。',
                    onTap: () async {
                      Navigator.pop(dialogContext);
                      await Navigator.of(pageContext).push(
                        MaterialPageRoute(
                          builder: (_) =>
                              const ProactiveContactSettingsPage(),
                        ),
                      );
                      await _loadVisualSettings();
                    },
                  ),
                  _QuickPanelTile(
                    icon: Icons.wallpaper_rounded,
                    title: '聊天画面',
                    subtitle: '立绘、舞台、背景与聊天框透明度。',
                    onTap: () async {
                      Navigator.pop(dialogContext);
                      await Navigator.of(pageContext).push(
                        MaterialPageRoute(
                          builder: (_) => ChatVisualSettingsPage(
                            onEditPortrait: () async {
                              await _loadVisualSettings();
                              await _openPortraitTransformEditor();
                            },
                          ),
                        ),
                      );
                      await _loadVisualSettings();
                    },
                  ),
                  _QuickPanelTile(
                    icon: Icons.delete_sweep_outlined,
                    title: 'Live2D 设置',
                    subtitle: '模型导入、表情动作、Jev 与模型管理。',
                    onTap: () async {
                      Navigator.pop(dialogContext);
                      await _openLive2DSettings();
                    },
                  ),
                  _QuickPanelTile(
                    icon: Icons.graphic_eq_rounded,
                    title: '语音与情绪',
                    subtitle: '本地 TTS、情绪标签与情绪短音效。',
                    onTap: () async {
                      Navigator.pop(dialogContext);
                      await Navigator.of(pageContext).push(
                        MaterialPageRoute(
                          builder: (_) => const VoiceEmotionSettingsPage(),
                        ),
                      );
                      await _loadVisualSettings();
                    },
                  ),
                  _QuickPanelTile(
                    icon: Icons.text_fields_rounded,
                    title: '文字演出',
                    subtitle: '逐段打字、速度与对白颜色。',
                    onTap: () async {
                      Navigator.pop(dialogContext);
                      await Navigator.of(pageContext).push(
                        MaterialPageRoute(
                          builder: (_) => const TextPerformanceSettingsPage(),
                        ),
                      );
                      await _loadVisualSettings();
                    },
                  ),
                  const Divider(height: 12),
                  _QuickPanelTile(
                    icon: Icons.tune_rounded,
                    title: '全部设置',
                    subtitle: '浏览全部功能分类。',
                    onTap: () {
                      Navigator.pop(dialogContext);
                      widget.onOpenMore?.call();
                    },
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
      transitionBuilder: (context, animation, _, child) => SlideTransition(
        position: Tween<Offset>(
          begin: const Offset(-1, 0),
          end: Offset.zero,
        ).animate(
          CurvedAnimation(parent: animation, curve: Curves.easeOutCubic),
        ),
        child: child,
      ),
    );
  }

  Widget _topBar(BuildContext context) {
    final compact = MediaQuery.sizeOf(context).width < 370;
    return Material(
      color: const Color(0xff1b1926),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: compact ? 9 : 15,
          vertical: 7,
        ),
        child: Row(
          children: [
            Expanded(
              child: Align(
                alignment: Alignment.centerLeft,
                child: InkWell(
                  borderRadius: BorderRadius.circular(999),
                  onTap: _openQuickPanel,
                  child: Padding(
                    padding: const EdgeInsets.only(right: 6, top: 3, bottom: 3),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          padding: const EdgeInsets.all(1.5),
                          decoration: const BoxDecoration(
                            color: Color(0x45d0bafa),
                            shape: BoxShape.circle,
                          ),
                          child: CircleAvatar(
                            radius: compact ? 16 : 19,
                            backgroundImage: const AssetImage(
                              'assets/appearance/chat_avatar.webp',
                            ),
                          ),
                        ),
                        SizedBox(width: compact ? 7 : 10),
                        Flexible(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Little Whale',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: compact ? 14 : 16,
                                  color: Colors.white,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              if (_showEmotionLabel &&
                                  _currentEmotionLabel.isNotEmpty)
                                Text(
                                  _currentEmotionLabel,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 13,
                                    color: Color(0xffd6baf9),
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            _topLanguageSelector(),
            const SizedBox(width: SpeechLanguageRail.toggleSpacing),
            ChatHeaderToggle(
              message: controller.nsfwActive
                  ? '本轮成人规则已开启；点击后下一轮强制关闭'
                  : '本轮成人规则未开启；点击后下一轮强制开启',
              active: controller.nsfwActive,
              onPressed: controller.generationActive || controller.analyzingImage
                  ? null
                  : () => controller.setNsfwActive(!controller.nsfwActive),
              child: const Text('NSFW'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _composer(BuildContext context, int lines) {
    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0x00171520), Color(0x97171520)],
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              CompositedTransformTarget(
                key: _composerToolsAnchor,
                link: _composerToolsLink,
                child: IconButton.filledTonal(
                  onPressed:
                      controller.generationActive ||
                          controller.savingImage ||
                          controller.analyzingImage ||
                          _pickingImage
                      ? null
                      : _toggleComposerTools,
                  tooltip: controller.deepThinking ? '深度思考已开启' : '表情包、图片与工具',
                  style: IconButton.styleFrom(
                    minimumSize: const Size.square(44),
                    backgroundColor: const Color(0xff312c40),
                    foregroundColor: controller.deepThinking
                        ? thinkingColor
                        : const Color(0xffdfd3f8),
                  ),
                  icon: _pickingImage || controller.savingImage
                      ? const SizedBox.square(
                          dimension: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : AnimatedRotation(
                          turns: _composerToolsOverlay == null ? 0 : .125,
                          curve: Curves.easeOutCubic,
                          duration: WhaleMotion.duration(context, 170),
                          child: const Icon(Icons.add_rounded),
                        ),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: TextField(
                  key: _wordSlice.composerKey,
                  controller: input,
                  focusNode: inputFocus,
                  minLines: 1,
                  maxLines: lines,
                  style: const TextStyle(color: Colors.white),
                  textInputAction: TextInputAction.newline,
                  decoration: InputDecoration(
                    hintText: '和她说点什么…',
                    hintStyle: const TextStyle(
                      fontSize: 15,
                      color: Color(0xffbcb4cb),
                    ),
                    filled: true,
                    fillColor: const Color(0x1bd6c5ff),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                    border: const OutlineInputBorder(
                      borderRadius: BorderRadius.all(Radius.circular(23)),
                    ),
                    enabledBorder: const OutlineInputBorder(
                      borderRadius: BorderRadius.all(Radius.circular(23)),
                      borderSide: BorderSide(color: Color(0x25e3d7ff)),
                    ),
                    focusedBorder: const OutlineInputBorder(
                      borderRadius: BorderRadius.all(Radius.circular(23)),
                      borderSide: BorderSide(
                        color: Color(0xffb799ec),
                        width: 1.25,
                      ),
                    ),
                    isDense: true,
                    prefixIconConstraints: const BoxConstraints(
                      minWidth: 0,
                      minHeight: 0,
                    ),
                    prefixIcon: _selectedUserSticker == null
                        ? null
                        : Padding(
                            padding: const EdgeInsets.fromLTRB(8, 4, 7, 4),
                            child: SizedBox.square(
                              dimension: 42,
                              child: Stack(
                                clipBehavior: Clip.none,
                                children: [
                                  Positioned.fill(
                                    child: ClipRRect(
                                      borderRadius: BorderRadius.circular(7),
                                      child: Image.file(
                                        _selectedUserSticker!.file,
                                        fit: BoxFit.contain,
                                        errorBuilder: (_, __, ___) =>
                                            const Icon(
                                              Icons.broken_image_outlined,
                                            ),
                                      ),
                                    ),
                                  ),
                                  Positioned(
                                    right: -7,
                                    top: -7,
                                    child: GestureDetector(
                                      onTap: () => setState(
                                        () => _selectedUserSticker = null,
                                      ),
                                      child: Container(
                                        width: 19,
                                        height: 19,
                                        decoration: BoxDecoration(
                                          color: Theme.of(
                                            context,
                                          ).colorScheme.error,
                                          shape: BoxShape.circle,
                                        ),
                                        alignment: Alignment.center,
                                        child: const Icon(
                                          Icons.close_rounded,
                                          size: 14,
                                          color: Colors.white,
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              _ComposerPress(
                child: IconButton.filled(
                  style: IconButton.styleFrom(
                    minimumSize: const Size.square(44),
                    backgroundColor: const Color(0xffceaffd),
                    foregroundColor: const Color(0xff392450),
                  ),
                  onPressed: controller.generationActive
                      ? (controller.cancellingGeneration
                            ? null
                            : controller.cancelCurrentGeneration)
                      : controller.analyzingImage
                      ? null
                      : _send,
                  tooltip: controller.generationActive ? '停止这轮回复' : '发送',
                  icon: controller.generationActive
                      ? const Icon(Icons.stop_rounded)
                      : const Icon(Icons.send_rounded, size: 21),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The IME and drag handle can leave less height than a long error banner.
/// Lay out the editor first, then bound the notices by the actual remainder.
/// Keep the timeline in a stable slot when a notice appears or disappears.
class ChatPanelBody extends StatelessWidget {
  const ChatPanelBody({
    super.key,
    required this.panelHeight,
    required this.showGrip,
    required this.timeline,
    required this.notices,
    required this.composer,
  });

  final double panelHeight;
  final bool showGrip;
  final Widget timeline;
  final List<Widget> notices;
  final Widget Function(BuildContext, int) composer;

  @override
  Widget build(BuildContext context) {
    final top = showGrip && panelHeight > 170 ? 16.0 : 0.0;
    final available = panelHeight - top;
    final lineHeight = MediaQuery.textScalerOf(context).scale(16) * 1.5;
    final reserved = 56 + MediaQuery.paddingOf(context).bottom +
        (notices.isEmpty ? 0 : 64);
    final lines = ((available - reserved) / lineHeight)
        .floor()
        .clamp(1, 5)
        .toInt();
    return Column(
      children: [
        SizedBox(height: top),
        Expanded(
          child: LayoutBuilder(
            builder: (context, bounds) {
              final limit = bounds.maxHeight;
              return Column(
                children: [
                  Expanded(child: timeline),
                  if (notices.isNotEmpty)
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: limit < 84 ? limit : limit * .62,
                      ),
                      child: SingleChildScrollView(
                        primary: false,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: notices,
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
        ConstrainedBox(
          constraints: BoxConstraints(maxHeight: available),
          child: composer(context, lines),
        ),
      ],
    );
  }
}

class _ComposerPress extends StatefulWidget {
  const _ComposerPress({required this.child});
  final Widget child;

  @override
  State<_ComposerPress> createState() => _ComposerPressState();
}

class _ComposerPressState extends State<_ComposerPress> {
  bool _pressed = false;

  void _setPressed(bool value) {
    if (_pressed != value) setState(() => _pressed = value);
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: (_) => _setPressed(true),
    onPointerUp: (_) => _setPressed(false),
    onPointerCancel: (_) => _setPressed(false),
    child: AnimatedScale(
      scale: _pressed && WhaleMotion.enabled(context) ? .93 : 1,
      duration: WhaleMotion.duration(context, _pressed ? 80 : 160),
      curve: Curves.easeOut,
      child: widget.child,
    ),
  );
}

class _DateSeparator extends StatelessWidget {
  const _DateSeparator({required this.createdAt});

  final DateTime createdAt;

  @override
  Widget build(BuildContext context) {
    return Padding(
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
}

class _InterruptionMarker extends StatelessWidget {
  const _InterruptionMarker({
    required this.content,
    required this.notice,
    required this.toolOutcomes,
    this.onReedit,
  });

  final String content;
  final String notice;
  final List<AgentToolOutcomeRecord> toolOutcomes;
  final VoidCallback? onReedit;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (content.trim().isNotEmpty)
          Align(
            alignment: Alignment.centerRight,
            child: Container(
              constraints: const BoxConstraints(maxWidth: 520),
              margin: const EdgeInsets.only(left: 44, bottom: 4),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.primaryContainer,
                borderRadius: BorderRadius.circular(14),
              ),
              child: SelectableText(content),
            ),
          ),
        if (toolOutcomes.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(left: 32, right: 32, bottom: 6),
            child: _ToolActivityHistory(outcomes: toolOutcomes),
          ),
        Padding(
          padding: const EdgeInsets.only(bottom: 7),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                notice,
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
              ),
              if (onReedit != null) ...[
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
            ],
          ),
        ),
      ],
    );
  }
}

class ChatMessageBubble extends StatelessWidget {
  const ChatMessageBubble({
    super.key,
    required this.acceptedTurn,
    required this.message,
    required this.toolOutcomes,
    required this.showForeignReplies,
    required this.selectedLanguage,
    required this.bubbleOpacity,
    required this.ttsPhase,
    required this.attachmentStorage,
    required this.onOpenAttachment,
    required this.animateSegments,
    required this.typewriterPlaybackReady,
    required this.typewriterMs,
    required this.onEmotionChanged,
    required this.onAnimationProgress,
    required this.onAnimationFinished,
    this.onSpeechAction,
    this.onRegenerate,
    this.onConfirmIncomplete,
    this.onDelete,
    this.onRetryVision,
  });
  final int acceptedTurn;
  final ChatMessage message;
  final List<AgentToolOutcomeRecord> toolOutcomes;
  final bool showForeignReplies;
  final ChatLanguage selectedLanguage;
  final double bubbleOpacity;
  final TtsPlaybackPhase ttsPhase;
  final MessageAttachmentStorage attachmentStorage;
  final ValueChanged<MessageAttachment> onOpenAttachment;
  final bool animateSegments;
  final bool typewriterPlaybackReady;
  final int typewriterMs;
  final ValueChanged<ChatEmotionVisual> onEmotionChanged;
  final ValueChanged<bool> onAnimationProgress;
  final VoidCallback onAnimationFinished;
  final VoidCallback? onSpeechAction;
  final VoidCallback? onRegenerate;
  final VoidCallback? onConfirmIncomplete;
  final VoidCallback? onDelete;
  final ValueChanged<String>? onRetryVision;

  Widget _footer(BuildContext context) {
    final actions = <Widget>[
          Text(
            ChatTimestampFormatter.time(message.createdAt),
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  fontSize: 10.5,
                ),
          ),
          if (message.isAssistant && onSpeechAction != null) ...[
            if (onConfirmIncomplete != null)
              TextButton(
                onPressed: onConfirmIncomplete,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  minimumSize: const Size(0, 30),
                  padding: const EdgeInsets.symmetric(horizontal: 5),
                ),
                child: const Text('保留这段回复'),
              ),
            if (onRegenerate != null)
              IconButton(
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                padding: EdgeInsets.zero,
                iconSize: 18,
                tooltip: '重新生成这条回复',
                onPressed: onRegenerate,
                icon: const Icon(Icons.refresh_rounded),
              ),
            SpeechActionButton(
              phase: ttsPhase,
              onPressed: onSpeechAction!,
            ),
          ],
          if (onDelete != null)
            IconButton(
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
              padding: EdgeInsets.zero,
              iconSize: 17,
              tooltip: '删除图片消息',
              onPressed: onDelete,
              icon: const Icon(Icons.delete_outline),
            ),
    ];
    return Row(mainAxisAlignment: MainAxisAlignment.end, children: actions);
  }

  ChatLanguage get _displayLanguage {
    if (!showForeignReplies || selectedLanguage == ChatLanguage.chinese) {
      return ChatLanguage.chinese;
    }
    final variant = message.languageVariants[selectedLanguage];
    return variant != null &&
            MessageLanguageVariantDecoder.isPlausibleVariant(
              variant,
              selectedLanguage,
            )
        ? selectedLanguage
        : ChatLanguage.chinese;
  }

  @override
  Widget build(BuildContext context) {
    final user = message.isUser;
    final color = user
        ? Theme.of(context).colorScheme.primaryContainer
        : Theme.of(context).colorScheme.surfaceContainerHigh;
    final displayLanguage = _displayLanguage;
    final segments = message.segmentsFor(displayLanguage);
    final committedAssistantText = message.isAssistant && segments.isNotEmpty
        ? ChatSegmentCodec.displayText(segments)
        : message.contentFor(displayLanguage);
    // Static projections (including translated replies) have no timer.
    // Acknowledge only the current row, after its first visible frame.
    void finishStaticRow() {
      if (!message.isAssistant || !typewriterPlaybackReady) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted && identical(context.widget, this)) onAnimationFinished();
      });
    }
    if (message.isAssistant &&
        displayLanguage == ChatLanguage.chinese &&
        !message.isProactive &&
        !message.hasAttachments &&
        segments.isNotEmpty) {
      final chunks = ChatVisualResolver.chunks(
        segments,
        emotionKey: message.emotionKey,
      );
      if (!animateSegments || chunks.isEmpty) finishStaticRow();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (message.reasoningContent.trim().isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 5),
              child: ReasoningPanel(
                collapseOnTurn: acceptedTurn,
                reasoning: message.reasoningContent,
                messageId: message.id,
                translationScope: ReasoningTranslationScope.chat,
              ),
            ),
          if (toolOutcomes.isNotEmpty)
            _ToolActivityHistory(outcomes: toolOutcomes),
          _AssistantSegmentSequence(
            key: ValueKey((message.id, message.sourceRevision)),
            chunks: chunks,
            animate: animateSegments,
            playbackReady: typewriterPlaybackReady,
            millisecondsPerCharacter: typewriterMs,
            onEmotionChanged: onEmotionChanged,
            onProgress: onAnimationProgress,
            onFinished: onAnimationFinished,
            footer: _footer(context),
          ),
          IllustrationResultView(source: IllustrationSource.chat, ownerId: message.id, sourceRevision: message.sourceRevision),
        ],
      );
    }

    if (!message.isProactive || !animateSegments || message.content.trim().isEmpty) {
      finishStaticRow();
    }
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (message.isProactive)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text(
              '她 · ${ProactiveIntentKind.fromKey(message.proactiveIntent).zhLabel}',
              style: const TextStyle(color: Colors.white, fontSize: 11),
            ),
          ),
        ChatAttachmentGallery(
          key: ValueKey('attachments-${message.id}'),
          attachments: message.attachments.where((a) => a.isImage).toList(),
          storage: attachmentStorage,
          onOpen: onOpenAttachment,
          statusBuilder: (attachment) => message.isUser &&
                  !attachment.source.startsWith('user_sticker:')
              ? _VisionStatus(attachment: attachment, onRetry: onRetryVision == null
                  ? null : () => onRetryVision!(attachment.id))
              : const SizedBox.shrink(),
        ),
        if (message.isAssistant)
          IllustrationResultView(
            source: message.isProactive ? IllustrationSource.proactive : IllustrationSource.chat,
            ownerId: message.id,
            sourceRevision: message.sourceRevision,
            attachmentVisible: message.attachments.any(
              (a) => a.source.startsWith('assistant_illustration:')),
          ),
        if (message.content.trim().isNotEmpty) ...[
          if (message.hasAttachments) const SizedBox(height: 8),
          if (message.isAssistant)
            if (message.isProactive && animateSegments)
              _SingleBubbleTypewriterText(
                key: ValueKey((message.id, message.sourceRevision, displayLanguage)),
                text: committedAssistantText,
                playbackReady: typewriterPlaybackReady,
                millisecondsPerCharacter: typewriterMs,
                onProgress: onAnimationProgress,
                onFinished: onAnimationFinished,
              )
            else if (displayLanguage == ChatLanguage.chinese)
              WordSliceText(child: ActionTintText(
                text: committedAssistantText,
                style: const TextStyle(height: 1.45),
              ))
            else
              _ForeignMessageProjection(
                language: displayLanguage,
                foreignText: committedAssistantText,
                chineseText: message.content,
              )
          else
            WordSliceText(child: SelectableText(
              message.content,
              style: const TextStyle(color: Colors.white, height: 1.45),
            )),
        ],
        const SizedBox(height: 4),
        _footer(context),
      ],
    );
    if (user) {
      return _UserBubbleSurface(
        color: color,
        opacity: bubbleOpacity,
        child: body,
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (message.reasoningContent.trim().isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 5),
            child: ReasoningPanel(
              collapseOnTurn: acceptedTurn,
              reasoning: message.reasoningContent,
              messageId: message.id,
              translationScope: ReasoningTranslationScope.chat,
            ),
            ),
        if (toolOutcomes.isNotEmpty)
          _ToolActivityHistory(outcomes: toolOutcomes),
        _AssistantTranscriptSurface(child: body),
      ],
    );
  }
}

class _ToolActivityHistory extends StatelessWidget {
  const _ToolActivityHistory({required this.outcomes});

  final List<AgentToolOutcomeRecord> outcomes;

  String _statusLabel(AgentToolStatus status) => switch (status) {
        AgentToolStatus.succeeded => '成功',
        AgentToolStatus.noResult => '没有找到结果',
        AgentToolStatus.failed => '失败',
        AgentToolStatus.blocked => '未获准执行',
        AgentToolStatus.stopped => '已停止',
        AgentToolStatus.running => '进行中',
        AgentToolStatus.requested => '等待执行',
      };

  IconData _statusIcon(AgentToolStatus status) => switch (status) {
        AgentToolStatus.succeeded => Icons.check_circle_outline,
        AgentToolStatus.noResult => Icons.search_off_outlined,
        AgentToolStatus.failed => Icons.error_outline,
        AgentToolStatus.blocked => Icons.lock_outline,
        AgentToolStatus.stopped => Icons.stop_circle,
        AgentToolStatus.running => Icons.autorenew,
        AgentToolStatus.requested => Icons.schedule,
      };

  String _duration(Duration value) {
    if (value.inMilliseconds < 1000) return '${value.inMilliseconds} ms';
    return '${(value.inMilliseconds / 1000).toStringAsFixed(1)} 秒';
  }

  @override
  Widget build(BuildContext context) {
    bool webFault(AgentToolOutcomeRecord item) => item.toolId.startsWith('public_web.') &&
        (item.status == AgentToolStatus.failed || item.displayText.startsWith('联网异常 · '));
    final hasWebFault = outcomes.any(webFault);
    final allSucceeded = outcomes.every(
      (item) => item.status == AgentToolStatus.succeeded,
    );
    final anyStopped = outcomes.any(
      (item) => item.status == AgentToolStatus.stopped,
    );
    final summary = hasWebFault
        ? allSucceeded ? '联网出现异常，已取得可用资料' : '联网出现异常，展开查看详情'
        : allSucceeded
        ? '全部成功'
        : anyStopped
            ? '包含已停止操作'
            : '包含未完成操作';
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 3, 4, 6),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: colors.surfaceContainerHighest.withValues(alpha: 0.16),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: colors.outlineVariant.withValues(alpha: 0.35)),
        ),
        child: ExpansionTile(
          initiallyExpanded: false,
          dense: true,
          visualDensity: VisualDensity.compact,
          leading: const Icon(Icons.build_circle_outlined, size: 18),
          title: Text('工具活动 · ${outcomes.length} 项'),
          subtitle: Text(summary, style: hasWebFault ? TextStyle(color: colors.error) : null),
          children: [
            for (final outcome in outcomes)
              ListTile(
                dense: true,
                visualDensity: VisualDensity.compact,
                leading: Icon(webFault(outcome) ? Icons.warning_amber_rounded : _statusIcon(outcome.status),
                    color: webFault(outcome) ? colors.error : null, size: 18),
                title: Text(
                  AgentToolRegistry.byId(outcome.toolId)?.title ?? '本地工具',
                ),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${_statusLabel(outcome.status)}'
                      '${outcome.resultCount > 0 ? ' · ${outcome.resultCount} 项结果' : ''}'
                      ' · ${_duration(outcome.duration)}'
                      ' · ${ChatTimestampFormatter.time(outcome.startedAt)}'
                      '${outcome.sourceDeviceLabel.trim().isEmpty ? '' : ' · ${outcome.sourceDeviceLabel}'}',
                    ),
                    if (outcome.displayText.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      SelectableText(outcome.displayText,
                          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: webFault(outcome) ? colors.error : null,
                          )),
                    ],
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _SingleBubbleTypewriterText extends StatefulWidget {
  const _SingleBubbleTypewriterText({
    super.key,
    required this.text,
    required this.playbackReady,
    required this.millisecondsPerCharacter,
    required this.onProgress,
    required this.onFinished,
  });

  final String text;
  final bool playbackReady;
  final int millisecondsPerCharacter;
  final ValueChanged<bool> onProgress;
  final VoidCallback onFinished;

  @override
  State<_SingleBubbleTypewriterText> createState() =>
      _SingleBubbleTypewriterTextState();
}

class _SingleBubbleTypewriterTextState
    extends State<_SingleBubbleTypewriterText> {
  Timer? _timer;
  int _visibleCharacters = 0;
  bool _started = false;

  @override
  void initState() {
    super.initState();
    if (widget.playbackReady) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _start());
    }
  }

  @override
  void didUpdateWidget(covariant _SingleBubbleTypewriterText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.playbackReady) {
      _timer?.cancel();
      _started = false;
    } else if (!oldWidget.playbackReady && widget.playbackReady && !_started) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _start());
    }
  }

  void _start() {
    if (!mounted || !widget.playbackReady || _started) return;
    _started = true;
    final length = widget.text.runes.length;
    if (_visibleCharacters >= length) {
      widget.onFinished();
      return;
    }
    _timer = Timer.periodic(
      Duration(milliseconds: widget.millisecondsPerCharacter),
      (timer) {
        if (!mounted) {
          timer.cancel();
          return;
        }
        setState(() => _visibleCharacters++);
        widget.onProgress(false);
        if (_visibleCharacters >= length) {
          timer.cancel();
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && widget.playbackReady) widget.onFinished();
          });
        }
      },
    );
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final visible = String.fromCharCodes(
      widget.text.runes.take(_visibleCharacters),
    );
    return WordSliceText(child: ActionTintText(
      text: visible,
      style: const TextStyle(height: 1.45),
    ));
  }
}

class _AssistantSegmentSequence extends StatefulWidget {
  const _AssistantSegmentSequence({
    super.key,
    required this.chunks,
    required this.animate,
    required this.playbackReady,
    required this.millisecondsPerCharacter,
    required this.onEmotionChanged,
    required this.onProgress,
    required this.onFinished,
    required this.footer,
  });

  final List<ChatVisualChunk> chunks;
  final bool animate;
  final bool playbackReady;
  final int millisecondsPerCharacter;
  final ValueChanged<ChatEmotionVisual> onEmotionChanged;
  final ValueChanged<bool> onProgress;
  final VoidCallback onFinished;
  final Widget footer;

  @override
  State<_AssistantSegmentSequence> createState() =>
      _AssistantSegmentSequenceState();
}

class _AssistantSegmentSequenceState
    extends State<_AssistantSegmentSequence> {
  Timer? _timer;
  int _completedChunks = 0;
  int _currentCharacters = 0;
  bool _started = false;

  @override
  void initState() {
    super.initState();
    if (widget.animate && widget.playbackReady && widget.chunks.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _startChunk(0));
    } else if (!widget.animate) {
      _completedChunks = widget.chunks.length;
    }
  }

  @override
  void didUpdateWidget(covariant _AssistantSegmentSequence oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animate && !widget.animate) {
      _timer?.cancel();
      _completedChunks = widget.chunks.length;
      _currentCharacters = 0;
    } else if (widget.animate && !widget.playbackReady) {
      _timer?.cancel();
      _started = false;
    } else if (widget.animate && !oldWidget.playbackReady && widget.playbackReady &&
        !_started && widget.chunks.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _startChunk(_completedChunks));
    }
  }

  void _startChunk(int index) {
    if (!mounted || !widget.animate || !widget.playbackReady) return;
    if (index >= widget.chunks.length) {
      widget.onFinished();
      return;
    }
    _started = true;
    final chunk = widget.chunks[index];
    widget.onEmotionChanged(chunk.emotion);
    final length = chunk.displayText.runes.length;
    if (length == 0) {
      _finishChunk(index);
      return;
    }
    _timer?.cancel();
    _timer = Timer.periodic(
      Duration(milliseconds: widget.millisecondsPerCharacter),
      (timer) {
        if (!mounted) {
          timer.cancel();
          return;
        }
        setState(() => _currentCharacters++);
        widget.onProgress(false);
        if (_currentCharacters >= length) {
          timer.cancel();
          _finishChunk(index);
        }
      },
    );
  }

  void _finishChunk(int index) {
    if (!mounted) return;
    setState(() {
      _completedChunks = index + 1;
      _currentCharacters = 0;
    });
    widget.onProgress(true);
    if (_completedChunks >= widget.chunks.length) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.animate && widget.playbackReady) widget.onFinished();
      });
      return;
    }
    _timer = Timer(
      const Duration(milliseconds: 180),
      () => _startChunk(_completedChunks),
    );
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final visibleCount = widget.animate
        ? (widget.playbackReady
            ? (_completedChunks +
                (_completedChunks < widget.chunks.length ? 1 : 0))
            : 0)
        : widget.chunks.length;
    return _AssistantTranscriptSurface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var index = 0; index < visibleCount; index++) ...[
            if (index > 0) const _AssistantSegmentDivider(),
            WordSliceText(child: ActionTintText(
              text: _visibleText(index),
              style: const TextStyle(height: 1.45),
            )),
            if (_completedChunks >= widget.chunks.length &&
                index == widget.chunks.length - 1) ...[
              const SizedBox(height: 4),
              widget.footer,
            ],
          ],
        ],
      ),
    );
  }

  String _visibleText(int index) {
    final full = widget.chunks[index].displayText;
    if (!widget.animate || index < _completedChunks) return full;
    return String.fromCharCodes(
      full.runes.take(
        _currentCharacters.clamp(0, full.runes.length).toInt(),
      ),
    );
  }
}

class _AssistantTranscriptSurface extends StatelessWidget {
  const _AssistantTranscriptSurface({
    super.key,
    required this.child,
  });

  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
        width: double.infinity,
        margin: const EdgeInsets.symmetric(vertical: 5, horizontal: 5),
        padding: const EdgeInsets.fromLTRB(13, 5, 3, 5),
        decoration: BoxDecoration(
          border: Border(
            left: BorderSide(
              color: purple.withValues(alpha: 0.82),
              width: 2,
            ),
          ),
        ),
        child: DefaultTextStyle.merge(
          style: const TextStyle(color: Colors.white),
          child: child,
        ),
      );
}

class _AssistantSegmentDivider extends StatelessWidget {
  const _AssistantSegmentDivider();

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Container(
          width: double.infinity,
          height: 1,
          color: purple.withValues(alpha: 0.24),
        ),
      );
}

class _UserBubbleSurface extends StatelessWidget {
  const _UserBubbleSurface({
    required this.color,
    required this.child,
    this.opacity = 1,
  });

  final Color color;
  final Widget child;
  final double opacity;

  @override
  Widget build(BuildContext context) {
    final bubbleColor = color.withValues(
      alpha: opacity.clamp(0.18, 1).toDouble(),
    );
    const radius = BorderRadius.only(
      topLeft: Radius.circular(17),
      topRight: Radius.circular(17),
      bottomLeft: Radius.circular(17),
      bottomRight: Radius.circular(6),
    );
    return Align(
      alignment: Alignment.centerRight,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.sizeOf(context)
                  .width
                  .clamp(260, 560)
                  .toDouble() *
              0.84,
        ),
        child: IntrinsicWidth(
          child: Container(
            constraints: BoxConstraints(
              maxWidth: MediaQuery.sizeOf(context)
                      .width
                      .clamp(260, 560)
                      .toDouble() *
                  0.84,
            ),
            margin: const EdgeInsets.symmetric(vertical: 5, horizontal: 5),
            padding: const EdgeInsets.symmetric(
              horizontal: 14,
              vertical: 11,
            ),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Color.lerp(bubbleColor, const Color(0xff9776cd).withValues(alpha: bubbleColor.a), .18)!,
                  bubbleColor,
                ],
              ),
              border: Border.all(color: const Color(0x14ffffff)),
              borderRadius: radius,
            ),
            child: child,
          ),
        ),
      ),
    );
  }
}

class _VisionStatus extends StatelessWidget {
  const _VisionStatus({
    required this.attachment,
    this.onRetry,
  });

  final MessageAttachment attachment;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    if (attachment.visionCompleted) {
      return Text(
        '图片已识别',
        style: Theme.of(context).textTheme.labelSmall,
      );
    }
    if (attachment.visionFailed) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(
              '识别失败',
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: Theme.of(context).colorScheme.error,
                  ),
            ),
          ),
          if (onRetry != null)
            TextButton(
              onPressed: onRetry,
              child: const Text('重试'),
            ),
        ],
      );
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        const SizedBox.square(
          dimension: 12,
          child: CircularProgressIndicator(strokeWidth: 1.5),
        ),
        const SizedBox(width: 6),
        Text(
          attachment.visionStatus ==
                  MessageAttachment.visionAnalyzingStatus
              ? '正在识别图片…'
              : '等待识别…',
          style: Theme.of(context).textTheme.labelSmall,
        ),
      ],
    );
  }
}

const _preparingReply = '她正在准备回复…';

class _StreamingBubble extends StatelessWidget {
  const _StreamingBubble({
    super.key,
    required this.controller,
    required this.bodyTailKey,
  });
  final ChatController controller;
  final GlobalKey bodyTailKey;

  @override
  Widget build(BuildContext context) {
    final content = controller.streamingContent;
    final blocks = assistantStreamingTranscriptBlocks(content);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (controller.streamingReasoning.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 5),
            child: ReasoningPanel(
              reasoning: controller.streamingReasoning,
              streaming: !controller.failedReplyAvailable,
            ),
          ),
        if (controller.failedReplyAvailable || controller.showManualReplyControl ||
            controller.agentActivity != null ||
            content.isNotEmpty ||
            (controller.streamingReasoning.isEmpty &&
                controller.agentActivity == null))
          _AssistantTranscriptSurface(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (controller.agentActivity != null)
                  _LiveToolActivityPanel(
                    activities: controller.agentActivities.isEmpty
                        ? <AgentToolActivity>[controller.agentActivity!]
                        : controller.agentActivities,
                    bodyVisible: content.isNotEmpty,
                  ),
                if (content.isNotEmpty) ...[
                  for (var index = 0; index < blocks.length; index++) ...[
                    if (index > 0) const _AssistantSegmentDivider(),
                    WordSliceText(child: ActionTintText(
                      text: blocks[index],
                      style: const TextStyle(height: 1.45),
                    )),
                  ],
                  SizedBox(key: bodyTailKey, height: 1),
                ],
                if (controller.failedReplyAvailable || controller.showManualReplyControl ||
                    (content.isEmpty && controller.streamingReasoning.isEmpty &&
                        controller.agentActivity == null))
                  Row(
                    children: [
                      Flexible(child: Text(controller.failedReplyAvailable
                          ? '这次回复失败。' : controller.recoveringGeneration
                          ? '正在恢复上次中断的回复…' : _preparingReply)),
                      if (controller.failedReplyAvailable) TextButton(
                        onPressed: controller.cancelCurrentGeneration, child: const Text('放弃这次回复')),
                      if (controller.showManualReplyControl) ...[
                        const SizedBox(width: 8),
                        ManualDsReplyButton(
                          replyIdentity: controller.manualReplyIdentity,
                          enabled: controller.canUseDeepSeekForCurrentReply,
                          selected: controller.manualDeepSeekSelected,
                          onConfirmed: (identity) => controller.useDeepSeekForCurrentReply(
                            expectedReplyIdentity: identity),
                        ),
                      ],
                    ],
                  ),
                if (controller.activeGenerationTtsPhase !=
                    TtsPlaybackPhase.idle)
                  Align(
                    alignment: Alignment.centerRight,
                    child: SpeechActionButton(
                      phase: controller.activeGenerationTtsPhase,
                      onPressed: controller.stopSpeech,
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

class _LiveToolActivityPanel extends StatelessWidget {
  const _LiveToolActivityPanel({
    required this.activities,
    required this.bodyVisible,
  });

  final List<AgentToolActivity> activities;
  final bool bodyVisible;

  @override
  Widget build(BuildContext context) {
    return Theme(
      data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surfaceContainerHighest
              .withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: Theme.of(context).colorScheme.outlineVariant
                .withValues(alpha: 0.28),
          ),
        ),
        child: ExpansionTile(
          // Keep the running log open; remount once when body text appears
          // so the summary stays visible without pushing the reply away.
          key: ValueKey(bodyVisible),
          initiallyExpanded: !bodyVisible,
          dense: true,
          visualDensity: VisualDensity.compact,
          tilePadding: const EdgeInsets.symmetric(horizontal: 6),
          childrenPadding: const EdgeInsets.only(left: 8),
          leading:
              const Icon(Icons.build_outlined, size: 16, color: Colors.white),
          title: Text(
            '工具调用 · ${activities.length} 项',
            style: const TextStyle(color: Colors.white, fontSize: 11),
          ),
          children: [
            for (final activity in activities)
              _AgentActivityLine(
                text: activity.text,
                active: activity.active,
              ),
          ],
        ),
      ),
    );
  }
}

class _AgentActivityLine extends StatefulWidget {
  const _AgentActivityLine({
    required this.text,
    required this.active,
  });

  final String text;
  final bool active;

  @override
  State<_AgentActivityLine> createState() => _AgentActivityLineState();
}

class _AgentActivityLineState extends State<_AgentActivityLine>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse;

  @override
  void initState() {
    super.initState();
    _pulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
      lowerBound: 0.48,
      upperBound: 0.84,
    );
  }

  bool _allowPulse = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _allowPulse = WhaleMotion.enabled(context);
    _sync();
  }

  @override
  void didUpdateWidget(covariant _AgentActivityLine oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) _sync();
  }

  void _sync() {
    if (widget.active && _allowPulse) {
      if (!_pulse.isAnimating) _pulse.repeat(reverse: true);
    } else {
      _pulse.stop();
      _pulse.value = 0.72;
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const color = Colors.white;
    return FadeTransition(
      opacity: _pulse,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              widget.active ? Icons.auto_awesome_outlined : Icons.check,
              size: 13,
              color: color,
            ),
            const SizedBox(width: 5),
            Flexible(
              child: Text(
                widget.text,
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: color,
                      fontSize: 11,
                    ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ForeignMessageProjection extends StatelessWidget {
  const _ForeignMessageProjection({
    required this.language,
    required this.foreignText,
    required this.chineseText,
  });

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
          WordSliceText(child: ActionTintText(
            text: foreignText,
            style: const TextStyle(height: 1.48),
          )),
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
          WordSliceText(child: ActionTintText(
            text: chineseText,
            style: TextStyle(
              height: 1.38,
              fontSize: 11.5,
              color: scheme.onSurfaceVariant.withValues(alpha: 0.68),
            ),
          )),
        ],
      ),
    );
  }
}

class _RelationshipDaysCard extends StatelessWidget {
  const _RelationshipDaysCard({required this.age});

  final RelationshipAge age;

  @override
  Widget build(BuildContext context) {
    final start = age.startedAt.toLocal();
    final date =
        '${start.year.toString().padLeft(4, '0')}.'
        '${start.month.toString().padLeft(2, '0')}.'
        '${start.day.toString().padLeft(2, '0')}';
    return RelationshipHorizon(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(15, 15, 10, 15),
        child: FractionallySizedBox(
          alignment: Alignment.centerLeft,
          widthFactor: .58,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text.rich(
                  TextSpan(
                    children: [
                      const TextSpan(text: '认识第 '),
                      TextSpan(
                        text: age.dayNumber.toString(),
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 32,
                          letterSpacing: -.7,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const TextSpan(text: ' 天'),
                    ],
                  ),
                  semanticsLabel: '认识第 ${age.dayNumber} 天',
                  style: const TextStyle(
                    color: Color(0xffefe4ff),
                    fontSize: 15,
                    height: 1.18,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 5),
                Text(
                  '从 $date 开始记录',
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: Color(0xffd5cce6),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _QuickPanelHeading extends StatelessWidget {
  const _QuickPanelHeading(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(4, 14, 4, 3),
    child: Text(
      text,
      style: const TextStyle(
        fontSize: 12,
        color: Color(0xffaea5bf),
        letterSpacing: 1,
        fontWeight: FontWeight.w500,
      ),
    ),
  );
}

class _QuickPanelTile extends StatelessWidget {
  const _QuickPanelTile({
    this.icon,
    this.leading,
    required this.title,
    required this.subtitle,
    required this.onTap,
  }) : assert((icon == null) != (leading == null));

  final IconData? icon;
  final Widget? leading;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: subtitle,
    child: ListTile(
      minTileHeight: 48,
      minVerticalPadding: 6,
      minLeadingWidth: 22,
      horizontalTitleGap: 14,
      contentPadding: const EdgeInsets.symmetric(horizontal: 3),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      leading: leading ?? Icon(icon, size: 21, color: const Color(0xffd4beef)),
      title: Text(
        title,
        style: const TextStyle(
          color: Color(0xffefeaf9),
          fontWeight: FontWeight.w500,
          fontSize: 15,
        ),
      ),
      trailing: const Icon(
        Icons.chevron_right_rounded,
        size: 18,
        color: Color(0xff9086a1),
      ),
      onTap: onTap,
    ),
  );
}
