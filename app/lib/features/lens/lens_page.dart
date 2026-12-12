import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/database/app_database.dart';
import '../../core/database/brain_work_fence.dart';
import '../../core/platform/android_bridge.dart';
import '../../core/tts/tts_playback_queue.dart';
import '../../core/tts/tts_service.dart';
import 'lens_session.dart';
import 'lens_entry.dart';
import '../../widgets/microphone_icon.dart';
import 'lens_voice_button.dart';
import '../../core/tts/speech_action_button.dart';

class LensMenuPage extends StatelessWidget {
  const LensMenuPage({super.key, required this.onSession});
  final ValueChanged<bool> onSession;

  @override
  Widget build(BuildContext context) {
    return LensEntry(onStart: (travel) async {
      onSession(true);
      try {
        await Navigator.push<void>(context, MaterialPageRoute(builder: (_) => LensPage(travel: travel)));
      } finally { onSession(false); }
    });
  }
}

class LensPage extends StatefulWidget {
  const LensPage({super.key, required this.travel});
  final bool travel;
  @override
  State<LensPage> createState() => _LensPageState();
}

class _LensPageState extends State<LensPage> with WidgetsBindingObserver {
  static const channel = MethodChannel('ai_companion/lens');
  final session = LensSession();
  final input = TextEditingController();
  final inputFocus = FocusNode();
  final draft = TextEditingController();
  final speechState = ValueNotifier<TtsQueueState>(TtsQueueState.idle);
  late final audio = TtsPlaybackQueue(
    service: TtsService(),
    onStateChanged: (value) {
      if (mounted && !disposing) speechState.value = value;
    },
  );
  bool disposing = false,
      exiting = false,
      confirming = false,
      typing = false,
      voiceOpen = false,
      micReady = false,
      held = false,
      switching = false;
  int voiceVersion = 0, cardVersion = 0;
  double zoom = 1, aspect = 0.75;
  List<double> levels = [1];
  LensTurn? subtitle;
  Timer? subtitleTimer, voiceTimeout;
  final clock = Stopwatch()..start();
  int? view;
  // A confirmation interrupts dialogue but keeps the native camera running.
  int cameraGeneration = 0;
  int epoch = 0, frames = 0, batches = 0, calls = 0, elapsed = 0;
  bool foreground = true, manual = false, granted = false, started = false;
  bool reading = false, userBusy = false, listening = false;
  bool checkingStats = false;
  Duration nextTravel = Duration.zero;
  ({Uint8List frame, Uint8List? sheet, Duration until})? retrySample;
  Timer? timer;
  LensRequest? pending;
  String? status, cameraDetail, cameraError;

  void updateCameraStatus(String? message) {
    if (message == null) return;
    if (message.startsWith('打开摄像头')) cameraDetail = message;
    cameraError = message.startsWith('打开摄像头') || message.startsWith('采集中') ||
        message == '正在打开相机' ? null : message;
  }

  bool get active =>
      mounted && foreground && !manual && granted && started && !switching;
  Future<T?> native<T>(String method, [Map<String, Object> args = const {}]) =>
      channel.invokeMethod<T>(method, {'id': view, ...args});

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(session.memory.bind(AppDatabase.instance));
    foreground =
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    unawaited(AndroidBridge.instance.setImmersiveChatPageVisible(true));
  }

  Future<void> permission() async {
    try {
      granted = await native<bool>('permission') == true;
      if (!mounted) return;
      setState(() => status = granted ? null : '打开相机需要相机权限');
      if (granted) await start();
    } on PlatformException catch (e) {
      if (mounted) setState(() => status = e.message);
    }
  }

  Future<void> start() async {
    final token = cameraGeneration;
    if (!mounted ||
        !foreground ||
        manual ||
        !granted ||
        view == null ||
        started)
      return;
    try {
      final ok = await native<bool>('start') == true;
      if (!mounted || token != cameraGeneration || !ok) return;
      final info = await native<Map<Object?, Object?>>('zoomInfo');
      if (!mounted || token != cameraGeneration) return;
      setState(() {
        started = true;
        cameraError = cameraDetail = null;
        status = null;
        levels = (info?['levels'] as List? ?? [1])
            .cast<num>()
            .map((e) => e.toDouble())
            .toList();
        zoom = (info?['selected'] as num? ?? 1).toDouble();
      });
      nextTravel = clock.elapsed + const Duration(seconds: 2);
      timer?.cancel();
      timer = Timer.periodic(const Duration(seconds: 2), (_) {
        if (switching || confirming) return;
        if (!voiceOpen && !typing &&
            widget.travel &&
            clock.elapsed >= nextTravel &&
            !listening &&
            !userBusy &&
            !reading) {
          unawaited(read(''));
        } else if (!reading && !checkingStats) {
          unawaited(refreshStats());
        }
      });
    } on PlatformException catch (e) {
      if (mounted && token == cameraGeneration) setState(() => status = e.message);
    }
  }

  Future<void> refreshStats() async {
    final token = epoch;
    checkingStats = true;
    try {
      final data = await native<Map<Object?, Object?>>('take', {'stats': true});
      if (!active || token != epoch || data == null) return;
      setState(() {
        frames = data['frames'] as int? ?? frames;
        batches = data['batches'] as int? ?? batches;
        final w = data['width'] as int? ?? 0, h = data['height'] as int? ?? 0;
        if (w > 0 && h > 0) aspect = w / h;
        updateCameraStatus(data['status'] as String?);
      });
    } on PlatformException {
      /* View was detached during the sample. */
    } finally {
      checkingStats = false;
    }
  }

  void interrupt() {
    retrySample = null;
    epoch++;
    pending?.close();
    pending = null;
    reading = false;
    userBusy = false;
    unawaited(audio.stop());
  }

  void pause() {
    cameraGeneration++;
    invalidateRecording();
    switching = false;
    interrupt();
    timer?.cancel();
    started = false;
    if (view != null)
      unawaited(native<void>('pause').catchError((Object _) {}));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final visible = state == AppLifecycleState.resumed;
    if (foreground == visible) return;
    foreground = visible;
    if (visible) {
      unawaited(start());
    } else {
      pause();
    }
    if (mounted) setState(() {});
  }

  Future<void> ask(String text) async {
    final words = text.trim();
    if (!active || words.isEmpty) return;
    interrupt();
    input.clear();
    setState(() => typing = false);
    FocusManager.instance.primaryFocus?.unfocus();
    await read(words);
  }

  void invalidateRecording() {
    recordingPointer = null;
    voiceVersion++;
    held = false;
    listening = false;
    voiceTimeout?.cancel();
    if (view != null)
      unawaited(native<void>('cancelVoice').catchError((Object _) {}));
  }

  void closeVoice() {
    cardVersion++;
    invalidateRecording();
    setState(() {
      voiceOpen = false;
      draft.clear();
    });
  }

  Future<void> openVoice() async {
    if (voiceOpen) {
      closeVoice();
      return;
    }
    if (!active) return;
    interrupt();
    FocusManager.instance.primaryFocus?.unfocus();
    final generation = ++cardVersion;
    setState(() {
      typing = false;
      voiceOpen = true;
      micReady = false;
      status = null;
    });
    try {
      final ok = await native<bool>('micPermission') == true;
      if (mounted && voiceOpen && generation == cardVersion)
        setState(() {
          micReady = ok;
          if (!ok) status = '使用语音输入需要麦克风权限，也可以打字';
        });
    } on PlatformException catch (e) {
      if (mounted && generation == cardVersion)
        setState(() => status = e.message);
    }
  }

  int? recordingPointer;

  Future<void> record() async {
    if (!voiceOpen || listening || held || !active || !micReady) return;
    FocusManager.instance.primaryFocus?.unfocus();
    final token = ++voiceVersion;
    setState(() {
      draft.clear();
      listening = true;
      held = true;
      status = null;
    });
    try {
      final words = await native<String>('startVoice');
      if (mounted && token == voiceVersion && words != null) draft.text = words;
    } on PlatformException catch (e) {
      if (mounted && token == voiceVersion) setState(() => status = e.message);
    } finally {
      if (mounted && token == voiceVersion) {
        voiceTimeout?.cancel();
        setState(() => listening = false);
      }
    }
  }

  void release() {
    if (!held) return;
    setState(() => held = false);
    if (!listening) return;
    unawaited(native<void>('endVoice').catchError((Object _) {}));
    voiceTimeout = Timer(const Duration(seconds: 8), () {
      invalidateRecording();
      if (mounted) setState(() => status = '未收到识别文字，可以再说一次');
    });
  }

  Future<void> changeZoom(double level) async {
    if (confirming || !active || level == zoom) return;
    interrupt();
    final token = cameraGeneration;
    setState(() {
      switching = true;
      status = null;
      subtitle = null;
    });
    try {
      final actual = await native<double>('zoom', {'level': level});
      if (mounted && token == cameraGeneration && actual != null)
        setState(() => zoom = actual);
    } on PlatformException catch (e) {
      if (mounted && token == cameraGeneration) setState(() => status = e.message);
    } finally {
      if (mounted && token == cameraGeneration) setState(() => switching = false);
    }
  }

  String owner(LensTurn turn) =>
      'lens-$view-${session.conversation.indexOf(turn)}';
  Future<void> speak(LensTurn turn, {bool toggle = true}) async {
    if (!active) return;
    final id = owner(turn);
    if (toggle && audio.state.ownerId == id && audio.state.running) {
      await audio.stop();
      return;
    }
    final token = epoch;
    final intent = audio.createIntent(
      ownerId: id,
      canContinue: () async => active && token == epoch,
    );
    try {
      await audio.playText(turn.reply, intent: intent, ownerId: id);
    } catch (_) {
      if (mounted && token == epoch) setState(() => status = '语音播放暂时不可用');
    }
  }

  Future<void> read(String question, {bool glance = false}) async {
    if (!active || reading || confirming) return;
    final token = epoch;
    bool current() => mounted && active && token == epoch;
    final user = question.isNotEmpty || glance;
    setState(() {
      reading = true;
      userBusy = user;
    });
    final began = clock.elapsed;
    LensRequest? request;
    ({Uint8List frame, Uint8List? sheet, Duration until})? offered;
    if (user) retrySample = null;
    session.memory.applyExclusion(question);
    try {
      Map<Object?, Object?>? data;
      for (int i = 0; i < (user ? 9 : 1); i++) {
        data = await native<Map<Object?, Object?>>('take', {
          'user': user,
          'glance': glance,
        });
        if (!current()) return;
        if (data?['frame'] != null || !user) break;
        await Future<void>.delayed(const Duration(milliseconds: 350));
        if (!current()) return;
      }
      frames = data?['frames'] as int? ?? frames;
      batches = data?['batches'] as int? ?? batches;
      var frame = data?['frame'] as Uint8List?;
      var sheet = data?['sheet'] as Uint8List?;
      final retry = retrySample;
      retrySample = null;
      if (!user && frame == null && retry != null && clock.elapsed < retry.until) {
        frame = retry.frame;
        sheet = retry.sheet;
      } else if (!user && frame != null) {
        offered = (frame: frame, sheet: sheet, until: began + const Duration(seconds: 60));
      }
      if (frame == null) {
        if (user) {
          if (question.isNotEmpty && input.text.isEmpty) input.text = question;
          status = '暂时没有清晰的新画面，等取景恢复后再发一次';
        } else if (frames == 0 ||
            !(data?['status']?.toString().startsWith('采集中') ?? true)) {
          updateCameraStatus(data?['status']?.toString());
        }
        return;
      }
      request = LensRequest(() async => current());
      pending = request;
      calls++;
      final turn = await request.run(
        session,
        question,
        frame,
        sheet,
        glance: glance,
      );
      if (!current()) return;
      elapsed = (clock.elapsed - began).inMilliseconds;
      offered = null;
      session.remember(turn);
      if (turn.reply.isNotEmpty) historyVersion.value++;
      status = null;
      nextTravel =
          clock.elapsed + Duration(seconds: turn.reply.isEmpty ? 12 : 30);
      if (turn.reply.isNotEmpty) {
        subtitleTimer?.cancel();
        setState(() => subtitle = turn);
        subtitleTimer = Timer(
          Duration(seconds: (5 + turn.reply.length ~/ 5).clamp(7, 22)),
          () {
            if (mounted) setState(() => subtitle = null);
          },
        );
        if (await AppDatabase.instance.getSetting('tts_enabled') == '1' &&
            current()) {
          await speak(turn, toggle: false);
          await audio.waitUntilIdle();
        }
      }
    } catch (e) {
      if (current()) {
        if (offered != null && clock.elapsed < offered.until) retrySample = offered;
        status = e is StateError ? e.message : '镜头识别暂时失败，请检查第一通道配置或网络';
        if (user && input.text.isEmpty) input.text = question;
        nextTravel = clock.elapsed + const Duration(seconds: 30);
      }
    } finally {
      request?.close();
      if (current())
        setState(() {
          pending = null;
          reading = false;
          userBusy = false;
        });
    }
  }

  @override
  void dispose() {
    disposing = true;
    subtitleTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    pause();
    unawaited(AndroidBridge.instance.setImmersiveChatPageVisible(false));
    inputFocus.dispose();
    input.dispose();
    draftFocus.dispose();
    historyVersion.dispose();
    draft.dispose();
    speechState.dispose();
    super.dispose();
  }

  Future<void> leave() async {
    if (confirming || exiting) return;
    if (voiceOpen) {
      closeVoice();
      return;
    }
    if (typing) {
      FocusManager.instance.primaryFocus?.unfocus();
      setState(() => typing = false);
      return;
    }
    setState(() => confirming = true);
    interrupt();
    final decision = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        titlePadding: const EdgeInsets.fromLTRB(22, 22, 22, 0),
        title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Container(
            width: 42, height: 42,
            decoration: BoxDecoration(
              color: Theme.of(dialogContext).colorScheme.primary.withAlpha(28),
              borderRadius: BorderRadius.circular(13),
            ),
            child: Icon(Icons.bookmark_outline_rounded,
              color: Theme.of(dialogContext).colorScheme.primary),
          ),
          const SizedBox(height: 14),
          const Text('结束本场镜头？'),
        ]),
        contentPadding: const EdgeInsets.fromLTRB(22, 10, 22, 12),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(session.memory.hasMaterial ? '可以保存本场值得记住的文字片段。' : '本场还没有可保存的片段。'),
          const SizedBox(height: 18),
          OverflowBar(
            spacing: 9, overflowSpacing: 6,
            alignment: MainAxisAlignment.spaceEvenly,
            overflowAlignment: OverflowBarAlignment.center,
            children: [
              OutlinedButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('不存记忆')),
              FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('保存记忆')),
            ],
          ),
          const SizedBox(height: 5),
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('继续')),
        ]),
      ),
    );
    if (!mounted) return;
    if (decision == null) { setState(() => confirming = false); return; }
    if (decision) {
      try {
        await session.memory.save(AppDatabase.instance, travel: widget.travel);
      } catch (error) {
        if (mounted) setState(() {
          confirming = false;
          status = error is BrainWorkInvalidated
              ? '本场无法确认原存档。请选择不存记忆，重新进入镜头模式。'
              : '保存失败，本场片段仍在。可重试保存或选择不存记忆。';
        });
        return;
      }
    }
    if (!mounted) return;
    pause();
    setState(() => exiting = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.pop(context);
    });
  }

  Widget playback(LensTurn turn) => ValueListenableBuilder<TtsQueueState>(
    valueListenable: speechState,
    builder: (_, state, __) => SpeechActionButton(
      phase: state.ownerId == owner(turn) ? state.phase : TtsPlaybackPhase.idle,
      onPressed: () => speak(turn),
    ),
  );
  final historyVersion = ValueNotifier<int>(0);
  void history() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => FractionallySizedBox(
        heightFactor: .7,
        child: SafeArea(top: false, child: Column(
          children: [
            ListTile(
              title: const Text('本场对话'),
              trailing: IconButton(
                tooltip: '关闭',
                icon: const Icon(Icons.close),
                onPressed: () => Navigator.pop(context),
              ),
            ),
            Expanded(
              child: ValueListenableBuilder<int>(
                valueListenable: historyVersion,
                builder: (_, __, ___) {
                  final turns = session.conversation.reversed.toList();
                  if (turns.isEmpty)
                    return const Center(child: Text('本场还没有对话'));
                  return ListView.builder(
                    reverse: true,
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                    itemCount: turns.length,
                    itemBuilder: (_, i) {
                      final t = turns[i];
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (t.question.isNotEmpty)
                            Align(
                              alignment: Alignment.centerRight,
                              child: Container(
                                margin: const EdgeInsets.only(top: 8, bottom: 12, left: 30),
                                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                                decoration: BoxDecoration(
                                  color: Theme.of(context).colorScheme.primaryContainer,
                                  borderRadius: const BorderRadius.only(
                                    topLeft: Radius.circular(17), topRight: Radius.circular(17),
                                    bottomLeft: Radius.circular(17), bottomRight: Radius.circular(5)),
                                ),
                                child: Text(t.question, style: TextStyle(
                                  color: Theme.of(context).colorScheme.onPrimaryContainer)),
                              ),
                            ),
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(child: Container(
                                padding: const EdgeInsets.only(left: 12),
                                decoration: BoxDecoration(border: Border(left: BorderSide(
                                  color: Theme.of(context).colorScheme.primary.withAlpha(173), width: 2))),
                                child: Text(t.reply, style: TextStyle(
                                  color: Theme.of(context).colorScheme.primary, height: 1.6)),
                              )),
                              playback(t),
                            ],
                          ),
                          const Divider(height: 22),
                        ],
                      );
                    },
                  );
                },
              ),
            ),
          ],
        ),
      )),
    );
  }

  Widget zoomBar() {
    if (levels.length < 2) return const SizedBox.shrink();
    final selected = levels.indexOf(zoom);
    return SizedBox(
        width: levels.length * 42,
        height: 44,
        child: Stack(
          alignment: Alignment.center,
          children: [
            Container(height: 30, decoration: BoxDecoration(
              color: const Color(0xaa333136), borderRadius: BorderRadius.circular(24))),
            AnimatedPositioned(
              duration: const Duration(milliseconds: 200),
              curve: Curves.easeOutCubic,
              left: (selected < 0 ? 0 : selected) * 42.0 + 8,
              top: 9,
              child: const DecoratedBox(
                decoration: BoxDecoration(color: Colors.white24, shape: BoxShape.circle),
                child: SizedBox.square(dimension: 26)),
            ),
            Row(
              children: [
                for (final value in levels)
                  Semantics(
                    button: true,
                    selected: value == zoom,
                    label: '倍率 $value 倍',
                    child: InkWell(
                      borderRadius: BorderRadius.circular(24),
                      canRequestFocus: false,
                      onTap: active && !held && !listening
                          ? () => changeZoom(value)
                          : null,
                      child: SizedBox(
                        width: 42,
                        height: 44,
                        child: Center(
                          child: Text(
                            '${value == value.roundToDouble() ? value.toInt() : value}${zoom == value ? '×' : ''}',
                            style: TextStyle(
                              fontSize: 13,
                              color: zoom == value
                                  ? const Color(0xffffdc79)
                                  : Colors.white,
                              fontWeight: zoom == value
                                  ? FontWeight.bold
                                  : FontWeight.normal,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
    );
  }

  Widget voiceCard() => Material(
    color: Theme.of(context).colorScheme.surfaceContainerHigh,
    borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
    child: Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 12, 10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              const Expanded(child: Text('语音输入')),
              IconButton(
                tooltip: '收起语音',
                onPressed: closeVoice,
                icon: const Icon(Icons.keyboard_arrow_down),
              ),
            ],
          ),
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: draft,
            builder: (_, value, __) => value.text.isEmpty
                ? LensVoiceWave(held: held) : const SizedBox.shrink(),
          ),
          Padding(padding: const EdgeInsets.only(top: 8, bottom: 14),
            child: LensVoiceButton(held: held, listening: listening,
              onDown: (event) {
                if (recordingPointer != null || !micReady || !active || listening) return;
                recordingPointer = event.pointer;
                unawaited(record());
              },
              onUp: (event) {
                if (recordingPointer != event.pointer) return;
                recordingPointer = null;
                release();
              },
              onCancel: (event) {
                if (recordingPointer != event.pointer) return;
                invalidateRecording();
                setState(() {});
              },
            ),
          ),
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: draft,
            builder: (_, value, __) {
              if (value.text.isEmpty && !(draftFocus.hasFocus))
                return const SizedBox.shrink();
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(controller: draft, focusNode: draftFocus, maxLines: 2, minLines: 1,
                    decoration: const InputDecoration(hintText: '确认文字')),
                  Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                  TextButton(
                    onPressed: () {
                      invalidateRecording();
                      draftFocus.unfocus();
                      setState(draft.clear);
                    },
                    child: const Text('取消'),
                  ),
                  FilledButton(
                    onPressed:
                        active &&
                            !held &&
                            !listening &&
                            value.text.trim().isNotEmpty
                        ? () {
                            final words = draft.text;
                            closeVoice();
                            unawaited(ask(words));
                          }
                        : null,
                    child: const Text('发送'),
                  ),
                  ]),
                ],
              );
            },
          ),
        ],
      ),
    ),
  );
  final draftFocus = FocusNode();
  @override
  Widget build(BuildContext context) {
    final error = status ?? cameraError;
    final headline = error ?? (userBusy ? '小鲸鱼正在看…' : manual ? '已暂停'
        : active || switching ? '取景中' : '等待相机');
    final keyboardVisible = MediaQuery.viewInsetsOf(context).bottom > 0;
    return PopScope(
      canPop: exiting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(leave());
      },
      child: Scaffold(
        appBar: AppBar(
          leading: BackButton(onPressed: leave),
          title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(widget.travel ? '随行' : '观察'),
            Row(mainAxisSize: MainAxisSize.min, children: [
              Container(width: 7, height: 7, decoration: BoxDecoration(shape: BoxShape.circle,
                color: active ? Theme.of(context).colorScheme.primary : Theme.of(context).disabledColor,
                boxShadow: active ? [BoxShadow(color: Theme.of(context).colorScheme.primary.withAlpha(100), blurRadius: 5)] : null)),
              const SizedBox(width: 6),
              Flexible(child: Tooltip(message: headline, child: Text(headline, maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.labelSmall))),
            ]),
          ]),
          actions: [
            IconButton(
              tooltip: '本场对话',
              onPressed: history,
              icon: const Icon(Icons.chat_bubble_outline_rounded),
            ),
            IconButton(
              tooltip: manual ? '继续取景' : '暂停取景',
              onPressed: granted
                  ? () {
                      setState(() => manual = !manual);
                      if (manual) {
                        pause();
                      } else {
                        unawaited(start());
                      }
                    }
                  : null,
              icon: Icon(
                manual ? Icons.play_arrow_rounded : Icons.pause_rounded,
              ),
            ),
            PopupMenuButton<String>(
              tooltip: '更多',
              onSelected: (_) {
                showDialog<void>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    title: const Text('取景统计'),
                    content: Text(
                      '本段 $frames 帧 · 拼图 $batches 张\n本场请求 $calls 次 · 上次 ${elapsed}ms${cameraDetail == null ? '' : '\n$cameraDetail'}${error == null ? '' : '\n$error'}',
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: const Text('关闭'),
                      ),
                    ],
                  ),
                );
              },
              itemBuilder: (_) => [
                const PopupMenuItem(value: 'stats', child: Text('取景统计')),
              ],
            ),
          ],
        ),
        body: SafeArea(
          child: AbsorbPointer(absorbing: confirming, child: Column(
            children: [
              Expanded(
                child: ColoredBox(
                  color: Colors.black,
                  child: LayoutBuilder(builder: (context, bounds) {
                    final gap = (bounds.maxHeight - bounds.maxWidth / aspect) / 2;
                    final outside = gap >= 44;
                    final showZoom = started && levels.length > 1 && !keyboardVisible;
                    return Stack(alignment: Alignment.center, children: [
                      Center(child: AspectRatio(
                      aspectRatio: aspect,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          ExcludeFocus(child: AndroidView(
                            viewType: 'ai_companion/lens_preview',
                            onPlatformViewCreated: (id) {
                              view = id;
                              unawaited(permission());
                            },
                          )),
                          if (!active && !switching)
                            ColoredBox(
                              color: Colors.black87,
                              child: Center(
                                child: !granted && status != null
                                    ? TextButton(
                                        onPressed: permission,
                                        child: Text(status!),
                                      )
                                    : Text(
                                        manual ? '取景已暂停' : '等待相机',
                                        style: const TextStyle(
                                          color: Colors.white,
                                        ),
                                      ),
                              ),
                            ),
                          if (subtitle != null && active)
                            Positioned(
                              left: 12,
                              right: 12,
                              bottom: showZoom && !outside ? 50 : 8,
                              child: Align(
                                alignment: Alignment.bottomLeft,
                                child: Material(
                                  color: const Color(0xb8201e25),
                                  borderRadius: BorderRadius.circular(16),
                                  child: Padding(
                                    padding: const EdgeInsets.fromLTRB(
                                      12,
                                      4,
                                      4,
                                      4,
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Flexible(
                                          child: Text(
                                            subtitle!.reply,
                                            maxLines: 3,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              color: Colors.white,
                                            ),
                                          ),
                                        ),
                                        IconButtonTheme(
                                          data: IconButtonThemeData(
                                            style: IconButton.styleFrom(
                                              foregroundColor: Colors.white,
                                            ),
                                          ),
                                          child: playback(subtitle!),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          if (showZoom && !outside)
                            Positioned(left: 0, right: 0, bottom: 2,
                              child: Center(child: TextFieldTapRegion(child: zoomBar()))),
                        ],
                      ),
                    )),
                    if (showZoom && outside)
                      Positioned(left: 0, right: 0, bottom: (gap - 44) / 2,
                        child: Center(child: TextFieldTapRegion(child: zoomBar()))),
                    ]);
                  }),
                ),
              ),
              Padding(
                key: const ValueKey('lens-composer'),
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: typing ? Row(children: [
                  Expanded(child: TextField(controller: input, focusNode: inputFocus,
                    enabled: active || switching, maxLength: 800, minLines: 1, maxLines: 3,
                    decoration: InputDecoration(hintText: '和她说句话', counterText: '',
                      suffixIcon: IconButton(tooltip: '收起键盘', icon: const Icon(Icons.keyboard_hide_outlined),
                        onPressed: () => setState(() => typing = false))),
                    textInputAction: TextInputAction.send, onSubmitted: ask)),
                  const SizedBox(width: 8),
                  IconButton.filled(tooltip: '发送', onPressed: active ? () => ask(input.text) : null,
                    icon: const Icon(Icons.send_rounded)),
                ]) : Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
                  IconButton.outlined(tooltip: '语音输入', onPressed: active || voiceOpen ? openVoice : null,
                    style: IconButton.styleFrom(shape: const CircleBorder(),
                      backgroundColor: voiceOpen ? Theme.of(context).colorScheme.secondaryContainer
                          : Theme.of(context).colorScheme.surface,
                      foregroundColor: Theme.of(context).colorScheme.onSurfaceVariant,
                      side: BorderSide(color: Theme.of(context).colorScheme.outline)),
                    icon: const MicrophoneIcon(size: 22)),
                  FilledButton.icon(
                    style: FilledButton.styleFrom(minimumSize: const Size(116, 48)),
                    onPressed: active && !voiceOpen && !userBusy ? () {
                      interrupt();
                      unawaited(read('', glance: true));
                    } : null,
                    icon: const Icon(Icons.visibility_outlined), label: const Text('看一眼')),
                  IconButton.outlined(tooltip: '打字', icon: const Icon(Icons.keyboard_alt_outlined),
                    onPressed: active ? () {
                      if (voiceOpen) closeVoice();
                      interrupt();
                      setState(() => typing = true);
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        if (mounted && typing) inputFocus.requestFocus();
                      });
                    } : null),
                ]),
              ),
              AnimatedSize(
                duration: const Duration(milliseconds: 180),
                alignment: Alignment.bottomCenter,
                child: voiceOpen ? ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: (MediaQuery.sizeOf(context).height -
                    MediaQuery.viewInsetsOf(context).bottom) * .44),
                  child: SingleChildScrollView(child: voiceCard()),
                ) : const SizedBox.shrink(),
              ),
            ],
          )),
        ),
      ),
    );
  }
}
