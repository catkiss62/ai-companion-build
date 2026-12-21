import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:qq_private_bridge/qq_private_bridge.dart';

import '../../features/singing/singing_wave.dart';

/// Delivers one existing recording as a passive reply, always to its source group.
class QqSongVoice {
  QqSongVoice(this.api);
  final QqApi api;

  Future<QqMessageReceipt> send({
    required String groupId,
    required String messageId,
    required int sequence,
    required File recording,
    required Future<bool> Function() current,
    required Future<void> Function() beforeSend,
  }) async {
    if (groupId.trim().isEmpty ||
        messageId.trim().isEmpty ||
        sequence < 1 ||
        sequence > 5) {
      throw QqApiException('invalid_passive_reply');
    }
    if (!await current()) throw QqApiException('stopped');
    final bytes = await _prepareSong(recording.path);
    if (!await current()) throw QqApiException('stopped');
    final uploaded = await api.uploadVoice(
      group: true,
      target: groupId,
      bytes: bytes,
      current: current,
    );
    if (!await current()) throw QqApiException('stopped');
    await beforeSend();
    await api.sendMessage(
      group: true,
      target: groupId,
      messageId: messageId,
      sequence: sequence,
      fileInfo: uploaded.fileInfo,
      current: current,
    );
    final receipt = api.receiptFor(
      group: true,
      target: groupId,
      messageId: messageId,
      sequence: sequence,
    );
    if (receipt.id.trim().isEmpty) {
      throw QqApiException('send_receipt_missing', uncertain: true);
    }
    return receipt;
  }
}

Future<Uint8List> _prepareSong(String path) =>
    Isolate.run(() => QqSongWave.read(File(path)));

abstract final class QqSongWave {
  /// The official Node SDK's voice upload budget. Keep the original WAV when it fits.
  /// Otherwise reduce the channel count, then the sample rate, preserving the whole song.
  static Uint8List read(File file, {int budget = QqApi.maxVoiceUploadBytes}) {
    RandomAccessFile? input;
    try {
      input = file.openSync();
      final header = input.readSync(44);
      final length = input.lengthSync();
      final size = SingingWave.pcmEnd(header);
      if (size < length) input.setPositionSync(size);
      final wave = SingingWave.parse(header, length,
          tail: size < length ? input.readSync(8) : null);
      if (wave == null) throw QqApiException('song_audio_invalid');
      input.setPositionSync(44);
      if (size <= budget) {
        input.setPositionSync(0);
        final bytes = input.readSync(size);
        if (bytes.length != size) throw QqApiException('song_audio_invalid');
        // QQ receives ordinary PCM WAV only, without local animation data.
        ByteData.sublistView(bytes).setUint32(4, size - 8, Endian.little);
        return bytes;
      }
      for (final divisor in [1, 2, 4]) {
        final count = (wave.frames + divisor - 1) ~/ divisor;
        if (44 + count * 2 > budget) continue;
        return _mono(input, wave, divisor, count, header);
      }
      throw QqApiException('song_voice_too_large');
    } on FileSystemException {
      throw QqApiException('song_audio_unavailable');
    } finally {
      input?.closeSync();
    }
  }

  static Uint8List _mono(
    RandomAccessFile input,
    SingingWave wave,
    int divisor,
    int count,
    Uint8List header,
  ) {
    final result = Uint8List(44 + 2 * count)..setRange(0, 44, header);
    final pcm = ByteData.sublistView(result);
    final rate = SingingWave.sampleRate ~/ divisor;
    pcm.setUint32(4, result.length - 8, Endian.little);
    pcm.setUint16(22, 1, Endian.little);
    pcm.setUint32(24, rate, Endian.little);
    pcm.setUint32(28, rate * 2, Endian.little);
    pcm.setUint16(32, 2, Endian.little);
    pcm.setUint32(40, count * 2, Endian.little);
    // Windowed-sinc low pass before decimation, centered to keep the original timing.
    final radius = divisor == 1 ? 0 : 6 * divisor;
    final cutoff = 0.92 / divisor;
    final kernel = [
      for (int t = -radius; t <= radius; t++)
        t == 0
            ? cutoff
            : math.sin(math.pi * cutoff * t) /
                  (math.pi * t) *
                  (0.5 + 0.5 * math.cos(math.pi * t / radius)),
    ];
    final gain = 1 / kernel.reduce((a, b) => a + b);
    final stride = wave.channels * 2;
    const framesPerBlock = 32768;
    var index = 0;
    for (var begin = 0; begin < wave.frames; begin += framesPerBlock) {
      final end = math.min(begin + framesPerBlock, wave.frames);
      final first = math.max(0, begin - radius),
          last = math.min(wave.frames, end + radius);
      input.setPositionSync(44 + first * stride);
      final bytes = input.readSync((last - first) * stride);
      if (bytes.length != (last - first) * stride) {
        throw QqApiException('song_audio_invalid');
      }
      final data = ByteData.sublistView(bytes);
      final mono = Int16List(last - first);
      for (var n = 0; n < mono.length; n++) {
        final left = data.getInt16(n * stride, Endian.little);
        mono[n] = wave.channels == 1
            ? left
            : (left + data.getInt16(n * stride + 2, Endian.little)) ~/ 2;
      }
      for (var f = begin; f < end; f += divisor) {
        var sample = mono[f - first];
        if (radius != 0) {
          var sum = 0.0;
          for (int k = 0; k < kernel.length; k++) {
            final pos = (f - first + k - radius).clamp(0, mono.length - 1);
            sum += mono[pos] * kernel[k];
          }
          sample = (sum * gain).round().clamp(-32768, 32767);
        }
        pcm.setInt16(44 + 2 * index++, sample, Endian.little);
      }
    }
    return result;
  }
}
