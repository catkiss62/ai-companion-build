import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/tts/native_tts_provider.dart';
import 'caicai_live2d_stage.dart';

/// +555 新动作试听。仅在当前面板内缓存一次本机合成的 WAV。
/// 对比标记属于播放租约，退页、后台或其他对话接管后都不会改变设置。
class DeepseekSpeechPreview extends StatefulWidget {
  const DeepseekSpeechPreview({super.key, required this.visible});
  final bool visible;

  @override
  State<DeepseekSpeechPreview> createState() => _PreviewState();
}

class _PreviewState extends State<DeepseekSpeechPreview>
    with WidgetsBindingObserver {
  final _identity = CaicaiLive2DService.editor.value;
  final _profile = CaicaiLive2DService.profileGeneration;
  NativeTtsProvider? _owner;
  Uint8List? _sample;
  int _attempt = 0;
  bool _busy = false;
  String _status = '同一句本地语音 · 不改变设置';

  bool _current(int attempt) =>
      mounted &&
      widget.visible &&
      attempt == _attempt &&
      identical(_identity, CaicaiLive2DService.editor.value) &&
      CaicaiLive2DService.activeProfile == 'deepseek-avatar' &&
      _profile == CaicaiLive2DService.profileGeneration;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  Future<void> _release(NativeTtsProvider? owner) async {
    try {
      await owner?.stop(); // Native stop checks the original lease.
    } on PlatformException {
      // The platform view may already have detached.
    }
  }

  void _stop() {
    ++_attempt;
    unawaited(_release(_owner));
    _owner = null;
    _busy = false;
    _status = '已停止';
  }

  void _close() {
    _stop();
    if (identical(_identity, CaicaiLive2DService.editor.value)) {
      CaicaiLive2DService.editor.value = null;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _close();
  }

  @override
  void didUpdateWidget(DeepseekSpeechPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.visible && !widget.visible) {
      _stop();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !widget.visible) _close();
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stop();
    super.dispose();
  }

  Future<void> _play(bool enabled, {bool original = false}) async {
    if (_busy || !_current(_attempt)) return;
    final attempt = ++_attempt;
    final mode = original
        ? 'original'
        : enabled
        ? 'on'
        : 'off';
    setState(() {
      _busy = true;
      _status = _sample == null ? '正在本机准备语音…' : '准备播放…';
    });
    try {
      final owner = await NativeTtsProvider.instance.claimPlayback(
        ownerId: 'deepseek-motion:$mode',
      );
      if (!_current(attempt)) {
        await _release(owner);
        return;
      }
      _owner = owner;
      final wav =
          _sample ??
          await owner.generate('你猜我刚才看见了什么？一只小猫，趴在窗台上打盹。阳光一照，它连耳朵尖都亮了。');
      if (!_current(attempt)) return;
      if (wav == null || wav.isEmpty) throw StateError('本地语音未就绪');
      _sample = wav;
      final ready = await CaicaiLive2DService.command(
        'prepareDeepseekAudition',
        owner.playbackLease,
      );
      if (!_current(attempt)) return;
      if (ready != true) throw StateError('立绘未就绪');
      await owner.beginAudioStream();
      if (!_current(attempt)) return;
      setState(
        () => _status = original
            ? '上版 +556 · 当前待机摆幅'
            : enabled
            ? '新版 · 当前待机摆幅'
            : '连续说话 · 关',
      );
      await owner.enqueueAudio(wav);
      if (!_current(attempt)) return;
      await owner.finishAudioStream();
      if (_current(attempt)) _status = '可以对比另一种效果';
    } catch (e) {
      if (_current(attempt)) {
        _status = e is PlatformException && e.code == 'preview_busy'
            ? '请等当前语音结束后再试听'
            : '试听中断，请检查本地语音、立绘和静音模式';
      }
    } finally {
      if (attempt == _attempt) {
        final owner = _owner;
        _owner = null;
        await _release(owner);
        if (_current(attempt)) setState(() => _busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) _close();
    },
    child: Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _close,
          ),
        ),
        Align(
          alignment: Alignment.bottomCenter,
          child: SafeArea(
            minimum: const EdgeInsets.all(12),
            child: Card(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(_status, textAlign: TextAlign.center),
                    Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        for (final enabled in [false, true])
                          TextButton(
                            onPressed: _busy || !widget.visible
                                ? null
                                : () => _play(enabled),
                            child: Text(enabled ? '新版 · 试听' : '关 · 试听'),
                          ),
                        TextButton(
                          onPressed: _busy || !widget.visible
                              ? null
                              : () => _play(true, original: true),
                          child: const Text('上版 +556'),
                        ),
                        if (_busy)
                          IconButton(
                            tooltip: '停止',
                            icon: const Icon(Icons.stop),
                            onPressed: () => setState(_stop),
                          ),
                        IconButton(
                          tooltip: '结束对比',
                          icon: const Icon(Icons.close),
                          onPressed: _close,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    ),
  );
}
