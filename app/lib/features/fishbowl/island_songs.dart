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
                builder: (_) => _SongPlayer(service, nonce, song),
              ),
            ),
        ],
      ),
    );
  }
}

class _SongPlayer extends StatefulWidget {
  const _SongPlayer(this.service, this.nonce, this.song);
  final IslandService service;
  final String nonce;
  final IslandAlbumSong song;
  @override
  State<_SongPlayer> createState() => _SongPlayerState();
}

class _SongPlayerState extends State<_SongPlayer> {
  static const _channel = MethodChannel('ai_companion/singing_playback');
  final _session = const Uuid().v4();
  Timer? _timer;
  bool _loading = true, _playing = false, _busy = false;
  int _position = 0, _duration = 0;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_command('openIslandSong'));
  }

  Future<void> _command(String command) async {
    if (_busy || !mounted) return;
    _busy = true;
    try {
      final opening = command == 'openIslandSong';
      final args = <String, Object>{'session': _session};
      if (opening) {
        final bytes = await widget.service.readAlbumSong(
          widget.nonce,
          widget.song,
        );
        if (!mounted) return;
        args['bytes'] = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
      } else if (!await widget.service.activeBinding(widget.nonce)) {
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
        _position = (state['position'] as num?)?.toInt() ?? 0;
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
    title: Text(widget.song.title),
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
          LinearProgressIndicator(
            value: _duration > 0 ? (_position / _duration).clamp(0, 1) : 0,
          ),
          const SizedBox(height: 8),
          Text('${_time(_position)} / ${_time(_duration)}'),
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
