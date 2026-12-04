import 'dart:convert';
import 'dart:typed_data';

Uint8List testSingingWave({int channels = 1, int durationMs = 100}) {
  const rate = 44100;
  final frames = durationMs * rate ~/ 1000;
  final block = channels * 2, bytes = frames * block;
  final data = Uint8List(44 + bytes), h = ByteData.sublistView(data);
  void tag(int at, String text) =>
      data.setRange(at, at + 4, ascii.encode(text));
  tag(0, 'RIFF');
  h.setUint32(4, bytes + 36, Endian.little);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  h.setUint32(16, 16, Endian.little);
  h.setUint16(20, 1, Endian.little);
  h.setUint16(22, channels, Endian.little);
  h.setUint32(24, rate, Endian.little);
  h.setUint32(28, rate * block, Endian.little);
  h.setUint16(32, block, Endian.little);
  h.setUint16(34, 16, Endian.little);
  tag(36, 'data');
  h.setUint32(40, bytes, Endian.little);
  return data;
}
