import 'package:flutter/material.dart';
import 'tts_playback_queue.dart';

class SpeechActionButton extends StatelessWidget {
  const SpeechActionButton({
    super.key,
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
