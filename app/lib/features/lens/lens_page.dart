import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/database/app_database.dart';
import '../../core/platform/android_bridge.dart';
import '../../core/tts/tts_playback_queue.dart';
import '../../core/tts/tts_service.dart';
import 'lens_session.dart';
import 'lens_voice_button.dart';
import '../../core/tts/speech_action_button.dart';

class _RouteMark extends CustomPainter {
  const _RouteMark(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 24, size.height / 24);
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 1.6;
    canvas.drawCircle(const Offset(6.2, 17.8), 1.7, stroke);
    canvas.drawCircle(const Offset(17.8, 6.2), 1.7, stroke);
    canvas.drawPath(Path()..moveTo(7.9, 17.8)..lineTo(11.6, 17.8)
      ..arcToPoint(const Offset(15.6, 13.8), radius: const Radius.circular(4), clockwise: false)
      ..lineTo(15.6, 8), stroke);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_RouteMark old) => old.color != color;
}

class LensMenuPage extends StatelessWidget {
  const LensMenuPage({super.key, required this.onSession});
  final ValueChanged<bool> onSession;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('镜头模式')),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Wrap(
              alignment: WrapAlignment.center,
              spacing: 12,
              runSpacing: 12,
              children: [
                for (final travel in [false, true])
                  SizedBox.square(
                    dimension: 152,
                    child: Material(
                      color: theme.colorScheme.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(24),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: () async {
                          onSession(true);
                          try {
                            await Navigator.push<void>(
                              context,
                              MaterialPageRoute(
                                builder: (_) => LensPage(travel: travel),
                              ),
                            );
                          } finally {
                            onSession(false);
                          }
                        },
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            CircleAvatar(
                              backgroundColor: travel ? theme.colorScheme.secondaryContainer : theme.colorScheme.primaryContainer,
                              foregroundColor: theme.colorScheme.onPrimaryContainer,
                              child: travel
                                  ? CustomPaint(size: const Size.square(30), painter: _RouteMark(theme.colorScheme.onSecondaryContainer))
                                  : const Icon(Icons.visibility_outlined),
                            ),
                            const SizedBox(height: 12),
                            Text(
                              travel ? '随行' : '观察',
                              style: theme.textTheme.titleLarge,
                            ),
                            const SizedBox(height: 6),
                            Text(
                              travel ? '看到有意思的，我会开口' : '你问，我就答',
                              style: theme.textTheme.bodySmall,
                            ),
                          ],
                        ),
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
  int epoch = 0, frames = 0, batches = 0, calls = 0, elapsed = 0;
  bool foreground = true, manual = false, granted = false, started = false;
  bool reading = false, userBusy = false, listening = false;
  bool checkingStats = false;
  Duration nextTravel = Duration.zero;
  Timer? timer;
  LensRequest? pending;
  String? status;

  bool get active =>
      mounted && foreground && !manual && granted && started && !switching;
  Future<T?> native<T>(String method, [Map<String, Object> args = const {}]) =>
      channel.invokeMethod<T>(method, {'id': view, ...args});

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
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
    final token = epoch;
    if (!mounted ||
        !foreground ||
        manual ||
        !granted ||
        view == null ||
        started)
      return;
    try {
      final ok = await native<bool>('start') == true;
      if (!mounted || token != epoch || !ok) return;
      final info = await native<Map<Object?, Object?>>('zoomInfo');
      if (!mounted || token != epoch) return;
      setState(() {
        started = true;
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
      if (mounted && token == epoch) setState(() => status = e.message);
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
        final cameraState = data['status'] as String?;
        if (cameraState != null && !cameraState.startsWith('采集中')) {
          status = cameraState;
        } else if (status?.startsWith('打开摄像头') == true ||
            status?.startsWith('摄像头') == true) {
          status = null;
        }
      });
    } on PlatformException {
      /* View was detached during the sample. */
    } finally {
      checkingStats = false;
    }
  }

  void interrupt() {
    epoch++;
    pending?.close();
    pending = null;
    reading = false;
    userBusy = false;
    unawaited(audio.stop());
  }

  void pause() {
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
    if (!active || level == zoom) return;
    interrupt();
    final token = epoch;
    setState(() {
      switching = true;
      status = null;
      subtitle = null;
    });
    try {
      final actual = await native<double>('zoom', {'level': level});
      if (mounted && token == epoch && actual != null)
        setState(() => zoom = actual);
    } on PlatformException catch (e) {
      if (mounted && token == epoch) setState(() => status = e.message);
    } finally {
      if (mounted && token == epoch) setState(() => switching = false);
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
    if (!active || reading) return;
    final token = epoch;
    bool current() => mounted && active && token == epoch;
    final user = question.isNotEmpty || glance;
    setState(() {
      reading = true;
      userBusy = user;
    });
    final began = clock.elapsed;
    LensRequest? request;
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
      final frame = data?['frame'] as Uint8List?;
      if (frame == null) {
        if (user) {
          if (question.isNotEmpty && input.text.isEmpty) input.text = question;
          status = '暂时没有清晰的新画面，等取景恢复后再发一次';
        } else if (frames == 0 ||
            !(data?['status']?.toString().startsWith('采集中') ?? true)) {
          status = data?['status']?.toString();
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
        data?['sheet'] as Uint8List?,
        glance: glance,
      );
      if (!current()) return;
      elapsed = (clock.elapsed - began).inMilliseconds;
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
    confirming = true;
    final end = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('结束本场镜头？'),
        content: const Text('结束后，本场对话会清空。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('继续'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('结束'),
          ),
        ],
      ),
    );
    confirming = false;
    if (mounted && end == true) {
      pause();
      setState(() => exiting = true);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) Navigator.pop(context);
      });
    }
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
        child: Column(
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
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 8,
                                ),
                                child: Text(t.question),
                              ),
                            ),
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(child: Text(t.reply)),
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
      ),
    );
  }

  Widget zoomBar() {
    if (levels.length < 2) return const SizedBox.shrink();
    final selected = levels.indexOf(zoom);
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: Colors.black45,
        borderRadius: BorderRadius.circular(32),
      ),
      child: SizedBox(
        width: levels.length * 46,
        height: 40,
        child: Stack(
          children: [
            AnimatedPositioned(
              duration: const Duration(milliseconds: 200),
              curve: Curves.easeOutCubic,
              left: (selected < 0 ? 0 : selected) * 46.0 + 3,
              top: 0,
              child: const DecoratedBox(
                decoration: BoxDecoration(
                  color: Colors.white24,
                  shape: BoxShape.circle,
                ),
                child: SizedBox.square(dimension: 40),
              ),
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
                        width: 46,
                        height: 40,
                        child: Center(
                          child: Text(
                            '${value == value.roundToDouble() ? value.toInt() : value}${zoom == value ? '×' : ''}',
                            style: TextStyle(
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
              Text(manual ? '已暂停' : active ? '取景中' : '等待相机', style: Theme.of(context).textTheme.labelSmall),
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
                      '本段 $frames 帧 · 拼图 $batches 张\n本场请求 $calls 次 · 上次 ${elapsed}ms',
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
          child: Column(
            children: [
              Expanded(
                child: ColoredBox(
                  color: Colors.black,
                  child: Center(
                    child: AspectRatio(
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
                              bottom: 70,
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
                          if (started)
                            Positioned(
                              left: 0,
                              right: 0,
                              bottom: 12,
                              child: Center(child: TextFieldTapRegion(child: zoomBar())),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              if (status != null || userBusy || switching)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: 4,
                    horizontal: 12,
                  ),
                  child: Text(
                    status ?? (switching ? '正在切换倍率…' : '小鲸鱼正在看…'),
                    maxLines: 2,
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
                  IconButton.filledTonal(tooltip: '语音输入', onPressed: active || voiceOpen ? openVoice : null,
                    style: IconButton.styleFrom(shape: const CircleBorder(),
                      backgroundColor: voiceOpen ? Theme.of(context).colorScheme.secondaryContainer
                          : Theme.of(context).colorScheme.onSurface.withAlpha(12),
                      foregroundColor: Theme.of(context).colorScheme.onSurfaceVariant,
                      side: BorderSide(color: Theme.of(context).colorScheme.outlineVariant.withAlpha(100))),
                    icon: const LensMicIcon(size: 18)),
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
          ),
        ),
      ),
    );
  }
}
