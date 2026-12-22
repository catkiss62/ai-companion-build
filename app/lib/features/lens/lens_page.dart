import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/database/app_database.dart';
import '../../core/database/brain_work_fence.dart';
import '../../core/platform/android_bridge.dart';
import '../../core/tts/tts_playback_queue.dart';
import '../../core/tts/tts_service.dart';
import 'lens_session.dart';
import 'lens_travel_retry.dart';
import 'lens_entry.dart';
import 'lens_controls.dart';
import '../../core/presentation/whale_motion.dart';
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
  bool requestingCamera = false, requestingMic = false, micDenied = false;
  int? startingGeneration;
  String? cameraPermissionIssue, micIssue;
  static const cameraRequired = '打开相机需要相机权限';
  static const micRequired = '使用语音输入需要麦克风权限，也可以打字';
  static const speechUnavailable = '系统语音识别不可用，可以使用输入法语音';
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
  final travelRetry = LensTravelRetry();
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
      mounted && !disposing && !exiting && foreground && !manual && granted && started && !switching;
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
    if (requestingCamera || view == null || exiting || disposing) return;
    requestingCamera = true;
    try {
      final ok = await native<bool>('permission') == true;
      if (!mounted || exiting || disposing) return;
      setState(() {
        granted = ok;
        cameraPermissionIssue = ok ? null : cameraRequired;
      });
    } on PlatformException catch (e) {
      if (mounted) setState(() => cameraPermissionIssue = e.message ?? cameraRequired);
    } finally {
      requestingCamera = false;
    }
    if (granted) await start();
  }

  void updateMic(bool allowed, {bool available = true}) {
    micReady = available && allowed;
    micDenied = available && !allowed;
    micIssue = !available ? speechUnavailable : micDenied ? micRequired : null;
  }

  // Android can deliver the permission result on either side of resumed.
  // A check started during an explicit request must never overwrite its result.
  Future<void> resumeCamera() async {
    if (view == null || disposing || exiting) return;
    final token = cameraGeneration, card = cardVersion;
    final checkCamera = !requestingCamera;
    final checkMic = voiceOpen && !requestingMic;
    try {
      final grants = await native<Map<Object?, Object?>>(
        'permissionStatus', {'voice': checkMic},
      );
      if (!mounted || !foreground || token != cameraGeneration || exiting) return;
      if (grants != null) {
        setState(() {
          if (checkCamera && !requestingCamera && grants['camera'] is bool) {
            granted = grants['camera'] == true;
            cameraPermissionIssue = granted ? null : cameraRequired;
          }
          if (checkMic && voiceOpen && cardVersion == card && !requestingMic) {
            updateMic(grants['mic'] == true, available: grants['speech'] == true);
          }
        });
      }
    } on PlatformException catch (e) {
      if (!mounted || token != cameraGeneration) return;
      setState(() => status = e.message ?? '无法检查权限，请重新进入镜头');
      return;
    }
    await start();
  }

  Future<void> openPermissionSettings() async {
    try {
      await native<void>('permissionSettings');
    } on PlatformException catch (e) {
      if (mounted) setState(() => status = e.message ?? '请在系统设置中检查应用权限');
    }
  }

  Future<void> start() async {
    final token = cameraGeneration;
    if (!mounted ||
        disposing || exiting || startingGeneration == token ||
        !foreground ||
        manual ||
        !granted ||
        view == null ||
        started)
      return;
    startingGeneration = token;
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
    } finally {
      if (startingGeneration == token) startingGeneration = null;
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
    travelRetry.clear();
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
    subtitleTimer?.cancel();
    subtitle = null;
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
      unawaited(resumeCamera());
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
      requestingMic = micReady = micDenied = false;
      micIssue = null;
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
    setState(() {
      typing = false;
      voiceOpen = true;
      status = null;
    });
    await requestMic();
  }

  Future<void> requestMic() async {
    if (!voiceOpen || requestingMic || !foreground || exiting || disposing) return;
    final generation = ++cardVersion;
    setState(() {
      requestingMic = true;
      micReady = micDenied = false;
      micIssue = null;
    });
    try {
      final ok = await native<bool>('micPermission') == true;
      if (mounted && voiceOpen && generation == cardVersion)
        setState(() => updateMic(ok));
    } on PlatformException catch (e) {
      if (mounted && generation == cardVersion)
        setState(() => micIssue = e.message ?? speechUnavailable);
    } finally {
      if (mounted && generation == cardVersion) setState(() => requestingMic = false);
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
      micIssue = null;
    });
    try {
      final words = await native<String>('startVoice');
      if (mounted && token == voiceVersion && words != null) draft.text = words;
    } on PlatformException catch (e) {
      if (mounted && token == voiceVersion) setState(() {
        if (e.code == 'mic' || e.code == 'speech') {
          updateMic(false, available: e.code != 'speech');
          recordingPointer = null;
          held = false;
        } else {
          micIssue = e.message ?? '语音识别失败，可以再说一次或打字';
        }
      });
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
      if (mounted) setState(() => micIssue = '未收到识别文字，可以再说一次');
    });
  }

  Future<void> changeZoom(double level) async {
    if (confirming || !active || level == zoom) return;
    if (listening || held) invalidateRecording();
    subtitleTimer?.cancel();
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
    var retryable = false;
    if (user) travelRetry.clear();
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
      if (!user) {
        final sample = await travelRetry.select(data, clock.elapsed, () =>
            native<Map<Object?, Object?>>('take', {'user': false, 'glance': true}));
        if (!current()) return;
        data = sample.data;
        retryable = sample.retryable;
      }
      frames = data?['frames'] as int? ?? frames;
      batches = data?['batches'] as int? ?? batches;
      final frame = data?['frame'] as Uint8List?;
      final sheet = data?['sheet'] as Uint8List?;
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
      retryable = false;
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
        if (retryable) travelRetry.arm(began);
        status = e is StateError ? e.message : e is FormatException
            ? '镜头识别未完成，${e.message}' : '镜头识别暂时失败，请检查第一通道配置或网络';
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
    builder: (_, state, _) => SpeechActionButton(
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
              leading: const Icon(Icons.forum_outlined),
              title: Text('本场对话', style: Theme.of(context).textTheme.titleMedium),
              trailing: IconButton(
                tooltip: '关闭',
                icon: const Icon(Icons.close),
                onPressed: () => Navigator.pop(context),
              ),
            ),
            Expanded(
              child: ValueListenableBuilder<int>(
                valueListenable: historyVersion,
                builder: (_, _, _) {
                  final turns = session.conversation.reversed.toList();
                  if (turns.isEmpty) {
                    return const Center(child: Text('本场还没有对话'));
                  }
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
                                  color: Theme.of(context).colorScheme.secondaryContainer,
                                  borderRadius: const BorderRadius.only(
                                    topLeft: Radius.circular(17), topRight: Radius.circular(17),
                                    bottomLeft: Radius.circular(17), bottomRight: Radius.circular(5)),
                                ),
                                child: Text(t.question, style: TextStyle(
                                  color: Theme.of(context).colorScheme.onSecondaryContainer)),
                              ),
                            ),
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Flexible(
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                                  decoration: BoxDecoration(
                                    color: Theme.of(context).colorScheme.surfaceContainerHigh,
                                    borderRadius: const BorderRadius.only(
                                      topLeft: Radius.circular(5), topRight: Radius.circular(17),
                                      bottomLeft: Radius.circular(17), bottomRight: Radius.circular(17)),
                                  ),
                                  child: Text(t.reply, style: TextStyle(
                                    color: Theme.of(context).colorScheme.onSurface, height: 1.55)),
                                ),
                              ),
                              playback(t),
                            ],
                          ),
                          const SizedBox(height: 16),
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

  Widget zoomBar() => TextFieldTapRegion(
    child: LensZoomBar(
      levels: levels,
      zoom: zoom,
      onSelected: active && !held && !listening ? changeZoom : null,
    ),
  );

  Widget subtitleCard(int lines) => LensGlass(
    child: Padding(
      padding: const EdgeInsets.fromLTRB(14, 6, 5, 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(
              subtitle!.reply,
              maxLines: lines,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white, height: 1.5),
            ),
          ),
          const SizedBox(width: 5),
          IconButtonTheme(
            data: IconButtonThemeData(
              style: IconButton.styleFrom(
                foregroundColor: const Color(0xffeadcff),
                backgroundColor: const Color(0x1adfc9ff),
              ),
            ),
            child: playback(subtitle!),
          ),
        ],
      ),
    ),
  );

  Widget cameraPlaceholder() {
    final colors = Theme.of(context).colorScheme;
    return ColoredBox(
      color: colors.surfaceContainerLow,
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(manual ? Icons.pause_circle_outline_rounded : Icons.center_focus_weak_rounded,
                color: colors.primary, size: 30),
              const SizedBox(height: 8),
              if (!granted && cameraPermissionIssue != null) ...[
                Text(cameraPermissionIssue!, textAlign: TextAlign.center),
                Wrap(alignment: WrapAlignment.center, children: [
                  TextButton(onPressed: permission, child: const Text('重试相机授权')),
                  TextButton(onPressed: openPermissionSettings, child: const Text('系统设置')),
                ]),
              ] else
                Text(manual ? '取景已暂停' : '等待相机',
                    style: TextStyle(color: colors.onSurfaceVariant)),
            ],
          ),
        ),
      ),
    );
  }

  Widget voiceCard() => Material(
    color: Theme.of(context).colorScheme.surfaceContainer,
    shape: RoundedRectangleBorder(
      borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
      side: BorderSide(color: Theme.of(context).colorScheme.primary.withAlpha(32)),
    ),
    child: Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 12, 10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(child: Text('语音输入', style: Theme.of(context).textTheme.titleMedium)),
              IconButton(
                tooltip: '收起语音',
                onPressed: closeVoice,
                icon: const Icon(Icons.keyboard_arrow_down),
              ),
            ],
          ),
          if (micIssue != null)
            Text(micIssue!, textAlign: TextAlign.center,
                style: TextStyle(color: Theme.of(context).colorScheme.error)),
          if (!micReady) ...[
            if (requestingMic)
              const Text('正在检查语音输入权限')
            else
              Wrap(alignment: WrapAlignment.center, children: [
                TextButton(onPressed: requestMic,
                    child: Text(micDenied ? '重试麦克风授权' : '重新检查')),
                if (micDenied)
                  TextButton(onPressed: openPermissionSettings, child: const Text('系统设置')),
              ]),
          ] else if (!active)
            const Text('取景恢复后可录音')
          else ...[
            ValueListenableBuilder<TextEditingValue>(
              valueListenable: draft,
              builder: (_, value, _) => value.text.isEmpty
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
          ],
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: draft,
            builder: (_, value, _) {
              if (value.text.isEmpty && !draftFocus.hasFocus) {
                return const SizedBox.shrink();
              }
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
  Widget cameraPreview(bool keyboardVisible) {
    final scaler = MediaQuery.textScalerOf(context);
    return ColoredBox(
      color: Theme.of(context).colorScheme.surfaceContainerLowest,
      child: LayoutBuilder(builder: (context, bounds) {
        final gap = math.max(0.0, (bounds.maxHeight - bounds.maxWidth / aspect) / 2);
        final outside = gap >= LensZoomBar.height;
        final showZoom = started && levels.length > 1 && !keyboardVisible &&
            bounds.maxHeight >= LensZoomBar.height;
        final bottom = gap + (showZoom && !outside ? LensZoomBar.height + 6 : 10.0);
        final room = bounds.maxHeight - bottom - gap;
        final lines = ((room - 24) / (scaler.scale(14) * 1.5)).floor();

        // Keep the native view mounted. On short screens it becomes narrow,
        // so give the captions and zoom targets the full safe screen width.
        return Stack(alignment: Alignment.center, children: [
          Center(
            child: AspectRatio(
              aspectRatio: aspect,
              child: ExcludeFocus(
                child: AndroidView(
                  viewType: 'ai_companion/lens_preview',
                  onPlatformViewCreated: (id) {
                    view = id;
                    unawaited(permission());
                  },
                ),
              ),
            ),
          ),
          if (!active && !switching) Positioned.fill(child: cameraPlaceholder()),
          if (subtitle != null && active && lines > 0 && room >= 50)
            Positioned(
              left: 12, right: 12, bottom: bottom,
              child: Align(
                alignment: Alignment.bottomLeft,
                child: subtitleCard(math.min(lines, 3)),
              ),
            ),
          if (showZoom)
            Positioned(
              left: 0, right: 0,
              bottom: outside ? (gap - LensZoomBar.height) / 2 : 2,
              child: Center(child: zoomBar()),
            ),
        ]);
      }),
    );
  }

  void startTyping() {
    if (voiceOpen) closeVoice();
    interrupt();
    setState(() => typing = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && typing) inputFocus.requestFocus();
    });
  }

  Widget composer(double height) {
    final colors = Theme.of(context).colorScheme;
    final compact = height < 150;
    return Container(
      key: const ValueKey('lens-composer'),
      constraints: BoxConstraints(maxHeight: height),
      padding: EdgeInsets.symmetric(horizontal: 16, vertical: compact ? 2 : 12),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter, end: Alignment.bottomCenter,
          colors: [colors.surfaceContainerLow, colors.surface],
        ),
        border: Border(top: BorderSide(color: colors.primary.withAlpha(32))),
      ),
      child: typing
          ? Row(children: [
              Expanded(
                child: TextField(
                  controller: input,
                  focusNode: inputFocus,
                  enabled: active || switching,
                  maxLength: 800,
                  minLines: 1,
                  maxLines: compact ? 1 : 3,
                  decoration: InputDecoration(
                    hintText: '和她说句话',
                    counterText: '',
                    isDense: compact,
                    suffixIcon: IconButton(
                      tooltip: '收起键盘',
                      icon: const Icon(Icons.keyboard_hide_outlined),
                      onPressed: () => setState(() => typing = false),
                    ),
                  ),
                  textInputAction: TextInputAction.send,
                  onSubmitted: ask,
                ),
              ),
              const SizedBox(width: 8),
              IconButton.filled(
                tooltip: '发送',
                onPressed: active ? () => ask(input.text) : null,
                icon: const Icon(Icons.send_rounded),
              ),
            ])
          : LensActions(
              voiceOpen: voiceOpen,
              onVoice: active || voiceOpen ? openVoice : null,
              onGlance: active && !voiceOpen && !userBusy
                  ? () {
                      interrupt();
                      unawaited(read('', glance: true));
                    }
                  : null,
              onTyping: active ? startTyping : null,
            ),
    );
  }

  final draftFocus = FocusNode();
  @override
  Widget build(BuildContext context) {
    final error = status ?? cameraPermissionIssue ?? cameraError;
    final headline = error ?? (userBusy ? '小鲸鱼正在看…' : manual ? '已暂停'
        : active || switching ? '取景中' : '等待相机');
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final scaler = MediaQuery.textScalerOf(context);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final keyboardVisible = keyboard > 0;
    final compact = keyboardVisible && MediaQuery.sizeOf(context).height - keyboard < 260;
    final title = widget.travel ? '随行' : '观察';
    return PopScope(
      canPop: exiting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(leave());
      },
      child: Scaffold(
        appBar: AppBar(
          leading: BackButton(onPressed: leave),
          titleSpacing: 4,
          toolbarHeight: compact ? 54 : math.max(60.0, scaler.scale(18) * 1.4 + scaler.scale(12) * 1.4 + 12),
          title: compact
              ? Tooltip(message: headline, child: Text(title, maxLines: 1))
              : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 2),
            Row(mainAxisSize: MainAxisSize.min, children: [
              Container(
                width: 7, height: 7,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: error != null ? colors.error : active ? colors.primary : colors.outline,
                  boxShadow: active && error == null ? [
                    BoxShadow(color: colors.primary.withAlpha(96), blurRadius: 5)
                  ] : null,
                ),
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Tooltip(
                  message: headline,
                  child: Text(
                    headline, maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelMedium?.copyWith(color: colors.onSurfaceVariant),
                  ),
                ),
              ),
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
              style: IconButton.styleFrom(
                backgroundColor: manual ? colors.secondaryContainer : colors.surfaceContainerHigh,
                foregroundColor: colors.primary,
              ),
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
                const PopupMenuItem(value: 'stats', child: Row(children: [
                  Icon(Icons.bar_chart_rounded), SizedBox(width: 10), Text('取景统计'),
                ])),
              ],
            ),
          ],
        ),
        body: SafeArea(
          child: LayoutBuilder(builder: (context, viewport) {
            final voiceHeight = math.max(
              0.0, math.min(viewport.maxHeight * .58, viewport.maxHeight - 82),
            );
            return AbsorbPointer(
              absorbing: confirming,
              child: Column(
                children: [
                  Expanded(child: cameraPreview(keyboardVisible)),
                  composer(viewport.maxHeight),
                  AnimatedSize(
                    duration: WhaleMotion.duration(context),
                    alignment: Alignment.bottomCenter,
                    child: voiceOpen
                        ? ConstrainedBox(
                            constraints: BoxConstraints(maxHeight: voiceHeight),
                            child: SingleChildScrollView(child: voiceCard()),
                          )
                        : const SizedBox.shrink(),
                  ),
                ],
              ),
            );
          }),
        ),
      ),
    );
  }
}
