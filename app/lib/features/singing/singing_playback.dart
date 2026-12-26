import '../../widgets/companion_bottom_navigation.dart';
import 'record_disc.dart';
import 'singing_backdrop.dart';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';
import '../../core/platform/android_bridge.dart';

Future<void> playSingingRecord(
  BuildContext context,
  String title,
  String path,
) async {
  if (singingBackdrop.value) return;
  FocusManager.instance.primaryFocus?.unfocus();
  singingBackdrop.value = true;
  try {
    await showDialog<void>(
      context: context,
      barrierColor: Colors.transparent,
      builder: (_) => _RecordingPlayer(title: title, path: path),
    );
  } finally {
    singingBackdrop.value = false;
  }
}

class _RecordingPlayer extends StatefulWidget {
  const _RecordingPlayer({required this.title, required this.path});
  final String title, path;
  @override
  State<_RecordingPlayer> createState() => _RecordingPlayerState();
}

class _RecordingPlayerState extends State<_RecordingPlayer> {
  static const _audio = MethodChannel('ai_companion/singing_playback');
  static const _singing = MethodChannel('com.aicompanion.localfirst/singing');
  final _session = const Uuid().v4();
  Timer? _timer, _noticeTimer;
  int _duration = 0, _position = 0;
  bool _playing = false, _ready = false;
  int _commandVersion = 0;
  bool _closed = false, _saving = false;
  double? _drag;
  double _turns = 0;
  String? _error, _saveNotice;

  @override
  void initState() {
    super.initState();
    unawaited(_command('open', {'path': widget.path}));
  }

  void _pollWhilePlaying() {
    if (_closed || !_playing) return;
    _timer = Timer(const Duration(milliseconds: 500), () {
      if (_drag == null) {
        unawaited(_command('state'));
      } else {
        _pollWhilePlaying();
      }
    });
  }

  Future<void> _command(
    String method, [
    Map<String, Object?> args = const {},
  ]) async {
    // Pause, seek and resume supersede a state read already in flight.
    _timer?.cancel();
    final version = ++_commandVersion;
    try {
      final data = await _audio.invokeMapMethod<String, dynamic>(method, {
        'session': _session,
        ...args,
      });
      if (_closed || !mounted || version != _commandVersion) return;
      if (data == null) throw StateError('录音播放器已关闭');
      setState(() {
        _ready = true;
        _playing = data['playing'] == true;
        _duration = (data['duration'] as num?)?.toInt() ?? 0;
        final next = (data['position'] as num?)?.toInt() ?? 0;
        final step = next - _position;
        // Ignore seeks and long gaps rather than spinning through missed turns.
        if (method == 'state' && _playing && step > 0 && step <= 1200) {
          _turns += step / 9000;
        }
        _position = next;
      });
      _pollWhilePlaying();
    } catch (error) {
      if (!_closed && mounted && version == _commandVersion) {
        setState(
          () => _error = error is PlatformException
              ? error.message ?? '无法读取录音'
              : '无法播放录音',
        );
      }
    }
  }

  Future<void> _save() async {
    if (_saving || _closed) return;
    _noticeTimer?.cancel();
    setState(() {
      _saving = true;
      _saveNotice = null;
    });
    final bridge = AndroidBridge.instance;
    const reason = 'singing_wav_export';
    final guarded = await bridge.beginSystemPickerOverlayGuard(reason: reason);
    String? notice;
    try {
      if (_closed || !mounted) return;
      final saved = await _singing.invokeMethod<bool>('saveRecording', {
        'path': widget.path,
        'title': widget.title,
      });
      if (saved == true) notice = 'WAV 已保存';
    } on PlatformException catch (e) {
      notice = e.message ?? '录音保存失败，请重试';
    } on MissingPluginException {
      notice = '此设备无法打开文件保存窗口';
    } finally {
      if (guarded) await bridge.endSystemPickerOverlayGuard(reason: reason);
      if (!_closed && mounted) {
        setState(() {
          _saving = false;
          _saveNotice = notice;
        });
        if (notice != null) {
          _noticeTimer = Timer(const Duration(seconds: 4), () {
            if (!_closed && mounted) setState(() => _saveNotice = null);
          });
        }
      }
    }
  }

  void _close() {
    if (_closed) return;
    _closed = true;
    _timer?.cancel();
    _noticeTimer?.cancel();
    unawaited(
      _audio
          .invokeMethod<void>('close', {'session': _session})
          .catchError((Object _) {}),
    );
  }

  @override
  void dispose() {
    _close();
    super.dispose();
  }

  String _clock(int ms) =>
      '${ms ~/ 60000}:${((ms ~/ 1000) % 60).toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) => PopScope<void>(
    onPopInvokedWithResult: (didPop, _) {
      if (didPop) _close();
    },
    child: _dialog(context),
  );

  Widget _dialog(BuildContext context) => Align(
    alignment: Alignment.bottomCenter,
    child: Padding(
      padding: EdgeInsets.fromLTRB(
        16,
        8,
        16,
        CompanionBottomNavigation.heightOf(context) + 16,
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Material(
          color: Theme.of(context).colorScheme.surfaceContainerHigh,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(22),
            side: BorderSide(
              color: Theme.of(context).colorScheme.primary.withAlpha(44),
            ),
          ),
          elevation: 8,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    RecordDisc(
                      turns: _turns,
                      playing: _ready && _playing && _error == null && !_closed,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            widget.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                          if (_ready)
                            Text(
                              '${_clock(_drag?.round() ?? _position)} / ${_clock(_duration)}',
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (_ready && _error == null)
                      IconButton.filledTonal(
                        tooltip: _playing ? '暂停' : '播放',
                        icon: Icon(
                          _playing
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                        ),
                        onPressed: () => _command(_playing ? 'pause' : 'play'),
                      ),
                  ],
                ),
                if (_error != null)
                  Text(_error!)
                else if (!_ready)
                  const LinearProgressIndicator()
                else
                  Slider(
                    semanticFormatterCallback: (v) => _clock(v.round()),
                    value: (_drag ?? _position.toDouble())
                        .clamp(
                          0.0,
                          _duration.toDouble().clamp(1.0, double.infinity),
                        )
                        .toDouble(),
                    max: _duration.toDouble().clamp(1.0, double.infinity),
                    onChanged: _duration <= 0
                        ? null
                        : (v) => setState(() => _drag = v),
                    onChangeEnd: (v) async {
                      await _command('seek', {'position': v.round()});
                      if (mounted) setState(() => _drag = null);
                    },
                  ),
                if (_saveNotice != null) Text(_saveNotice!),
                OverflowBar(
                  alignment: MainAxisAlignment.spaceBetween,
                  children: [
                    TextButton.icon(
                      onPressed: _saving ? null : _save,
                      icon: const Icon(Icons.file_download_outlined),
                      label: Text(_saving ? '保存中…' : '保存 WAV'),
                    ),
                    TextButton(
                      onPressed: () => Navigator.of(context).pop(),
                      child: const Text('关闭'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
