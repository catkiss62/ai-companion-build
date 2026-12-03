import 'dart:math' as math;
import 'dart:typed_data';

import 'bili_source.dart';

typedef VideoTimeRange = ({int start, int end});

/// Only substantial gaps need separate ASR. Short intervals between caption
/// cues usually represent ordinary pauses and would create tiny ASR requests.
List<VideoTimeRange> uncoveredVideoDialogue(
  int start,
  int end,
  List<VideoSubtitle> cues,
) {
  final gaps = <VideoTimeRange>[];
  final spans =
      cues
          .where(
            (c) =>
                c.endKnown &&
                c.start.isFinite &&
                c.end.isFinite &&
                c.text.trim().isNotEmpty &&
                c.end > c.start &&
                c.start * 1000 < end &&
                c.end * 1000 > start,
          )
          .toList()
        ..sort((a, b) => a.start.compareTo(b.start));
  if (spans.isEmpty) return start < end ? [(start: start, end: end)] : [];
  var cursor = start;
  for (final cue in spans) {
    final from = math.max(start, (cue.start * 1000).floor());
    if (from - cursor >= 2500) gaps.add((start: cursor, end: from));
    cursor = math.max(cursor, math.min(end, (cue.end * 1000).ceil()));
  }
  if (end - cursor >= 2500) gaps.add((start: cursor, end: end));
  return gaps;
}

String videoCaptionTime(int ms) {
  final seconds = (ms ~/ 1000 % 60).toString().padLeft(2, '0');
  final fraction = ms % 1000;
  return '${ms ~/ 60000}:$seconds${fraction == 0 ? '' : '.${fraction.toString().padLeft(3, '0')}'}';
}

String videoDialogueRange(int start, int end) =>
    '${videoCaptionTime(start)}–${videoCaptionTime(end)}';

String videoSubtitleLine(VideoSubtitle cue, {required bool local}) {
  final name = local ? '相册内嵌字幕' : '本 P 站方字幕';
  final language = cue.language.isEmpty ? '' : '·${cue.language}';
  final start = (cue.start * 1000).round();
  final time = cue.endKnown
      ? videoDialogueRange(start, (cue.end * 1000).round())
      : '${videoCaptionTime(start)} 起，结束未知';
  return '[$time $name$language] ${cue.text.trim()}';
}

bool requestsVideoSubtitles(String text) =>
    RegExp(r'字幕|歌词|画面[上下里中]*的?字|屏幕[上下里中]*的?字|写[着了]什么').hasMatch(text);

Future<({String words, String notes, int transcribed})> collectVideoDialogue({
  required List<VideoSubtitle> cues,
  required bool local,
  required List<VideoTimeRange> gaps,
  required bool canDecode,
  required Map<String, dynamic> cache,
  required Future<void> Function() checkpoint,
  required Future<Map> Function(VideoTimeRange) readAudio,
  required Future<String> Function(Uint8List) transcribe,
  required void Function(String, Object) reportError,
}) async {
  final lines = <({double time, String text})>[
    for (final cue in cues)
      (time: cue.start, text: videoSubtitleLine(cue, local: local)),
  ];
  final notes = <String>[];
  var transcribed = 0;
  for (final gap in gaps) {
    final key = '${gap.start}-${gap.end}';
    final range = videoDialogueRange(gap.start, gap.end);
    var cached = cache[key] as Map?;
    if (cached == null && canDecode) {
      try {
        final audio = await readAudio(gap);
        if (audio['state'] == 'wav') {
          final transcript = (await transcribe(
            audio['wav'] as Uint8List,
          )).trim();
          cached = {
            'state': transcript.isEmpty ? 'empty' : 'text',
            'text': transcript,
          };
        } else if (audio['state'] == 'silence' || audio['state'] == 'noTrack') {
          cached = {'state': audio['state']};
        } else {
          throw const FormatException('音轨状态未知');
        }
      } catch (e) {
        reportError(range, e);
        notes.add('$range 转写或解码失败');
        continue;
      }
      cache[key] = cached;
      await checkpoint();
    }
    switch (cached?['state']) {
      case 'text':
        final text = cached!['text'] as String;
        lines.add((time: gap.start / 1000, text: '[$range 音轨转写·逐句时间未知] $text'));
        transcribed++;
      case 'silence':
        notes.add('$range 静音');
      case 'noTrack':
        notes.add('$range 无音轨');
      case 'empty':
        notes.add('$range 已转写，未识别到文字');
      default:
        notes.add('$range 未取得可解码音轨');
    }
  }
  lines.sort((a, b) => a.time.compareTo(b.time));
  if (lines.isNotEmpty) notes.insert(0, '对白来源、语种（如已知）和时间见逐项标注');
  if (notes.isEmpty) notes.add('本时段无可用对白资料');
  return (
    words: lines.map((l) => l.text).join('\n'),
    notes: notes.join('；'),
    transcribed: transcribed,
  );
}
