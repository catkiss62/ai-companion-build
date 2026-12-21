import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../../core/fishbowl/island_client.dart';
import '../../core/fishbowl/island_service.dart';

/// Reading the activity page uses the album already obtained by sync.
/// Only tapping a particular song requests its audio.
class IslandSongTile extends StatelessWidget {
  const IslandSongTile({super.key, required this.service, required this.nonce});
  final IslandService service;
  final String nonce;

  @override
  Widget build(BuildContext context) {
    final songs = service.albumSongs(nonce);
    if (songs.isEmpty) return const SizedBox.shrink();
    return Card(
      child: ExpansionTile(
        leading: const Icon(Icons.library_music_outlined),
        title: const Text('相册里的歌'),
        subtitle: Text('最近 ${songs.length} 首 · 点播时加载音频'),
        children: [
          for (final song in songs)
            ListTile(
              title: Text(
                song.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: const Icon(Icons.play_circle_outline),
              onTap: () => showDialog<void>(
                context: context,
                builder: (_) => IslandSongPlayer(
                  title: song.title,
                  load: () => service.readAlbumSong(nonce, song),
                  current: () => service.activeBinding(nonce),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class IslandSongPlayer extends StatefulWidget {
  const IslandSongPlayer({
    super.key, required this.title, required this.load, required this.current,
  });
  final String title;
  final Future<List<int>> Function() load;
  final Future<bool> Function() current;

  @override
  State<IslandSongPlayer> createState() => _SongPlayerState();
}

class _SongPlayerState extends State<IslandSongPlayer> {
  static const _channel = MethodChannel('ai_companion/singing_playback');
  final _session = const Uuid().v4();
  Timer? _timer;
  bool _loading = true, _playing = false, _busy = false;
  int _position = 0, _duration = 0;
  int? _preview, _pendingSeek;
  String? _pendingControl;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_command('openIslandSong'));
  }

  Future<void> _command(String command) async {
    if (!mounted || _error != null) return;
    // Polling may already own the channel when a drag ends. Never drop
    // the final seek or let a late poll replace the drag preview.
    if (_busy) {
      if (command == 'play' || command == 'pause') _pendingControl = command;
      return;
    }
    final target = command == 'seek' ? _pendingSeek : null;
    if (target != null) _pendingSeek = null;
    _busy = true;
    try {
      final opening = command == 'openIslandSong';
      final args = <String, Object>{'session': _session};
      if (target != null) args['position'] = target;
      if (opening) {
        final bytes = await widget.load();
        if (!mounted) return;
        args['bytes'] = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
      } else if (!await widget.current()) {
        throw const IslandError('绑定已变化，播放已停止。');
      }
      if (!mounted) return;
      final state = await _channel
          .invokeMapMethod<String, dynamic>(command, args)
          .timeout(const Duration(seconds: 12));
      if (!mounted) return;
      if (state == null) throw const IslandError('播放已结束，请重新选择歌曲。');
      setState(() {
        _loading = false;
        _playing = state['playing'] == true;
        _duration = (state['duration'] as num?)?.toInt() ?? 0;
        // MediaPlayer.seekTo completes asynchronously.
        _position = target ?? (state['position'] as num?)?.toInt() ?? 0;
      });
      _timer ??= Timer.periodic(
        const Duration(seconds: 1),
        (_) => _command('state'),
      );
    } catch (e) {
      if (!mounted) return;
      _close();
      setState(
        () => _error = e is IslandError ? e.message : '暂时无法播放这首歌，请稍后重试。',
      );
    } finally {
      _busy = false;
      if (mounted && _error == null) {
        if (_pendingSeek != null) {
          unawaited(_command('seek'));
        } else if (_pendingControl != null) {
          final next = _pendingControl!;
          _pendingControl = null;
          unawaited(_command(next));
        }
      }
    }
  }

  void _close() {
    _timer?.cancel();
    unawaited(
      _channel
          .invokeMethod<void>('close', {'session': _session})
          .catchError((_) {}),
    );
  }

  @override
  void dispose() {
    _close();
    super.dispose();
  }

  String _time(int ms) =>
      '${ms ~/ 60000}:${(ms ~/ 1000 % 60).toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_error != null)
          Text(_error!)
        else if (_loading) ...[
          const LinearProgressIndicator(),
          const SizedBox(height: 12),
          const Text('正在加载歌曲…'),
        ] else ...[
          Slider(
            max: _duration > 0 ? _duration.toDouble() : 1.0,
            value: _duration > 0
                ? (_preview ?? _pendingSeek ?? _position).clamp(0, _duration).toDouble()
                : 0.0,
            semanticFormatterCallback: (value) => _time(value.round()),
            onChanged: _duration <= 0 ? null : (value) {
              setState(() => _preview = value.round());
            },
            onChangeEnd: (value) {
              setState(() {
                _preview = null;
                _pendingSeek = value.round();
                _position = value.round();
              });
              unawaited(_command('seek'));
            },
          ),
          Text('${_time(_preview ?? _pendingSeek ?? _position)} / ${_time(_duration)}'),
          IconButton.filledTonal(
            tooltip: _playing ? '暂停' : '播放',
            onPressed: () => _command(_playing ? 'pause' : 'play'),
            icon: Icon(_playing ? Icons.pause : Icons.play_arrow),
          ),
        ],
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('关闭'),
      ),
    ],
  );
}
