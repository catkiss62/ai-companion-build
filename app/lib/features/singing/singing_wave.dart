import 'dart:convert';
import 'dart:typed_data';

/// Fixed 44-byte PCM16 RIFF header produced by the local singing renderer.
class SingingWave {
  const SingingWave._(this.frames, this.channels);

  static const sampleRate = 44100;
  final int frames, channels;
  int get durationMs => frames * 1000 ~/ sampleRate;

  static int pcmEnd(Uint8List header) => header.length == 44
      ? 44 + ByteData.sublistView(header).getUint32(40, Endian.little)
      : 0;

  static SingingWave? parse(Uint8List header, int length, {Uint8List? tail}) {
    if (header.length != 44) return null;
    final fields = ByteData.sublistView(header);
    int u16(int offset) => fields.getUint16(offset, Endian.little);
    int u32(int offset) => fields.getUint32(offset, Endian.little);
    bool tag(int offset, String expected) =>
        ascii.decode(header.sublist(offset, offset + 4), allowInvalid: true) ==
        expected;
    final channels = u16(22), block = u16(32), bytes = u32(40);
    if (!tag(0, 'RIFF') ||
        !tag(8, 'WAVE') ||
        !tag(12, 'fmt ') ||
        !tag(36, 'data') ||
        u32(16) != 16 ||
        u16(20) != 1 ||
        (channels != 1 && channels != 2) ||
        u32(24) != sampleRate ||
        u16(34) != 16 ||
        block != channels * 2 ||
        u32(28) != sampleRate * block ||
        bytes <= 0 ||
        bytes % block != 0 ||
        u32(4) != length - 8 ||
        length < 44 + bytes) {
      return null;
    }
    // Only accept our exact appended whl1 envelope. Truncated PCM and
    // arbitrary trailing bytes are still invalid, including on recovery.
    if (length > 44 + bytes) {
      const window = sampleRate ~/ 50;
      final n = (bytes ~/ block + window - 1) ~/ window;
      if (length != 44 + bytes + 16 + n + (n & 1) ||
          tail == null ||
          tail.length != 8 ||
          ByteData.sublistView(tail).getUint32(0) != 0x77686c31 ||
          ByteData.sublistView(tail).getUint32(4, Endian.little) != n + 8) {
        return null;
      }
    }
    return SingingWave._(bytes ~/ block, channels);
  }
}
