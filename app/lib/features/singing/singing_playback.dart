import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

Future<void> playSingingRecord(
  BuildContext context,
  String title,
  String path,
) => showDialog<void>(
  context: context,
  builder: (_) => _RecordingPlayer(title: title, path: path),
);

class _RecordingPlayer extends StatefulWidget {
  const _RecordingPlayer({required this.title, required this.path});
  final String title, path;
  @override
  State<_RecordingPlayer> createState() => _RecordingPlayerState();
}

class _RecordingPlayerState extends State<_RecordingPlayer> {
  static const _audio = MethodChannel('ai_companion/singing_playback');
  final _session = const Uuid().v4();
  Timer? _timer;
  int _duration = 0, _position = 0;
  bool _playing = false, _ready = false, _reading = false;
  bool _closed = false;
  double? _drag;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_command('open', {'path': widget.path}));
    _timer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (_ready && !_reading && _drag == null) unawaited(_poll());
    });
  }

  Future<void> _poll() async {
    _reading = true;
    try {
      await _command('state');
    } finally {
      _reading = false;
    }
  }

  Future<void> _command(
    String method, [
    Map<String, Object?> args = const {},
  ]) async {
    try {
      final data = await _audio.invokeMapMethod<String, dynamic>(method, {
        'session': _session,
        ...args,
      });
      if (_closed || !mounted) return;
      if (data == null) throw StateError('录音播放器已关闭');
      setState(() {
        _ready = true;
        _playing = data['playing'] == true;
        _duration = (data['duration'] as num?)?.toInt() ?? 0;
        _position = (data['position'] as num?)?.toInt() ?? 0;
      });
    } catch (error) {
      _timer?.cancel();
      if (!_closed && mounted) {
        setState(
          () => _error = error is PlatformException
              ? error.message ?? '无法读取录音'
              : '无法播放录音',
        );
      }
    }
  }

  void _close() {
    if (_closed) return;
    _closed = true;
    _timer?.cancel();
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

  Widget _dialog(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: _error != null
        ? Text(_error!)
        : !_ready
        ? const LinearProgressIndicator()
        : Column(
            mainAxisSize: MainAxisSize.min,
            children: [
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
              Text(
                '${_clock(_drag?.round() ?? _position)} / ${_clock(_duration)}',
              ),
              IconButton.filledTonal(
                tooltip: _playing ? '暂停' : '播放',
                icon: Icon(
                  _playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                ),
                onPressed: () => _command(_playing ? 'pause' : 'play'),
              ),
            ],
          ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('关闭'),
      ),
    ],
  );
}
